import Foundation

/// The person's own Tailscale network carries the phone page. Orkyn runs no server on the internet for it.
public enum Tailscale {
    public enum State: Equatable, Sendable {
        case missing, signedOut, off
        case ready(host: String)
    }

    /// The app's own program needs to be told that it is used as a command.
    static let environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }

    public static func find(in paths: [String] = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Reads the state and changes nothing. Takes up to eight seconds.
    public static func state(_ executable: String?) -> State {
        guard let executable else { return .missing }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["status", "--json", "--peers=false"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return .off }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel() }
        return decode(pipe.fileHandleForReading.readDataToEndOfFile())
    }

    static func decode(_ data: Data) -> State {
        struct Status: Decodable {
            struct Node: Decodable { let DNSName: String? }
            let BackendState: String
            let `Self`: Node?
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { return .off }
        switch status.BackendState {
        case "NeedsLogin", "NeedsMachineAuth": return .signedOut
        case "Running":
            let name = (status.`Self`?.DNSName ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return name.wholeMatch(of: #/[a-z0-9-]+(\.[a-z0-9-]+)+/#) == nil ? .off : .ready(host: name)
        default: return .off
        }
    }
}

/// Offers one local port inside the Tailscale network, for as long as this object keeps it open.
public final class TailscaleServe: @unchecked Sendable {
    public enum Event: Equatable, Sendable {
        case ready(URL)
        /// Tailscale wants the owner to allow this once on its own website. It goes on by itself afterwards.
        case permission(URL)
        case ended(String)
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var text = ""
    private var last: Event?
    private var stopped = false

    public init() {}

    public func start(_ executable: String, host: String, port: UInt16, onEvent: @escaping @Sendable (Event) -> Void) throws {
        // The offer must not outlive Orkyn, not even after a crash: the shell ends it when our end of the pipe closes.
        let script = #"exec 3<&0; "$0" "$@" </dev/null & child=$!; (read -r line <&3; kill $child 2>/dev/null) & watch=$!; wait $child; code=$?; kill $watch 2>/dev/null; exit $code"#
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The same port number on both sides leaves everything else the owner serves untouched.
        process.arguments = ["-c", script, executable, "serve", "--https=\(port)", "http://127.0.0.1:\(port)"]
        process.environment = Tailscale.environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            guard let self else { return }
            let event: Event? = lock.withLock {
                self.text = String((self.text + String(decoding: data, as: UTF8.self)).suffix(16_000))
                guard !self.stopped, let next = Self.read(self.text, host: host, port: port), next != self.last else { return nil }
                self.last = next
                return next
            }
            if let event { onEvent(event) }
        }
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            let event: Event? = lock.withLock {
                self.stopped ? nil : .ended(self.text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if let event { onEvent(event) }
        }
        try process.run()
    }

    public func stop() {
        lock.withLock { stopped = true }
        try? input.fileHandleForWriting.close()
    }

    deinit { try? input.fileHandleForWriting.close() }

    static func read(_ text: String, host: String, port: UInt16) -> Event? {
        let address = "https://\(host):\(port)"
        var permission: Event?
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            if word == address || word == address + "/" { return URL(string: address + "/").map(Event.ready) }
            if let url = URL(string: word), url.scheme == "https", url.host == "login.tailscale.com" { permission = .permission(url) }
        }
        return permission
    }
}
