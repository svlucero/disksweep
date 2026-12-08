import XCTest
@testable import DiskSweep

final class DiskSweepTests: XCTestCase {

    // MARK: - Byte formatting

    func testByteFormatterUsesDecimalUnits() {
        // 1_000_000_000 bytes is 1 GB in decimal (SI) units, per the spec.
        let formatted = ByteFormatter.string(fromByteCount: 1_000_000_000)
        XCTAssertTrue(formatted.contains("GB"), "Expected GB, got \(formatted)")
    }

    func testFormattedSizeOnDiskItem() {
        let item = makeItem(name: "x", size: 50_000_000)
        XCTAssertTrue(item.formattedSize.contains("MB"), "Expected MB, got \(item.formattedSize)")
    }

    func testDiskUsageFormatsTotalCapacity() {
        let usage = DiskUsage(total: 1_000_000_000, free: 250_000_000)

        XCTAssertEqual(usage.totalFormatted, ByteFormatter.string(fromByteCount: 1_000_000_000))
    }

    // MARK: - Disk access

    @MainActor
    func testReadableDiskScansImmediatelyWithoutFolderSelection() async throws {
        let root = try makeTempTree([("folder", 2_000)])
        defer { try? FileManager.default.removeItem(at: root) }

        let vm = DiskSweepViewModel(
            scanner: DiskScanner(rootURL: root),
            homeURL: root,
            volumes: [DiskVolume(url: root, name: "Fixture")]
        )

        XCTAssertNotNil(vm.diskUsage)
        await vm.scan()
        XCTAssertEqual(vm.scanState, .done)
        XCTAssertEqual(vm.allItems.map(\.name), ["folder"])
    }

    @MainActor
    func testDeniedDiskAccessIsSkippedWithoutShowingPermissionUI() async throws {
        let root = try makeTempTree([("folder", 2_000)])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)

        let vm = DiskSweepViewModel(
            scanner: DiskScanner(rootURL: root),
            homeURL: root,
            volumes: [DiskVolume(url: root, name: "Fixture")]
        )

        await vm.scan()
        XCTAssertEqual(vm.scanState, .done)
        XCTAssertTrue(vm.allItems.isEmpty)
    }

    // MARK: - Threshold filtering

    @MainActor
    func testFilteringExcludesItemsBelowThreshold() {
        let vm = DiskSweepViewModel(scanner: DiskScanner())
        vm.setItemsForTesting([
            makeItem(name: "big", size: 200_000_000),
            makeItem(name: "small", size: 20_000_000),
        ])

        vm.threshold = .mb100
        XCTAssertEqual(vm.filteredItems.map(\.name), ["big"])

        vm.threshold = .mb10
        XCTAssertEqual(Set(vm.filteredItems.map(\.name)), ["big", "small"])
    }

    @MainActor
    func testThresholdBoundaryIsInclusive() {
        let vm = DiskSweepViewModel()
        vm.setItemsForTesting([makeItem(name: "exact", size: 50_000_000)])
        vm.threshold = .mb50
        XCTAssertEqual(vm.filteredItems.map(\.name), ["exact"])
    }

    @MainActor
    func testThresholdHidesChildrenBelowLimit() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("disksweep-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Top-level dir "big" with a 12 MB file (above) and a 1 MB file (below).
        let big = root.appendingPathComponent("big")
        try fm.createDirectory(at: big, withIntermediateDirectories: true)
        try Data(count: 12_000_000).write(to: big.appendingPathComponent("large.bin"))
        try Data(count: 1_000_000).write(to: big.appendingPathComponent("tiny.bin"))

        let vm = DiskSweepViewModel(scanner: DiskScanner(rootURL: root))
        vm.threshold = .mb10
        await vm.scan()

        // Expand the top-level node.
        let rootNode = try XCTUnwrap(vm.visibleNodes.first { $0.name == "big" })
        await vm.toggleExpand(rootNode)

        let visibleNames = vm.visibleNodes.map(\.name)
        XCTAssertTrue(visibleNames.contains("large.bin"), "Expected the 12 MB file to show")
        XCTAssertFalse(visibleNames.contains("tiny.bin"), "1 MB file should be hidden below 10 MB threshold")
    }

    @MainActor
    func testNestedScanResultAppearsOnlyUnderItsParent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("disksweep-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let parent = root.appendingPathComponent("parent")
        let child = parent.appendingPathComponent("child")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try Data(count: 12_000_000).write(to: child.appendingPathComponent("payload.bin"))

        let vm = DiskSweepViewModel(scanner: DiskScanner(rootURL: root))
        vm.threshold = .mb10
        await vm.scan()

        XCTAssertEqual(vm.rootNodes.map(\.name), ["parent"])

        let parentNode = try XCTUnwrap(vm.rootNodes.first)
        await vm.toggleExpand(parentNode)

        XCTAssertEqual(vm.visibleNodes.map(\.name), ["parent", "child"])
        XCTAssertEqual(vm.visibleNodes.last?.depth, 1)
    }

    @MainActor
    func testSelectingVolumeScansItsRootAndClearsPreviousResults() async throws {
        let firstRoot = try makeTempTree([("first", 2_000)])
        let secondRoot = try makeTempTree([("second", 3_000)])
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }

        let firstVolume = DiskVolume(url: firstRoot, name: "First")
        let secondVolume = DiskVolume(url: secondRoot, name: "Second")
        let vm = DiskSweepViewModel(
            volumes: [firstVolume, secondVolume],
            initialVolumeURL: firstRoot
        )
        XCTAssertEqual(Set(vm.volumes), Set([firstVolume, secondVolume]))

        await vm.scan()
        XCTAssertEqual(vm.allItems.map(\.name), ["first"])

        vm.selectVolume(secondVolume)
        XCTAssertTrue(vm.allItems.isEmpty)
        XCTAssertEqual(vm.scanState, .idle)
        XCTAssertEqual(vm.selectedVolume, secondVolume)

        await vm.scan()
        XCTAssertEqual(vm.allItems.map(\.name), ["second"])
    }

    func testMountedVolumesOnlyContainsBrowsableVolumes() {
        let volumes = DiskVolume.mounted()

        XCTAssertTrue(volumes.allSatisfy { volume in
            (try? volume.url.resourceValues(forKeys: [.volumeIsBrowsableKey]))?.volumeIsBrowsable == true
        })
    }

    // MARK: - Sorting

    func testScannerSortsBySizeDescending() async throws {
        let root = try makeTempTree([
            ("alpha", 1_000),
            ("beta", 5_000),
            ("gamma", 3_000),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let scanner = DiskScanner(rootURL: root)
        let items = await scanner.scan()

        XCTAssertEqual(items.map(\.name), ["beta", "gamma", "alpha"])
        XCTAssertTrue(zip(items, items.dropFirst()).allSatisfy { $0.size >= $1.size })
    }

    // MARK: - Scanner against a fixture

    func testScannerSkipsFilesAndKeepsDirectories() async throws {
        let root = try makeTempTree([("onlydir", 2_000)])
        // Drop a loose file directly under root — should be ignored.
        let loose = root.appendingPathComponent("loose.txt")
        try Data(count: 999).write(to: loose)
        defer { try? FileManager.default.removeItem(at: root) }

        let scanner = DiskScanner(rootURL: root)
        let items = await scanner.scan()

        XCTAssertEqual(items.map(\.name), ["onlydir"])
    }

    func testScannerReportsProgressReachingOne() async throws {
        let root = try makeTempTree([("a", 100), ("b", 200)])
        defer { try? FileManager.default.removeItem(at: root) }

        let scanner = DiskScanner(rootURL: root)
        actor Box { var last = 0.0; func set(_ v: Double) { last = v } }
        let box = Box()
        _ = await scanner.scan { v in Task { await box.set(v) } }
        // Allow the detached progress tasks to drain.
        try await Task.sleep(nanoseconds: 50_000_000)
        let last = await box.last
        XCTAssertEqual(last, 1.0, accuracy: 0.0001)
    }

    // MARK: - Tree navigation (children)

    func testChildrenListsFilesAndDirectoriesSortedBySize() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("disksweep-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // A subdirectory (big) and a loose file (small).
        let sub = root.appendingPathComponent("subdir")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(count: 8_000).write(to: sub.appendingPathComponent("inner.bin"))
        try Data(count: 1_000).write(to: root.appendingPathComponent("file.bin"))

        let scanner = DiskScanner(rootURL: root)
        let children = await scanner.children(of: root)

        XCTAssertEqual(children.map(\.name), ["subdir", "file.bin"])
        XCTAssertTrue(children[0].isDirectory)
        XCTAssertFalse(children[1].isDirectory)
        XCTAssertGreaterThan(children[0].size, children[1].size)
    }

    func testChildrenOfFileOrMissingPathIsEmpty() async throws {
        let scanner = DiskScanner()
        let missing = URL(fileURLWithPath: "/tmp/disksweep-does-not-exist-\(UUID().uuidString)")
        let children = await scanner.children(of: missing)
        XCTAssertTrue(children.isEmpty)
    }

    // MARK: - Cached directory sizes

    func testScanMeasuresNestedAllocatedSizesIncludingLooseFilesAndEmptyDirectories() async throws {
        let fm = FileManager.default
        let root = try makeTempTree([])
        defer { try? fm.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let nested = parent.appendingPathComponent("nested")
        let deep = nested.appendingPathComponent("deep")
        let empty = parent.appendingPathComponent("empty")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let directFile = parent.appendingPathComponent("direct.bin")
        let nestedFile = nested.appendingPathComponent("nested.bin")
        let deepFile = deep.appendingPathComponent("deep.bin")
        try Data(count: 12_000).write(to: directFile)
        try Data(count: 32_000).write(to: nestedFile)
        try Data(count: 64_000).write(to: deepFile)
        try Data(count: 100_000).write(to: root.appendingPathComponent("excluded.bin"))
        let deepSize = try allocatedSize(of: deepFile)
        let nestedSize = try allocatedSize(of: nestedFile) + deepSize
        let parentSize = try allocatedSize(of: directFile) + nestedSize

        let scanner = DiskScanner(rootURL: root)
        let items = await scanner.scan()
        XCTAssertEqual(Set(items.map(\.name)), ["parent", "nested", "empty"])
        XCTAssertEqual(items.first { $0.name == "parent" }?.size, parentSize)
        XCTAssertEqual(items.first { $0.name == "nested" }?.size, nestedSize)
        XCTAssertEqual(items.first { $0.name == "empty" }?.size, 0)

        let children = await scanner.children(of: nested)
        XCTAssertEqual(children.first { $0.name == "deep" }?.size, deepSize)
        XCTAssertTrue(zip(children, children.dropFirst()).allSatisfy { $0.size >= $1.size })
    }

    func testScanTraversesEachTreeOnceAndExpansionReusesDeepDirectorySizes() async throws {
        let root = try makeTempTree([])
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent("parent/child/deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data(count: 8_000).write(to: deep.appendingPathComponent("payload.bin"))
        let scanner = DiskScanner(rootURL: root)

        _ = await scanner.scan()
        let scanTraversals = await scanner.directoryTraversalCount
        XCTAssertEqual(scanTraversals, 1, "The nested tree should be measured in one traversal")

        _ = await scanner.children(of: root.appendingPathComponent("parent"))
        _ = await scanner.children(of: root.appendingPathComponent("parent/child"))
        _ = await scanner.children(of: deep)
        let expansionTraversals = await scanner.directoryTraversalCount
        XCTAssertEqual(expansionTraversals, scanTraversals, "Expansion should only list immediate entries")
    }

    func testDeepDirectorySizesRemainCachedUntilRescan() async throws {
        let root = try makeTempTree([])
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let child = parent.appendingPathComponent("child")
        let deep = child.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let payload = deep.appendingPathComponent("payload.bin")
        try Data(count: 4_000).write(to: payload)
        let originalSize = try allocatedSize(of: payload)
        let scanner = DiskScanner(rootURL: root)
        _ = await scanner.scan()

        try Data(count: 128_000).write(to: payload)
        let updatedSize = try allocatedSize(of: payload)
        XCTAssertGreaterThan(updatedSize, originalSize)
        let cachedChildren = await scanner.children(of: parent)
        let cachedDeepChildren = await scanner.children(of: child)
        XCTAssertEqual(cachedChildren.first { $0.name == "child" }?.size, originalSize)
        XCTAssertEqual(cachedDeepChildren.first { $0.name == "deep" }?.size, originalSize)

        _ = await scanner.scan()
        let refreshedChildren = await scanner.children(of: parent)
        let refreshedDeepChildren = await scanner.children(of: child)
        XCTAssertEqual(refreshedChildren.first { $0.name == "child" }?.size, updatedSize)
        XCTAssertEqual(refreshedDeepChildren.first { $0.name == "deep" }?.size, updatedSize)
    }

    func testDeletionInvalidatesAncestorAndDeletedSubtreeSizes() async throws {
        let root = try makeTempTree([])
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let removed = parent.appendingPathComponent("removed")
        let kept = parent.appendingPathComponent("kept")
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data(count: 64_000).write(to: removed.appendingPathComponent("payload.bin"))
        let keptFile = kept.appendingPathComponent("payload.bin")
        try Data(count: 8_000).write(to: keptFile)
        let keptSize = try allocatedSize(of: keptFile)
        let scanner = DiskScanner(rootURL: root)
        _ = await scanner.scan()

        try FileManager.default.removeItem(at: removed)
        await scanner.invalidateSizes(afterDeleting: removed)
        let roots = await scanner.children(of: root)
        XCTAssertEqual(roots.first { $0.name == "parent" }?.size, keptSize)
        let remaining = await scanner.children(of: parent)
        XCTAssertEqual(remaining.map(\.name), ["kept"])
        XCTAssertEqual(remaining.first?.size, keptSize)

        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        let replacement = removed.appendingPathComponent("replacement.bin")
        try Data(count: 128_000).write(to: replacement)
        let recreatedChildren = await scanner.children(of: parent)
        XCTAssertEqual(
            recreatedChildren.first { $0.name == "removed" }?.size,
            try allocatedSize(of: replacement),
            "Recreated paths must not reuse a deleted directory's cached size"
        )
    }

    func testScanDoesNotFollowSymbolicLinksToOtherDirectoryTrees() async throws {
        let root = try makeTempTree([("parent", 8_000)])
        let external = try makeTempTree([("external", 128_000)])
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: external)
        }
        let parent = root.appendingPathComponent("parent")
        try FileManager.default.createSymbolicLink(
            at: parent.appendingPathComponent("external-link"),
            withDestinationURL: external
        )
        try FileManager.default.createSymbolicLink(
            at: parent.appendingPathComponent("cycle"),
            withDestinationURL: parent
        )
        let expectedSize = try allocatedSize(of: parent.appendingPathComponent("data.bin"))
        let scanner = DiskScanner(rootURL: root)
        let items = await scanner.scan()

        XCTAssertEqual(items.first { $0.name == "parent" }?.size, expectedSize)
        XCTAssertFalse(items.contains { $0.name == "external-link" || $0.name == "cycle" })
        let children = await scanner.children(of: parent)
        XCTAssertFalse(children.contains { $0.isDirectory && ($0.name == "external-link" || $0.name == "cycle") })
    }

    @MainActor
    func testDeleteSelectedInvalidatesSizesBeforeReloadingTree() async throws {
        let root = try makeTempTree([])
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let removed = parent.appendingPathComponent("removed")
        let kept = parent.appendingPathComponent("kept")
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data(count: 12_000_000).write(to: removed.appendingPathComponent("payload.bin"))
        let keptFile = kept.appendingPathComponent("payload.bin")
        try Data(count: 12_000_000).write(to: keptFile)
        let keptSize = try allocatedSize(of: keptFile)
        let vm = DiskSweepViewModel(scanner: DiskScanner(rootURL: root))
        vm.threshold = .mb10
        await vm.scan()
        let parentNode = try XCTUnwrap(vm.rootNodes.first)
        await vm.toggleExpand(parentNode)
        let removedNode = try XCTUnwrap(parentNode.children?.first { $0.name == "removed" })
        vm.selection = [removedNode.id]

        await vm.deleteSelected()
        XCTAssertNil(vm.deleteError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: removed.path))
        XCTAssertEqual(parentNode.children?.map(\.name), ["kept"])
        XCTAssertEqual(parentNode.size, keptSize)
        XCTAssertEqual(vm.allItems.first { $0.name == "parent" }?.size, keptSize)

        vm.threshold = .mb50
        vm.threshold = .mb10
        let rebuiltParent = try XCTUnwrap(vm.rootNodes.first)
        await vm.toggleExpand(rebuiltParent)
        XCTAssertEqual(rebuiltParent.children?.map(\.name), ["kept"])
        XCTAssertEqual(rebuiltParent.children?.first?.size, keptSize)
    }

    // MARK: - Helpers

    private func allocatedSize(of url: URL) throws -> Int64 {
        let freshURL = URL(fileURLWithPath: url.path)
        let values = try freshURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .totalFileSizeKey, .fileSizeKey])
        return Int64(values.totalFileAllocatedSize ?? values.totalFileSize ?? values.fileSize ?? 0)
    }

    private func makeItem(name: String, size: Int64) -> DiskItem {
        DiskItem(
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            name: name,
            parentLabel: "~/",
            size: size
        )
    }

    /// Builds a temporary directory containing one subdirectory per entry, each
    /// holding a single file of the requested size (bytes).
    private func makeTempTree(_ entries: [(String, Int)]) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("disksweep-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, size) in entries {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(count: size).write(to: dir.appendingPathComponent("data.bin"))
        }
        return root
    }
}
