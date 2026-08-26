import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Shared traversal integration", .serialized)
struct SharedTraversalIntegrationTests {
    @Test("父子声明的模块共享一次目录遍历并保持输出顺序")
    func modulesShareTraversalSnapshotAndKeepOutputOrder() async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-traversal-\(UUID().uuidString)", isDirectory: true)
        let child = parent.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data(repeating: 0xA, count: 8_192)
            .write(to: child.appendingPathComponent("payload.bin"))
        defer { try? FileManager.default.removeItem(at: parent) }

        let recorder = SharedMeasurementRecorder()
        let modules: [any CleanerModule] = [
            DirectoryMeasurementModule(
                identifier: .developerCaches,
                declaredRoot: parent.path,
                measuredPath: child.path,
                recorder: recorder
            ),
            DirectoryMeasurementModule(
                identifier: .xcode,
                declaredRoot: child.path,
                measuredPath: child.path,
                recorder: recorder
            ),
        ]
        let entriesBefore = FTSTraversalGate.tracker.snapshot().totalEntries

        let results = try await ScanCoordinator(
            modules: modules,
            maxConcurrentModules: 2
        ).scan()

        let entriesAfter = FTSTraversalGate.tracker.snapshot().totalEntries
        let measurements = await recorder.measurements
        #expect(entriesAfter - entriesBefore == 1)
        #expect(measurements.count == 2)
        #expect(measurements[0] == measurements[1])
        #expect(results.map(\.module) == [.developerCaches, .xcode])
    }
}

private actor SharedMeasurementRecorder {
    private(set) var measurements: [DirectorySizeMeasurement] = []

    func record(_ measurement: DirectorySizeMeasurement) {
        measurements.append(measurement)
    }
}

private struct DirectoryMeasurementModule: CleanerModule {
    let identifier: ModuleIdentifier
    let declaredRoot: String
    let measuredPath: String
    let recorder: SharedMeasurementRecorder
    let displayName = "Directory Measurement"
    let description = "fixture"

    var directorySizeRoots: [String] { [declaredRoot] }

    func isAvailable() -> Bool { true }

    func scan(context: ScanContext) async throws -> ScanResult {
        let measurement = try await context.directoryMeasurement(at: measuredPath)
        await recorder.record(measurement)
        return ScanResult(module: identifier, items: [], scanDuration: 0)
    }

    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        CleanupReport(module: identifier)
    }
}
