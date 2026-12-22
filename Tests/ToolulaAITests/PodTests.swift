import XCTest
import ToolulaCore
@testable import ToolulaAI

final class PodTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: layout.root.path) { try FileManager.default.removeItem(at: layout.root) }
    }

    func testRosterIsCompleteAndRunnable() {
        XCTAssertEqual(Set(PodMember.roster.map(\.species)), Set(PodSpecies.allCases))
        // Every drawing parses to a non-empty shape inside the tile.
        for species in PodSpecies.allCases {
            let art = species.drawing
            for data in [art.front, art.back] {
                let box = SVGShape(data: data, rotation: art.rotation).path(in: CGRect(x: 0, y: 0, width: 100, height: 100)).boundingRect
                XCTAssertTrue(box.width > 10 && box.height > 10 && CGRect(x: 0, y: 0, width: 100, height: 100).contains(box), "\(species)")
            }
        }
        XCTAssertEqual(Set(PodMember.roster.filter(\.local).map(\.species)), [.octopus, .manta])
        for member in PodMember.roster where member.ready && !member.local {
            XCTAssertFalse(member.preamble.isEmpty, member.role)
            if member.schedule == .cron {
                XCTAssertNotNil(CronExpressionMatcher(expression: member.cron), member.role)
            }
            // Read-only members stay in the main checkout; the one that edits code gets its own branch.
            XCTAssertEqual(member.workspace == .isolatedChildWorktree, member.species == .orca, member.role)
        }
    }

    func testSpeciesSurvivesSaveAndCustomBotsHaveNone() throws {
        let db = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try db.db.userVersion, 25)
        var watch = BotRecord(name: "守夜人", role: "Night Watch", preamble: "x", runner: .codex, species: .orca)
        try db.upsertBot(watch)
        try db.upsertBot(BotRecord(name: "Custom", role: "", preamble: ""))
        XCTAssertEqual(try db.getBot(selector: watch.id)?.species, .orca)
        XCTAssertNil(try db.listBots().first { $0.name == "Custom" }?.species)
        watch.species = nil
        try db.upsertBot(watch)
        XCTAssertNil(try db.getBot(selector: watch.id)?.species)
    }
}
