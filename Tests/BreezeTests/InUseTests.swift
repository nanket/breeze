import XCTest
@testable import Breeze

/// What System Junk leaves alone because it's in use, and what it asks about first. Nothing here deletes anything.
final class InUseTests: XCTestCase {
    private let ios26 = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
    private let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"

    // MARK: Simulator systems

    func testASystemIsInUseWhileOneOfItsSimulatorsRuns() throws {
        XCTAssertEqual(Simulators.systemsInUse(try devices("Shutdown")), [])
        for state in ["Booted", "Booting", "Shutting Down"] {
            XCTAssertEqual(Simulators.systemsInUse(try devices(state)), [ios27], state)
        }
    }

    func testASimulatorTiedToOneBuildCounts() {
        XCTAssertTrue(Simulators.isInUse(ios27, [ios27]))
        XCTAssertTrue(Simulators.isInUse(ios27, [ios27 + ".pinnedToBuild.24A335"]))
        XCTAssertFalse(Simulators.isInUse(ios26, [ios27]))
        XCTAssertFalse(Simulators.isInUse("com.apple.CoreSimulator.SimRuntime.iOS-2", [ios27]))
    }

    func testASystemInUseIsNeverTicked() throws {
        let idle = try systems(inUse: [])
        XCTAssertEqual(idle.filter(\.selected).map(\.system), [ios26])   // old, and not used in 90 days
        XCTAssertEqual(idle.filter(\.inUse), [])

        let busy = try systems(inUse: [ios26])
        XCTAssertEqual(busy.filter(\.selected), [])
        XCTAssertEqual(busy.filter(\.inUse).map(\.label), ["iOS 26.5 simulator (in use now)"])
    }

    @MainActor
    func testTickingTheCategoryOrTheRowSkipsASystemInUse() async throws {
        let junk = try model(inUse: [ios27])
        let running = try XCTUnwrap(junk.categories[0].items.first { $0.inUse })

        await SoundFX.shared.quietly { junk.toggleItem(category: "runtimes", item: running.url) }
        XCTAssertEqual(ticked(junk), [ios26])
        XCTAssertEqual(junk.categories[0].checkState, .on)   // everything that can be ticked is

        await SoundFX.shared.quietly {
            junk.toggleCategory("runtimes")
            XCTAssertEqual(ticked(junk), [])
            junk.toggleCategory("runtimes")
        }
        XCTAssertEqual(ticked(junk), [ios26])
    }

    @MainActor
    func testAsksOnlyWhenAPlatformWouldLoseItsLastSystem() async throws {
        let junk = try model(inUse: [])
        XCTAssertNil(junk.lastSystemWarning)   // the usual clean keeps iOS 27

        await SoundFX.shared.quietly { junk.toggleCategory("runtimes") }
        XCTAssertEqual(ticked(junk), [ios26, ios27])
        XCTAssertEqual(junk.lastSystemWarning, "iOS simulators won't open until Xcode downloads a system again (about \(Fmt.bytes(8_490_000_000))).")

        junk.categories = []
        XCTAssertNil(junk.lastSystemWarning)
    }

    // MARK: Cache folders

    /// User caches are listed as every folder in Caches, developer caches one by one. Both have to notice.
    func testACacheFolderWithALiveSocketIsLeftAlone() throws {
        // Kept short: a socket's whole path has to fit in 104 characters.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("B\(UUID().uuidString.prefix(8))")
        let folders = ["Idle", "Tool"].map { root.appendingPathComponent($0) }
        defer { try? FileManager.default.removeItem(at: root) }
        for f in folders {
            try FileManager.default.createDirectory(at: f.appendingPathComponent("run"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: f.appendingPathComponent("data"))
        }
        func offered(_ source: JunkRule.Source) -> [String] {
            let rule = JunkRule(id: "test", title: "", detail: "", icon: "", sources: [source], defaultOn: true, permanent: true)
            return JunkScanner.scan(rule: rule) { _ in }.items.map(\.label).sorted()
        }
        let user = JunkRule.Source.children(root.path)
        let developer = JunkRule.Source.paths(folders.map { .init(label: $0.lastPathComponent, path: $0.path) })

        let path = root.appendingPathComponent("Tool/run/tool.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        XCTAssertLessThan(path.utf8.count, MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)
        XCTAssertEqual(offered(user), ["Idle"])
        XCTAssertEqual(offered(developer), ["Idle"])

        close(fd)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))   // left behind, but nobody answers on it
        XCTAssertEqual(offered(user), ["Idle", "Tool"])
        XCTAssertEqual(offered(developer), ["Idle", "Tool"])
    }

    func testOnlySocketsInsideTheFolderCount() {
        let sockets = ["/c/Tool/a.sock", "/c/Other/deep/b.sock", "/c/loose.sock", "/cache/Else/c.sock", "tool.sock"]
        XCTAssertEqual(JunkScanner.inUse(in: "/c", sockets: sockets), ["Tool", "Other", "loose.sock"])
    }

    /// The Running screen finds virtual machines by their open files, listed by the same code as the sockets.
    func testOpenFilesAreStillFound() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BreezeTests-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        XCTAssertTrue(RunningScanner.openFiles(getpid()).contains { $0.hasSuffix(url.lastPathComponent) })
        try handle.close()
        XCTAssertFalse(RunningScanner.openFiles(getpid()).contains { $0.hasSuffix(url.lastPathComponent) })
    }

    // MARK: Helpers

    /// `simctl list devices -j`, with one idle iOS 26.5 simulator and one iOS 27.0 simulator in the given state.
    private func devices(_ state: String) throws -> [String: Any] {
        try json("""
        { "devices" : {
            "\(ios26)" : [ { "name" : "iPhone 17", "state" : "Shutdown" } ],
            "\(ios27)" : [ { "name" : "iPhone 18", "state" : "Shutdown" }, { "name" : "iPad", "state" : "\(state)" } ]
        } }
        """)
    }

    /// `simctl runtime list -j`, with iOS 26.5 last used in August and iOS 27.0, the newest.
    private func systems(inUse: Set<String>) throws -> [JunkItem] {
        let root = try json("""
        {
            "A" : { "identifier" : "A", "version" : "26.5", "platformIdentifier" : "com.apple.platform.iphonesimulator",
                    "runtimeIdentifier" : "\(ios26)", "sizeBytes" : 8490000000, "deletable" : true, "lastUsedAt" : "2026-08-01T08:16:40Z" },
            "B" : { "identifier" : "B", "version" : "27.0", "platformIdentifier" : "com.apple.platform.iphonesimulator",
                    "runtimeIdentifier" : "\(ios27)", "sizeBytes" : 8070000000, "deletable" : true, "lastUsedAt" : "2026-12-24T15:50:00Z" }
        }
        """)
        return Simulators.runtimes(try XCTUnwrap(root as? [String: [String: Any]]), inUse: inUse)
    }

    @MainActor
    private func model(inUse: Set<String>) throws -> JunkModel {
        let junk = JunkModel()
        junk.categories = [JunkCategory(id: "runtimes", title: "", detail: "", icon: "", permanent: true, items: try systems(inUse: inUse), denied: false)]
        return junk
    }

    @MainActor
    private func ticked(_ junk: JunkModel) -> Set<String> {
        Set(junk.categories.flatMap(\.items).filter(\.selected).compactMap(\.system))
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}
