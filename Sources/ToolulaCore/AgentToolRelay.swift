import Darwin
import Foundation

/// Carries MCP messages between one CLI and Orkyn. Orkyn may quit, open again or hand over to its background process
/// while the CLI works, so a lost connection is made again and no request stays without an answer.
final class AgentToolRelay: @unchecked Sendable {
    private struct Request { let line: Data, id: Any, method: String }
    private let hello: Data, path: String, patience: TimeInterval
    private let output: (Data) -> Bool
    private let lock = NSLock(), writing = NSLock()
    private var fd: Int32?
    private var waiting: [String: Request] = [:]
    /// Nil before the first connection: without Orkyn there is nothing to wait for.
    private var lost: Date?

    init(session: UUID, socket: String, patience: TimeInterval = 20, output: @escaping (Data) -> Bool) {
        hello = Data("{\"session\":\"\(session.uuidString)\"}\n".utf8)
        path = socket
        self.patience = patience
        self.output = output
    }

    /// One message from the CLI, without the line break. Blocks while Orkyn changes over.
    func receive(_ line: Data) {
        let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON
        guard let id = frame?["id"], let method = frame?["method"] as? String else {
            // Notifications and answers need no reply. They mean nothing to a new connection.
            lock.lock()
            if let fd { _ = AgentTools.writeAll(fd, line + Data([10])) }
            lock.unlock()
            return
        }
        deliver(Request(line: line, id: id, method: method))
    }

    private func deliver(_ request: Request) {
        while true {
            lock.lock()
            if fd == nil { connect() }
            if let fd {
                // Noted first: the answer may arrive before `writeAll` returns.
                waiting["\(request.id)"] = request
                let sent = AgentTools.writeAll(fd, request.line + Data([10]))
                // The reader notices a broken connection and deals with everything that waits.
                if !sent { shutdown(fd, SHUT_RDWR) }
                lock.unlock()
                return
            }
            let hope = lost.map { Date().timeIntervalSince($0) < patience } ?? false
            lock.unlock()
            guard hope else { return offline(request) }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Call with the lock held.
    private func connect() {
        guard let new = AgentTools.connect(path) else { return }
        guard AgentTools.writeAll(new, hello) else { close(new); return }
        fd = new
        Thread.detachNewThread { self.read(new) }
    }

    private func read(_ source: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536), line = Data()
        while true {
            let count = Darwin.read(source, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            var rest = buffer[..<count]
            while let end = rest.firstIndex(of: 10) {
                line.append(contentsOf: rest[..<end])
                answer(line)
                line = Data()
                rest = rest[(end + 1)...]
            }
            line.append(contentsOf: rest)
        }
        lock.lock()
        fd = nil
        lost = Date()
        let open = waiting.values
        waiting = [:]
        lock.unlock()
        close(source)
        for request in open {
            if request.method == "tools/call" {
                // It may have worked before the connection ended, so it is never repeated on its own.
                write(["jsonrpc": "2.0", "id": request.id, "result": ["isError": true, "content": [["type": "text", "text":
                    "Orkyn was closed or opened while this tool ran. Check whether it took effect before you call it again."]]] as AgentJSON])
            } else { deliver(request) }
        }
    }

    private func answer(_ line: Data) {
        if let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON, frame["method"] == nil, let id = frame["id"] {
            lock.lock()
            waiting["\(id)"] = nil
            lock.unlock()
        }
        emit(line)
    }

    private func write(_ frame: AgentJSON) {
        if let data = try? JSONSerialization.data(withJSONObject: frame) { emit(data) }
    }

    private func emit(_ line: Data) {
        writing.lock()
        defer { writing.unlock() }
        _ = output(line + Data([10]))
    }

    /// An empty tool list keeps the CLI from reporting a broken server.
    private func offline(_ request: Request) {
        var reply: AgentJSON = ["jsonrpc": "2.0", "id": request.id]
        switch request.method {
        case "initialize":
            let frame = try? JSONSerialization.jsonObject(with: request.line) as? AgentJSON
            let version = (frame?["params"] as? AgentJSON)?["protocolVersion"] as? String ?? "2025-06-18"
            reply["result"] = ["protocolVersion": version, "capabilities": ["tools": AgentJSON()], "serverInfo": ["name": AgentTools.server, "version": "1"]] as AgentJSON
        case "tools/list": reply["result"] = ["tools": [AgentJSON]()]
        case "ping": reply["result"] = AgentJSON()
        default: reply["error"] = ["code": -32601, "message": "Orkyn is not running."] as AgentJSON
        }
        write(reply)
    }
}
