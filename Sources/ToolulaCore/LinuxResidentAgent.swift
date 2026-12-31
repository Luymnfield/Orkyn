import Foundation
import CryptoKit

/// One Linux account and workspace. No TCP listener and no credentials copied from the Mac.
public struct LinuxResidentAgent: Sendable {
    public enum Engine: String, CaseIterable, Sendable { case claude, codex, gemini, shell }
    public struct Job: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let engine: Engine
        public let state: String
        public let output: String
        public let truncated: Bool
    }
    public struct Snapshot: Sendable {
        public let running: Bool
        public let draining: Bool
        public let managed: Bool
        public let canEnable: Bool
        public let engines: [Engine]
        public let jobs: [Job]
    }

    private let client: SSHRemoteClient
    private let testRoot: String?
    public init(client: SSHRemoteClient) {
        self.client = client
        testRoot = nil
    }
    init(client: SSHRemoteClient, testRoot: String) {
        self.client = client
        self.testRoot = testRoot
    }

    // A held flock is the source of truth for liveness. An interrupted claim must
    // never replay a command that may already have produced side effects.
    private static let runner = #"""
    set -eu
    umask 077
    dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
    exec 9>"$dir/worker.lock"
    # Startup and snapshot probes briefly take this lock to check liveness.
    # A probe winning the first race must not make the real worker exit.
    flock -w 5 9 || exit 0
    cd -- "$(cat "$dir/workspace")"
    export PATH="$HOME/.local/bin:$HOME/bin:/usr/local/bin:$PATH"
    shopt -s nullglob
    for job in "$dir"/jobs/*; do
      if [[ -f "$job/started" && ! -f "$job/exit" ]]; then
        printf interrupted > "$job/exit"
      fi
    done
    while [[ ! -e "$dir/stop" ]]; do
      for job in "$dir"/jobs/*; do
        [[ ! -e "$dir/stop" ]] || break
        # A concurrent cleanup may have removed a previously finished job
        # after Bash expanded the glob. Only claim a complete pending request.
        [[ ! -e "$job/started" && ! -e "$job/exit" && -f "$job/request" ]] || continue
        touch -- "$job/started" || { [[ ! -d "$job" ]] && continue; exit 74; }
        kind=$(cat "$job/engine")
        case "$kind" in
          shell) argv=(/bin/bash -s) ;;
          claude) argv=(claude -p) ;;
          codex) argv=(codex exec -) ;;
          gemini) argv=(gemini --prompt 'Process the request on stdin.') ;;
          *) printf 126 > "$job/exit"; continue ;;
        esac
        set +e
        timeout -k 15s 24h "${argv[@]}" < "$job/request" 2>&1 | {
          head -c 65537 > "$job/log"
          cat >/dev/null
        }
        code=${PIPESTATUS[0]}
        set -e
        printf '%s' "$code" > "$job/result"
        mv -- "$job/result" "$job/exit"
        rm -- "$job/request"
      done
      sleep 1
    done
    """#

    private func command(_ action: String, input: Data? = nil) async throws -> Data {
        let path = try client.requireDirectory()
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let state = testRoot.map(SSHRemoteClient.quote) ?? #""$HOME/.local/state/orkyn""#
        let preamble = """
        set -eu
        umask 077
        test "$(uname -s)" = Linux
        export PATH="$HOME/.local/bin:$HOME/bin:/usr/local/bin:$PATH"
        workspace=\(SSHRemoteClient.quote(path))
        cd -- "$workspace"
        dir=\(state)/\(key)
        unit=orkyn-\(key).service
        service="$HOME/.config/systemd/user/$unit"
        managed=0
        capable=0
        if [[ \(testRoot == nil ? "1" : "0") == 1 ]]; then
          if [[ -f "$service" ]]; then managed=1; fi
          if systemctl --user show-environment >/dev/null 2>&1; then capable=1; fi
        fi
        if [[ -e "$dir" || -L "$dir" ]]; then
          [[ -d "$dir" && ! -L "$dir" && "$(stat -c '%u:%a' "$dir")" = "$(id -u):700" ]] || exit 73
        fi
        shopt -s nullglob
        """
        let res = try await client.execRemote("/bin/bash -c " + SSHRemoteClient.quote(preamble + "\n" + action),
                                              stdin: input, maxBytes: 3 * 1024 * 1024)
        try client.throwOnFailure(res.code, err: res.err)
        return res.out
    }

    /// Enabling automatic startup is a separate, explicit user action.
    public func start(automatic: Bool = false) async throws {
        let key = SHA256.hash(data: Data(client.workspace.directory.utf8)).map { String(format: "%02x", $0) }.joined()
        let script = """
        for bin in flock setsid timeout nohup; do command -v "$bin" >/dev/null; done
        mkdir -p -- "$dir/jobs"
        exec 8>"$dir/control.lock"
        flock -w 5 8
        exec 9>"$dir/worker.lock"
        flock -n 9 || { echo "Worker already running" >&2; exit 75; }
        printf '%s' "$workspace" > "$dir/workspace"
        cat > "$dir/worker.new"
        mv -- "$dir/worker.new" "$dir/worker.sh"
        if [[ -f "$dir/stop" ]]; then rm -- "$dir/stop"; fi
        flock -u 9
        if [[ \(automatic ? "1" : "0") = 1 || "$managed" = 1 ]]; then
          [[ "$capable" = 1 ]] || { echo "systemd --user unavailable" >&2; exit 69; }
          mkdir -p -- "$HOME/.config/systemd/user"
          cat > "$dir/unit" <<'UNIT'
        [Unit]
        Description=Orkyn workspace agent
        [Service]
        Type=simple
        ExecStart=/bin/bash %h/.local/state/orkyn/\(key)/worker.sh
        Restart=on-failure
        RestartSec=10
        [Install]
        WantedBy=default.target
        UNIT
          if [[ ! -e "$service" ]]; then install -m 600 "$dir/unit" "$service"; else cmp "$dir/unit" "$service"; fi
          systemctl --user daemon-reload
          systemctl --user enable --now "$unit"
        else
          nohup setsid /bin/bash "$dir/worker.sh" </dev/null >/dev/null 2>&1 8>&- 9>&- &
        fi
        for i in {1..30}; do
          if ! flock -n "$dir/worker.lock" true; then exit 0; fi
          sleep .1
        done
        echo 'Worker did not start' >&2
        exit 70
        """
        _ = try await command(script, input: Data(Self.runner.utf8))
    }

    public func stop() async throws {
        _ = try await command(#"""
        [[ -d "$dir/jobs" ]] || exit 0
        exec 8>"$dir/control.lock"
        flock -w 5 8
        : > "$dir/stop"
        if [[ "$managed" = 1 ]]; then
          cmp "$dir/unit" "$service"
          systemctl --user disable "$unit"
          rm -- "$service"
          systemctl --user daemon-reload
        fi
        """#)
    }

    @discardableResult
    public func submit(_ text: String, engine: Engine, id: UUID = UUID()) async throws -> UUID {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 32768, !text.utf8.contains(0) else { throw SSHRemoteError.invalidPath }
        let script = """
        [[ -d "$dir/jobs" ]] || exit 69
        exec 8>"$dir/control.lock"
        flock -w 5 8
        existing=("$dir/jobs/"*-\(id.uuidString))
        if (( ${#existing[@]} )); then exit 0; fi
        [[ ! -e "$dir/stop" ]] || exit 75
        if flock -n "$dir/worker.lock" true; then echo "Worker offline" >&2; exit 69; fi
        jobs=("$dir/jobs/"*)
        (( ${#jobs[@]} < 32 )) || { echo "Queue full" >&2; exit 75; }
        n=0
        if [[ -f "$dir/counter" ]]; then n=$(cat "$dir/counter"); fi
        printf '%s' "$((n+1))" > "$dir/counter"
        tmp=$(mktemp -d "$dir/new-XXXXXXXX")
        printf '%s' \(engine.rawValue) > "$tmp/engine"
        cat > "$tmp/request"
        mv -- "$tmp" "$dir/jobs/$(printf '%012d' "$n")-\(id.uuidString)"
        """
        _ = try await command(script, input: Data(text.utf8))
        return id
    }

    public func clearFinished() async throws {
        _ = try await command(#"""
        [[ -d "$dir/jobs" ]] || exit 0
        exec 8>"$dir/control.lock"
        flock -w 5 8
        for job in "$dir"/jobs/*; do
          [[ -f "$job/exit" ]] || continue
          [[ ! -f "$job/request" || "$(cat "$job/exit")" = interrupted ]] || continue
          # Remove request first so a worker scanning this slot can never
          # mistake an interrupted job for a fresh request while we clean up.
          for name in request engine log result started exit; do
            if [[ -f "$job/$name" ]]; then rm -- "$job/$name"; fi
          done
          rmdir -- "$job"
        done
        """#)
    }

    public func snapshot() async throws -> Snapshot {
        let output = try await command(#"""
        running=0; draining=0
        if [[ -d "$dir/jobs" ]]; then
          exec 8>"$dir/control.lock"
          flock -w 5 8
          if ! flock -n "$dir/worker.lock" true; then running=1; fi
          if [[ -f "$dir/stop" && "$running" = 1 ]]; then draining=1; fi
        fi
        printf '%s\0' "$running" "$draining" "$managed" "$capable"
        for kind in claude codex gemini; do if command -v "$kind" >/dev/null; then printf '%s,' "$kind"; fi; done
        printf 'shell\0'
        for job in "$dir"/jobs/*; do
          state=queued
          if [[ -f "$job/exit" ]]; then state=$(cat "$job/exit")
          elif [[ -e "$job/started" ]]; then
            if [[ "$running" = 1 ]]; then state=running; else state=interrupted; fi
          fi
          printf '%s\0' "${job##*/}" "$(cat "$job/engine")" "$state"
          if [[ -f "$job/log" ]]; then head -c 65537 "$job/log" | tr '\000' '?'; fi
          printf '\0'
        done
        """#)
        let fields = output.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count >= 6, (fields.count - 6) % 4 == 0 else { throw SSHRemoteError.binaryOrUnsupported }
        func value(_ i: Int) -> String { String(decoding: fields[i], as: UTF8.self) }
        var jobs = [Job]()
        for i in stride(from: 5, to: fields.count - 1, by: 4) {
            guard let id = UUID(uuidString: String(value(i).suffix(36))),
                  let engine = Engine(rawValue: value(i+1)) else { throw SSHRemoteError.binaryOrUnsupported }
            jobs.append(Job(id: id, engine: engine, state: value(i+2),
                            output: String(decoding: fields[i+3].prefix(65536), as: UTF8.self),
                            truncated: fields[i+3].count > 65536))
        }
        return Snapshot(running: value(0) == "1", draining: value(1) == "1", managed: value(2) == "1",
                        canEnable: value(3) == "1", engines: value(4).split(separator: ",").compactMap { Engine(rawValue: String($0)) },
                        jobs: jobs)
    }
}
