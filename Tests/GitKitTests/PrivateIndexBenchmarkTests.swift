// Opt-in timing of a private index on a real checkout:
//
//   GITKIT_BENCH_REPO=/path/to/checkout swift test --filter PrivateIndexBenchmark
//
// The index lives in a temporary folder. The one-file-changed run appends a
// line to the first regular file at the root of HEAD's tree, then writes its
// original bytes back.
#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

@Suite("Private index benchmark",
       .enabled(if: ProcessInfo.processInfo.environment["GITKIT_BENCH_REPO"] != nil))
struct PrivateIndexBenchmarkTests {

    private let rounds = 10

    private static func milliseconds(_ block: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try block()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    private static func describe(_ samples: [Double]) -> String {
        let sorted = samples.sorted()
        return String(format: "median %.1f ms, min %.1f ms, max %.1f ms",
                      sorted[sorted.count / 2], sorted[0], sorted[sorted.count - 1])
    }

    @Test("seed, no-change refresh and one-file-changed refresh")
    func benchmark() throws {
        let path = try #require(ProcessInfo.processInfo.environment["GITKIT_BENCH_REPO"])
        let repository = try Repository.open(at: URL(fileURLWithPath: path))
        let workdir = try repository.requireWorkdir()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitKitBench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = try PrivateIndex(at: folder.appendingPathComponent("index"), repository: repository)

        let seed = try Self.milliseconds {
            try index.readTree()
            try index.refresh()
        }
        // Past the racy interval, so the seed's entries carry their stat.
        Thread.sleep(forTimeInterval: PrivateIndex.racyInterval + 0.2)
        let restamp = try Self.milliseconds { try index.refresh() }

        let unchanged = try (0..<rounds).map { _ in try Self.milliseconds { try index.refresh() } }

        let changedPath = try #require(try repository.lsTree().first { $0.kind == .blob && $0.mode == "100644" }?.path)
        let file = workdir.appendingPathComponent(changedPath)
        let original = try Data(contentsOf: file)
        defer { try? original.write(to: file) }
        let changed = try (0..<rounds).map { round in
            try (original + Data("\(round)\n".utf8)).write(to: file)
            var reported: [PrivateIndex.Change] = []
            let time = try Self.milliseconds { reported = try index.refresh() }
            #expect(reported.map(\.path) == [changedPath])
            return time
        }

        print("""
            PrivateIndex on \(workdir.path) (\(index.count) entries)
              seed (readTree + first refresh): \(String(format: "%.1f", seed)) ms
              restamping refresh after the racy interval: \(String(format: "%.1f", restamp)) ms
              no-change refresh: \(Self.describe(unchanged))
              one-file-changed refresh (\(changedPath)): \(Self.describe(changed))
            """)
    }
}
#endif
