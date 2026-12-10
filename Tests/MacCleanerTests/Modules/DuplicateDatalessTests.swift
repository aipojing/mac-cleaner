import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("重复文件跳过未下载的 iCloud 文件")
struct DuplicateDatalessTests {
    @Test("带 SF_DATALESS 的 stat 不参与比较，普通文件参与")
    func datalessStatIsExcludedFromComparison() {
        var dataless = stat()
        dataless.st_flags = UInt32(SF_DATALESS)
        #expect(DuplicateFilesModule.participatesInComparison(dataless) == false)

        var regular = stat()
        regular.st_flags = 0
        #expect(DuplicateFilesModule.participatesInComparison(regular) == true)
    }

    @Test("被跳过的文件记入扫描问题，且不进入重复组")
    func skippedDatalessFileIsReportedAndNotCompared() async throws {
        let directory = NSTemporaryDirectory() + "dup-dataless-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let payload = Data(repeating: 0x5A, count: 128)
        try payload.write(to: URL(fileURLWithPath: "\(directory)/a.bin"))
        try payload.write(to: URL(fileURLWithPath: "\(directory)/b.bin"))
        let cloudPath = "\(directory)/not-downloaded.bin"

        let module = DuplicateFilesModule(
            scanRoot: directory,
            minSize: 1,
            traversalExecutor: .shared,
            fileSnapshots: [
                snapshot(path: "\(directory)/a.bin", inode: 11, flags: 0),
                snapshot(path: "\(directory)/b.bin", inode: 12, flags: 0),
                snapshot(path: cloudPath, inode: 13, flags: UInt32(SF_DATALESS)),
            ]
        )
        let result = try await module.scan(context: ScanContext())

        #expect(result.issues.count == 1)
        #expect(result.issues[0].message == "1 个未下载到本机的 iCloud 文件未参与比较")
        let paths = Set(result.items.map(\.path))
        #expect(paths == ["\(directory)/a.bin", "\(directory)/b.bin"])
        #expect(!paths.contains(cloudPath))
    }

    private func snapshot(path: String, inode: UInt64, flags: UInt32) -> DuplicateFileSnapshot {
        DuplicateFileSnapshot(
            path: path,
            flags: flags,
            device: 1,
            inode: inode,
            mode: S_IFREG | 0o644,
            logicalSize: 128,
            blocks: 8,
            linkCount: 1,
            modificationTimeNanoseconds: 0
        )
    }
}
