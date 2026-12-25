import XCTest
@testable import Breeze

/// What System Junk ticks by itself, checked on throwaway folders. Nothing here cleans anything.
final class JunkScannerTests: XCTestCase {
    private var root: URL!
    private let now = Date()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BreezeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    // MARK: The two-week rule

    func testTwoWeeksIsTheCutOff() {
        let justInside = now.addingTimeInterval(-14 * 86_400 + 60)
        XCTAssertEqual(JunkScanner.recentUse([justInside], now: now), justInside)
        XCTAssertNil(JunkScanner.recentUse([now.addingTimeInterval(-14 * 86_400)], now: now))
        XCTAssertNil(JunkScanner.recentUse([], now: now))
        XCTAssertNil(JunkScanner.recentUse([nil], now: now))
    }

    func testTheLatestDateWins() {
        XCTAssertEqual(JunkScanner.recentUse([daysAgo(30), nil, daysAgo(2), daysAgo(9)], now: now), daysAgo(2))
    }

    // MARK: Build caches

    func testCacheUsedThisWeekStartsUntickedAndSaysWhen() throws {
        try cache("App", changed: daysAgo(3))
        try cache("OldApp", changed: daysAgo(20))
        let c = scan(.children(root.path))

        XCTAssertEqual(c.items.count, 2)
        XCTAssertEqual(item("App", in: c)?.selected, false)
        XCTAssertEqual(try XCTUnwrap(item("App", in: c)?.recentUse).timeIntervalSince(daysAgo(3)), 0, accuracy: 1)
        XCTAssertEqual(item("OldApp", in: c)?.selected, true)
        XCTAssertNil(item("OldApp", in: c)?.recentUse)
    }

    /// Building an existing project only changes files deep inside its folder.
    func testAChangeDeepInsideCounts() throws {
        let app = try cache("App", changed: daysAgo(60))
        try touch(app.appendingPathComponent("Build/Products/file.o"), daysAgo(1))
        XCTAssertEqual(scan(.children(root.path)).items.map(\.selected), [false])
    }

    /// Gradle reads its caches without changing them, but writes to its daemon folder on every build.
    func testACacheFollowsItsToolsActivity() throws {
        let caches = try cache("caches", changed: daysAgo(60))
        let daemon = try cache("daemon", changed: daysAgo(2))
        let named = JunkRule.Named(label: "Gradle caches", path: caches.path, activity: daemon.path)
        XCTAssertEqual(scan(.paths([named])).items.map(\.selected), [false])

        try touch(daemon.appendingPathComponent("Build/Products/file.o"), daysAgo(60))
        try touch(daemon.appendingPathComponent("Build/Products"), daysAgo(60))
        try touch(daemon.appendingPathComponent("Build"), daysAgo(60))
        try touch(daemon, daysAgo(60))
        XCTAssertEqual(scan(.paths([named])).items.map(\.selected), [true])
    }

    func testAFutureDateDoesntCountAsUse() throws {
        let app = try cache("App", changed: daysAgo(60))
        try touch(app.appendingPathComponent("Build/Products/file.o"), daysAgo(-365))
        XCTAssertEqual(scan(.children(root.path)).items.map(\.selected), [true])
    }

    func testOtherJunkIsStillTickedHoweverNew() throws {
        try cache("App", changed: now)
        let c = scan(.children(root.path), keepRecent: false)
        XCTAssertEqual(c.items.map(\.selected), [true])
        XCTAssertNil(c.items[0].recentUse)
    }

    func testXcodeAndDeveloperCachesUseTheRule() {
        XCTAssertEqual(JunkScanner.rules.filter(\.keepRecent).map(\.id), ["xcode", "dev"])
        let named = JunkScanner.rules.flatMap(\.sources).flatMap { source -> [JunkRule.Named] in
            if case .paths(let list) = source { list } else { [] }
        }
        XCTAssertEqual(named.filter { $0.path.hasPrefix("~/.gradle/") }.map(\.activity), ["~/.gradle/daemon", "~/.gradle/daemon"])
    }

    @MainActor
    func testTickingByHandStillWorks() async throws {
        let app = try cache("App", changed: now)
        let junk = JunkModel()
        junk.categories = [scan(.children(root.path))]
        XCTAssertEqual(junk.selectedCount, 0)

        await SoundFX.shared.quietly { junk.toggleItem(category: "test", item: junk.categories[0].items[0].url) }
        XCTAssertEqual(junk.categories[0].items.filter(\.selected).map(\.url.lastPathComponent), [app.lastPathComponent])

        await SoundFX.shared.quietly {
            junk.toggleCategory("test")
            XCTAssertEqual(junk.selectedCount, 0)
            junk.toggleCategory("test")
        }
        XCTAssertEqual(junk.selectedCount, 1)
    }

    /// Every screen measures folders with this, and it now reads dates in the same pass.
    func testFolderSizeCountsFilesAndSkipsLinks() throws {
        let app = try cache("App", changed: now)
        let extra = app.appendingPathComponent("extra")
        try Data(repeating: 1, count: 4_096).write(to: extra)
        try FileManager.default.createSymbolicLink(at: app.appendingPathComponent("link"), withDestinationURL: extra)
        XCTAssertEqual(FileSizer.size(of: app), 8_192 + 4_096)
        XCTAssertEqual(FileSizer.size(of: extra), 4_096)
        XCTAssertEqual(FileSizer.size(of: root.appendingPathComponent("missing")), 0)
    }

    // MARK: Helpers

    private func daysAgo(_ n: Double) -> Date { now.addingTimeInterval(-n * 86_400) }

    private func item(_ label: String, in c: JunkCategory) -> JunkItem? { c.items.first { $0.label == label } }

    private func scan(_ source: JunkRule.Source, keepRecent: Bool = true) -> JunkCategory {
        let rule = JunkRule(id: "test", title: "", detail: "", icon: "", sources: [source], defaultOn: true, permanent: true, keepRecent: keepRecent)
        return JunkScanner.scan(rule: rule) { _ in }
    }

    /// A folder shaped like a build cache, with every file and folder in it dated `changed`.
    @discardableResult
    private func cache(_ name: String, changed: Date) throws -> URL {
        let dir = root.appendingPathComponent(name)
        let products = dir.appendingPathComponent("Build/Products")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        let file = products.appendingPathComponent("file.o")
        try Data(repeating: 1, count: 8_192).write(to: file)
        for u in [file, products, products.deletingLastPathComponent(), dir] { try touch(u, changed) }
        return dir
    }

    private func touch(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}
