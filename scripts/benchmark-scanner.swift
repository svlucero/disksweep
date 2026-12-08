import Foundation

// Compile with the scanner implementation being measured:
// swiftc -O -parse-as-library DiskSweep/Scanner/DiskScanner.swift \
//   DiskSweep/Models/DiskItem.swift scripts/benchmark-scanner.swift \
//   -o /tmp/disksweep-scanner-benchmark
// Run /tmp/disksweep-scanner-benchmark. Fixtures are temporary and removed on exit.
@main
struct ScannerBenchmark {
    static func main() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("disksweep-benchmark-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }

        // 5,760 files in 313 directories, with three navigable levels.
        for child in 0..<24 {
            for deep in 0..<12 {
                let directory = root.appendingPathComponent("parent/child\(child)/deep\(deep)")
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                for file in 0..<20 {
                    try Data(count: 1_024).write(to: directory.appendingPathComponent("file\(file).bin"))
                }
            }
        }

        var scanTimes: [Double] = []
        var expansionTimes: [Double] = []
        for _ in 0..<3 {
            let scanner = DiskScanner(rootURL: root)
            let start = Date()
            let items = await scanner.scan()
            scanTimes.append(Date().timeIntervalSince(start) * 1_000)
            let expansionStart = Date()
            let first = await scanner.children(of: root.appendingPathComponent("parent"))
            let second = await scanner.children(of: root.appendingPathComponent("parent/child0"))
            let third = await scanner.children(of: root.appendingPathComponent("parent/child0/deep0"))
            expansionTimes.append(Date().timeIntervalSince(expansionStart) * 1_000)
            guard items.count == 25, first.count == 24, second.count == 12, third.count == 20 else {
                fatalError("Unexpected fixture results")
            }
        }
        print(String(format: "Median scan: %.2f ms; expand three levels: %.2f ms (3 runs)",
                     scanTimes.sorted()[1], expansionTimes.sorted()[1]))
    }
}
