import SwiftUI
import ToolulaCore

struct LinuxAgentPanel: View {
    let agent: LinuxResidentAgent
    @State private var snapshot: LinuxResidentAgent.Snapshot?
    @State private var prompt = ""
    @State private var engine: LinuxResidentAgent.Engine = .shell
    @State private var automatic = false
    @State private var pending = UUID()
    @State private var busy = false
    @State private var error: String?
    @State private var confirmClear = false
    @State private var confirmStart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("常驻助手", systemImage: "server.rack").font(.headline)
                if let snapshot {
                    Text(snapshot.draining ? "完成当前任务后停止" : snapshot.running ? "在线" : "离线")
                        .foregroundStyle(snapshot.running ? PelorusTheme.live : PelorusTheme.subtle)
                    if snapshot.managed { Text(verbatim: "systemd").font(.caption.monospaced()) }
                    Spacer()
                    if snapshot.running || snapshot.managed {
                        Button("完成当前任务后停止") { Task { await perform { try await agent.stop() } } }
                            .disabled(snapshot.draining)
                    } else {
                        if snapshot.canEnable {
                            Toggle("登录 Linux 时自动启动", isOn: $automatic).toggleStyle(.switch).controlSize(.small)
                        }
                        Button("启动") { confirmStart = true }.buttonStyle(.pelorusPrimary)
                    }
                }
                Button("刷新") { Task { await perform {} } }
            }.controlSize(.small).disabled(busy)
            Text("任务在远端账号下依次执行，断开后继续。每项最长 24 小时，保留前 64 KiB 输出。")
                .font(.caption).foregroundStyle(PelorusTheme.subtle)
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
            if let snapshot {
                if snapshot.running && !snapshot.draining {
                    HStack {
                        Picker("助手", selection: $engine) {
                            ForEach(snapshot.engines, id: \.self) { entry in
                                Text(verbatim: entry == .shell ? "Bash" : entry.rawValue).tag(entry)
                            }
                        }.labelsHidden().frame(width: 108)
                        TextField(engine == .shell ? "输入要在远端目录执行的命令" : "任务描述",
                                  text: $prompt, axis: .vertical).lineLimit(1...4).studioField()
                        Button("加入队列") { Task { await submit() } }.buttonStyle(.pelorusPrimary)
                            .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      !snapshot.engines.contains(engine) || snapshot.jobs.count >= 32)
                    }.disabled(busy)
                    if snapshot.engines == [.shell] {
                        Text("远端未检测到编程助手，目前只能执行 Bash 命令。").font(.caption).foregroundStyle(PelorusTheme.amber)
                    }
                }
                HStack {
                    Text(verbatim: "\(snapshot.jobs.count) / 32").font(.caption.monospacedDigit())
                    Spacer()
                    Button("清除已结束记录") { confirmClear = true }.controlSize(.small)
                        .disabled(busy || snapshot.jobs.isEmpty)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(snapshot.jobs.reversed()) { job in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(verbatim: job.engine.rawValue + " · " + job.id.uuidString.prefix(8))
                                    Spacer()
                                    switch job.state {
                                    case "queued": Text("排队中")
                                    case "running": Text("运行中")
                                    case "interrupted": Text("已中断").foregroundStyle(PelorusTheme.amber)
                                    default: Text(verbatim: "exit " + job.state)
                                        .foregroundStyle(job.state == "0" ? PelorusTheme.live : PelorusTheme.danger)
                                    }
                                    if job.truncated { Text(verbatim: "… 64 KiB") }
                                }
                                if !job.output.isEmpty {
                                    Text(verbatim: job.output).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }.padding(8).background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }.frame(minHeight: 120, maxHeight: 265)
            }
        }
        .onChange(of: prompt) { _,_ in pending = UUID() }
        .onChange(of: engine) { _,_ in pending = UUID() }
        .confirmationDialog("启动远端常驻助手？", isPresented: $confirmStart) {
            Button("启动") { Task { await perform { try await agent.start(automatic: automatic) } } }
        } message: { Text("将写入远端用户目录并继续未执行的任务。停止后保留队列。") }
        .confirmationDialog("清除已结束记录", isPresented: $confirmClear) {
            Button("清除已结束记录", role: .destructive) { Task { await perform { try await agent.clearFinished() } } }
        }
        .task {
            await perform {}
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
                if snapshot?.running == true && !busy { await perform {} }
            }
        }
    }

    private func submit() async {
        await perform {
            _ = try await agent.submit(prompt, engine: engine, id: pending)
            prompt = ""
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await action()
            snapshot = try await agent.snapshot()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
