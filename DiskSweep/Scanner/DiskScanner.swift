import Foundation

/// Walks a configured volume root to depth 2 and reports the directories found,
/// sorted by size descending. Runs entirely off the main thread.
actor DiskScanner {

    /// Maximum depth, relative to the configured root, that is scanned.
    /// Depth 1 == direct children of the volume root; depth 2 == grandchildren.
    static let maxDepth = 2

    private let fileManager: FileManager
    nonisolated let rootURL: URL
    private let mountedVolumePaths: Set<String>
    /// Directory totals from the latest scan; file entries are not retained.
    private var directorySizes: [String: Int64] = [:]
    /// Lifetime recursive traversal count for performance diagnostics.
    private(set) var directoryTraversalCount = 0

    init(
        fileManager: FileManager = .default,
        rootURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileManager = fileManager
        self.rootURL = rootURL
        let mountedURLs = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        self.mountedVolumePaths = Set(mountedURLs.map { $0.standardizedFileURL.path })
    }

    /// Scans the root directory to `maxDepth`, returning directories sorted by
    /// size descending.
    ///
    /// - Parameter progress: Called on the actor with a value in `0.0...1.0` as
    ///   the scan advances. Useful for driving a progress bar.
    func scan(progress: (@Sendable (Double) -> Void)? = nil) -> [DiskItem] {
        directorySizes.removeAll(keepingCapacity: true)
        // Collect the top-level directories first so we can report meaningful
        // progress as each one is fully measured.
        let topLevel = directories(in: rootURL)
        guard !topLevel.isEmpty else {
            progress?(1.0)
            return []
        }

        var items: [DiskItem] = []
        let total = Double(topLevel.count)

        for (index, dir) in topLevel.enumerated() {
            items.append(contentsOf: collect(at: dir, depth: 1))
            progress?(Double(index + 1) / total)
        }

        return items.sorted { $0.size > $1.size }
    }

    /// Lists the immediate children (files and directories) of `url`, each with
    /// its size, sorted by size descending. Directories report their total size
    /// on disk; files report their own size. Used for lazy tree navigation.
    func children(of url: URL) -> [DiskEntry] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .totalFileSizeKey, .fileSizeKey],
            options: []
        ) else {
            return []
        }

        var entries: [DiskEntry] = []
        for child in contents {
            guard !isNestedMountPoint(child) else { continue }
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { continue }
            guard values.isSymbolicLink != true else { continue }
            let isDir = values.isDirectory == true
            let size: Int64
            if isDir {
                guard let measured = directorySize(at: child) else { continue }
                size = measured
            } else {
                size = fileSize(at: child)
            }
            entries.append(
                DiskEntry(
                    url: child,
                    name: child.lastPathComponent,
                    size: size,
                    isDirectory: isDir
                )
            )
        }
        return entries.sorted { $0.size > $1.size }
    }

    /// Drops deleted subtrees and ancestor totals, preserving unrelated cached sizes.
    func invalidateSizes(afterDeleting url: URL) {
        // Resolve existing ancestors consistently even after the target is gone.
        let path = url.resolvingSymlinksInPath().path
        directorySizes = directorySizes.filter { cachedPath, _ in
            cachedPath != path && !cachedPath.hasPrefix(path + "/")
                && !path.hasPrefix(cachedPath == "/" ? "/" : cachedPath + "/")
        }
    }

    // MARK: - Private

    /// Size of a single regular file (allocated, falling back to logical).
    private func fileSize(at url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .totalFileSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        let size = values.totalFileAllocatedSize ?? values.totalFileSize ?? values.fileSize ?? 0
        return Int64(size)
    }

    /// Recursively collects directory items at `url` and, while within depth,
    /// its subdirectories.
    private func collect(at url: URL, depth: Int) -> [DiskItem] {
        var result: [DiskItem] = []

        if let item = makeItem(for: url) {
            result.append(item)
        }

        if depth < Self.maxDepth {
            for child in directories(in: url) {
                result.append(contentsOf: collect(at: child, depth: depth + 1))
            }
        }

        return result
    }

    /// Returns the immediate subdirectories of `url`, skipping files,
    /// permission-denied entries, and anything unreadable.
    private func directories(in url: URL) -> [URL] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }

        return contents.filter { child in
            guard !isNestedMountPoint(child) else { return false }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }

    /// Builds a `DiskItem` for a directory, measuring its total size on disk.
    /// Returns `nil` when the size can't be determined (permission denied,
    /// symlink, etc.) so the caller can skip it.
    private func makeItem(for url: URL) -> DiskItem? {
        guard let size = directorySize(at: url) else { return nil }

        return DiskItem(
            url: url,
            name: url.lastPathComponent,
            parentLabel: parentLabel(for: url),
            size: size
        )
    }

    /// Measures an entire subtree once, finalizing directory totals as the
    /// enumerator leaves each directory. Memory grows with directories, not files.
    private func directorySize(at url: URL) -> Int64? {
        let rootPath = url.resolvingSymlinksInPath().path
        if let cached = directorySizes[rootPath] { return cached }

        let keys: Set<URLResourceKey> = [
            .totalFileSizeKey, .totalFileAllocatedSizeKey, .isRegularFileKey,
            .isDirectoryKey, .isSymbolicLinkKey
        ]
        guard fileManager.isReadableFile(atPath: rootPath),
              let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: { _, _ in true }
              ) else { return nil }

        directoryTraversalCount += 1
        // Foundation enumerates depth-first. Fold completed directories into
        // their parent rather than revisiting descendants for every ancestor.
        var stack: [(path: String, size: Int64)] = [(rootPath, 0)]
        func finishDirectory() {
            let completed = stack.removeLast()
            directorySizes[completed.path] = completed.size
            if !stack.isEmpty { stack[stack.count - 1].size += completed.size }
        }

        for case let entry as URL in enumerator {
            while stack.count > enumerator.level {
                finishDirectory()
            }
            guard let values = try? entry.resourceValues(forKeys: keys) else {
                enumerator.skipDescendants()
                continue
            }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
            } else if values.isDirectory == true {
                guard !isNestedMountPoint(entry),
                      fileManager.isReadableFile(atPath: entry.path) else {
                    enumerator.skipDescendants()
                    continue
                }
                stack.append((entry.resolvingSymlinksInPath().path, 0))
            } else if values.isRegularFile == true {
                stack[stack.count - 1].size += Int64(values.totalFileAllocatedSize ?? values.totalFileSize ?? 0)
            }
        }
        while !stack.isEmpty { finishDirectory() }
        return directorySizes[rootPath]
    }

    /// Prevents a scan of one volume from traversing another volume mounted below it.
    private func isNestedMountPoint(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path != rootURL.standardizedFileURL.path && mountedVolumePaths.contains(path)
    }

    /// An abbreviated label for the parent directory, relative to the scan root.
    private func parentLabel(for url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        let rootPath = rootURL.standardizedFileURL.path
        let parentPath = parent.standardizedFileURL.path

        if parentPath == rootPath {
            return "./"
        }
        if parentPath.hasPrefix(rootPath == "/" ? "/" : rootPath + "/") {
            let prefix = rootPath == "/" ? 1 : rootPath.count + 1
            let relative = String(parentPath.dropFirst(prefix))
            return relative + "/"
        }
        return parent.lastPathComponent + "/"
    }
}
