import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Library 只在扫描根下跳过")
struct LibrarySkipDepthTests {
    @Test("重复文件与大文件跳过根下的 Library，仍扫描更深层的 Library")
    func nestedLibraryIsScanned() async throws {
        let payload = String(repeating: "x", count: 4096)
        let home = try TemporaryHome.fixture(files: [
            "Library/a": payload,
            "docs/Library/a": payload,
            "other/a": payload,
        ])
        defer { home.remove() }

        let duplicates = try await DuplicateFilesModule(scanRoot: home.path, minSize: 1)
            .scan(context: ScanContext())
        let duplicatePaths = Set(duplicates.items.map(\.path))
        #expect(!duplicatePaths.contains(home.path("Library/a")))
        #expect(duplicatePaths.contains(home.path("docs/Library/a")))
        #expect(duplicatePaths.contains(home.path("other/a")))

        let largeFiles = try await LargeFileScannerModule(
            scanRoot: home.path,
            minAllocatedSize: 1,
            homeDirectory: home.path
        ).scan(context: ScanContext())
        let largePaths = Set(largeFiles.items.map(\.path))
        #expect(!largePaths.contains(home.path("Library/a")))
        #expect(largePaths.contains(home.path("docs/Library/a")))
        #expect(largePaths.contains(home.path("other/a")))
    }
}
