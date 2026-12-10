import Foundation
import Testing
@testable import MacCleanerCore

@Suite("重复文件分组不读取文件系统")
struct DuplicateGroupsFromScanTests {
    @Test("groups(from:) 在路径不存在时仍返回分组，并沿用扫描时的修改时间")
    func groupsDoNotStatTheFilesystem() {
        let module = DuplicateFilesModule(scanRoot: "/missing-duplicate-root", minSize: 1)
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let items = [
            item(path: "/missing/a", hash: "abc", modified: older),
            item(path: "/missing/b", hash: "abc", modified: newer),
            item(path: "/missing/c", hash: "abc", modified: nil),
        ]
        let groups = module.groups(from: ScanResult(module: .duplicateFiles, items: items))
        #expect(groups.count == 1)
        #expect(groups[0].files.count == 3)
        #expect(groups[0].keepNewest().map(\.path) == ["/missing/a"])
    }

    @Test("没有修改时间的文件不参与保留最新")
    func undatedFilesStayOutOfKeepNewest() {
        let group = DuplicateGroup(
            id: "none",
            fileSize: 1,
            files: [
                DuplicateFile(path: "/a", size: 1, modifiedDate: nil),
                DuplicateFile(path: "/b", size: 1, modifiedDate: nil),
            ]
        )
        #expect(group.keepNewest().isEmpty)
    }

    @Test("扫描把修改时间带到条目上")
    func scanCarriesModificationTime() async throws {
        let directory = NSTemporaryDirectory() + "dup-mtime-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        for name in ["a.bin", "b.bin"] {
            let path = directory + "/" + name
            try Data(repeating: 7, count: 32).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        }
        let module = DuplicateFilesModule(scanRoot: directory, minSize: 1)
        let result = try await module.scan(context: ScanContext())
        #expect(result.items.count == 2)
        for found in result.items {
            let date = try #require(found.lastActivityDate)
            #expect(abs(date.timeIntervalSince(stamp)) < 1)
        }
        let groups = module.groups(from: result)
        #expect(groups.count == 1)
        #expect(groups[0].files.allSatisfy { $0.modifiedDate != nil })
    }

    private func item(path: String, hash: String, modified: Date?) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: (path as NSString).lastPathComponent,
            size: 10,
            category: .duplicateFiles,
            subcategory: hash,
            lastActivityDate: modified
        )
    }
}
