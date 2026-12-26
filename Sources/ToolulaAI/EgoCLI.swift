import Foundation
import Security

enum EgoCLI {
    static var application: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
            .map { $0.appendingPathComponent("ego lite.app") }
            .first { FileManager.default.isExecutableFile(atPath: helper(in: $0).path) }
    }

    static func helper(in app: URL) -> URL {
        app.appendingPathComponent("Contents/Frameworks/ego Framework.framework/Versions/Current/Helpers/ego-browser")
    }

    static func trusted(_ executable: URL) -> Bool {
        let requirement = #"anchor apple generic and identifier "com.citrolabs.ego.ego-browser" and certificate leaf[subject.OU] = "JGQLC6YQYJ""#
        var rule: SecRequirement?
        var code: SecStaticCode?
        return SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess
            && SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess
            && code.map { SecStaticCodeCheckValidity($0, [], rule) == errSecSuccess } == true
    }

    static func run(_ source: String) async throws -> String {
        guard let app = application else { throw CocoaError(.fileNoSuchFile) }
        let executable = helper(in: app).resolvingSymlinksInPath()
        guard trusted(executable) else { throw CocoaError(.fileReadNoPermission) }
        return try await execute(executable, source)
    }

    /// The script goes through stdin so form data never appears in the process list.
    static func execute(_ executable: URL, _ source: String, timeout: Double = 45) async throws -> String {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = ["nodejs"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        let stop: @Sendable () -> Void = {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        try Task.checkCancellation()
        try process.run()
        return try await withTaskCancellationHandler {
            let deadline = DispatchWorkItem(block: stop)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            let result = try await Task.detached {
                let writer = input.fileHandleForWriting
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                DispatchQueue.global().async {
                    try? writer.write(contentsOf: Data(source.utf8))
                    try? writer.close()
                }
                var bytes = Data()
                while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                    guard bytes.count + chunk.count <= 1024 * 1024 else { stop(); throw CocoaError(.fileReadTooLarge) }
                    bytes.append(chunk)
                }
                process.waitUntilExit()
                let result = String(decoding: bytes, as: UTF8.self)
                guard process.terminationStatus == 0 || result.lowercased().contains("onboarding") else { throw CocoaError(.executableRuntimeMismatch) }
                return result
            }.value
            try Task.checkCancellation()
            return result
        } onCancel: { stop() }
    }
}
