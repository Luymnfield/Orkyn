import XCTest
@testable import ToolulaCore

final class GitHubResourceTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sha = String(repeating: "a", count: 40)
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testAddresses() throws {
        XCTAssertEqual(try GitHubResources.repository(" https://github.com/x/y.git ").name, "x/y")
        for bad in ["https://example.com/x/y", "https://github.com@evil.com/x/y", "https://user@github.com/x/y",
                    "a/..", "a/%2e", "x/y?ref=test", "file:///tmp/x", "x/y/z", "http://github.com/x/y"] {
            XCTAssertThrowsError(try GitHubResources.repository(bad))
        }
    }

    func testReview() {
        func category(_ spdx: String?, _ paths: [String] = ["LICENSE.md"], text: String = "terms") -> ResourceLicense.Category {
            ResourceLicense.assess(repo: "a/b", files: paths, spdx: spdx, text: text).category
        }
        XCTAssertEqual(category("MIT"), .permissive)
        XCTAssertEqual(category("Apache-2.0", ["COPYING"]), .permissive)
        XCTAssertEqual(category("MIT", ["COPYING", "LICENCe-GPL.txt"]), .multiple)
        XCTAssertEqual(category("MIT", ["README.md"]), .missing)
        XCTAssertEqual(category("MIT", text: ""), .custom)
        XCTAssertEqual(category("AGPL-3.0"), .reciprocal)
        XCTAssertEqual(category("NOASSERTION"), .custom)
        let terms = "Remotion License Free License Company License 3 employees"
        XCTAssertEqual(category(nil, text: terms), .custom)
        let remotion = ResourceLicense.assess(repo: "remotion-dev/remotion", files: ["LICENSE.md", "NOTICE.txt"],
                                             spdx: "NOASSERTION", text: terms)
        XCTAssertEqual(remotion.category, .remotion)
        XCTAssertTrue(remotion.notice)
    }

    private func client(stale: Bool = false) -> GitHubResources {
        GitHubResources { [sha] url, _ in
            let body: String
            switch url.absoluteString.replacingOccurrences(of: "https://api.github.com/repos/a/b", with: "") {
            case "/commits?per_page=1&sha=release/2":
                body = #"[{"sha":"\#(sha)","commit":{"tree":{"sha":"\#(sha)"},"message":"demo"}}]"#
            case "/git/trees/" + sha:
                body = #"{"tree":[{"path":"LICENSE","type":"blob","sha":"\#(sha)"},{"path":"package.json","type":"blob","sha":"\#(sha)"}],"truncated":false}"#
            case "/git/blobs/" + sha:
                body = #"{"content":"dGVybXM=","encoding":"base64","sha":"\#(sha)"}"#
            case "/license?ref=" + sha:
                body = #"{"sha":"\#(stale ? "other" : sha)","license":{"spdx_id":"MIT"}}"#
            default: XCTFail(url.absoluteString); throw ResourceFailure.address
            }
            return Data(body.utf8)
        }
    }

    func testPinnedReviewAndStaleLabel() async throws {
        let version = try await client().inspect("a/b", revision: "release/2")
        XCTAssertEqual(version.license.text, "terms")
        XCTAssertEqual(version.license.category, .permissive)
        XCTAssertEqual(version.markers, ["Node.js"])
        let stale = try await client(stale: true).inspect("a/b", revision: "release/2")
        XCTAssertEqual(stale.license.category, .custom)
        do { _ = try await client().inspect("a/b", revision: "foo&path=x"); XCTFail() }
        catch ResourceFailure.revision {}
    }

    func testPinnedDownloadVerifyAndRemove() async throws {
        let store = ResourceLibrary(layout: CorePathLayout(root: root))
        let version = try await client().inspect("a/b", revision: "release/2")
        let download = GitHubResources { [sha] url, _ in
            XCTAssertEqual(url.absoluteString, "https://codeload.github.com/a/b/zip/" + sha)
            return Data([80,75,3,4,80,75,1,2,80,75,5,6] + [UInt8](repeating: 0, count: 12) + [4,0,0,0,40,0]) + Data(sha.utf8)
        }
        do { _ = try await store.save(Data(repeating: 0, count: 100), revision: version); XCTFail() }
        catch ResourceFailure.archive {}
        let item = try await download.download(version, into: store)
        do { _ = try await download.download(version, into: store); XCTFail() }
        catch ResourceFailure.exists {}
        let list = try await ResourceLibrary(layout: CorePathLayout(root: root)).list()
        XCTAssertEqual(list.map(\.id), [version.id])
        let url = try await store.verifiedFile(item)
        let folder = url.deletingLastPathComponent()
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("LICENSE.txt"), encoding: .utf8), "terms")
        let other = folder.appendingPathComponent("my-notes")
        try Data().write(to: other)
        try Data(repeating: 0, count: item.size).write(to: url)
        do { _ = try await store.verifiedFile(item); XCTFail() } catch ResourceFailure.changed {}
        try await store.remove(item)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testLivePublicRepository() async throws {
        guard ProcessInfo.processInfo.environment["ORKYN_LIVE_RESOURCES"] == "1" else { return }
        let github = GitHubResources()
        let example = try await github.inspect("remotion-dev/remotion")
        XCTAssertEqual(example.license.category, .remotion)
        if let dir = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"] {
            try JSONEncoder().encode(example).write(to: URL(fileURLWithPath: dir).appendingPathComponent("example.json"))
        }
        let tiny = try await github.inspect("octocat/Hello-World", revision: "7fd1a60b01f91b314f59955a4e4d4e80d8edf11d")
        XCTAssertEqual(tiny.license.category, .missing)
        let store = ResourceLibrary(layout: CorePathLayout(root: root))
        let item = try await github.download(tiny, into: store)
        _ = try await store.verifiedFile(item)
        try await store.remove(item)
        if ProcessInfo.processInfo.environment["ORKYN_LIVE_LARGE"] == "1" {
            let large = try await github.download(example, into: store)
            _ = try await store.verifiedFile(large)
            print("Verified", large.id, large.size)
            try await store.remove(large)
        }
    }
}
