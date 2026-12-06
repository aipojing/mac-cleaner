import Foundation
import Testing
@testable import MacCleanerCore

/// M2 遗留的分类缺口：真实扫描里仍被当作普通 `user-file` 的三类文件。
/// 只改变分类标签（从而影响批量资格），不扩大受保护子树。
/// 注意：大文件扫描整体跳过名为 `Library` 的目录，夹具因此放在其外。
@Suite("Large file classification gaps")
struct LargeFileClassificationGapTests {
    private static let threshold: Int64 = 4 * 1024
    private static let payload = String(repeating: "x", count: 16 * 1024)

    private func classify(_ relative: String) async throws -> CleanableItem {
        let home = try TemporaryHome.fixture(files: [relative: Self.payload])
        defer { home.remove() }
        let module = LargeFileScannerModule(
            scanRoot: home.path, minAllocatedSize: Self.threshold, limit: 100, homeDirectory: home.path
        )
        let items = try await module.scan(context: ScanContext()).items
        return try #require(items.first { $0.path == home.path(relative) }, "缺少条目 \(relative)")
    }

    private func expectTag(_ relative: String, _ expected: String) async throws {
        let item = try await classify(relative)
        #expect(item.evidenceTags.contains(expected), "\(relative) 应带 \(expected)，实际 \(item.evidenceTags)")
        if expected != "user-file" {
            #expect(!item.evidenceTags.contains("user-file"))
            #expect(!CleanupSelectionPolicy.isBulkEligible(item), "\(relative) 不应具备批量资格")
        }
    }

    @Test(
        "缺口 1：任意位置 HuggingFace 缓存 hub/models-- 或 hub/datasets-- 下 blobs/ 内的文件为 model-weights",
        arguments: [
            "Downloads/lm-studio/hub/models--org--name/blobs/0a1b2c",
            "work/hf/hub/datasets--org--set/blobs/3d4e5f",
            "tools/app/hub/models--a--b/blobs/sub/abc",
        ]
    )
    func huggingFaceBlobsAnywhere(relative: String) async throws {
        try await expectTag(relative, "model-weights")
    }

    @Test(
        "缺口 1 反例：hub 仓库目录外或不在 blobs/ 下的文件仍为 user-file",
        arguments: [
            "work/hub/models--a--b/notes.bin",
            "work/hub/other--a/blobs/x",
            "work/models--a--b/blobs/x",
        ]
    )
    func huggingFaceNonBlobsStayUserFiles(relative: String) async throws {
        try await expectTag(relative, "user-file")
    }

    @Test(
        "缺口 2：模型扩展名加下载中后缀为 model-weights",
        arguments: [
            "Downloads/model.safetensors.partial",
            "Downloads/llama-3.gguf.partial",
            "Downloads/model.safetensors.incomplete",
            "Downloads/MODEL.GGUF.INCOMPLETE",
            "Downloads/net.onnx.part",
        ]
    )
    func partialModelDownloads(relative: String) async throws {
        try await expectTag(relative, "model-weights")
    }

    @Test(
        "缺口 2 反例：非模型扩展名的下载中文件仍为 user-file",
        arguments: ["Downloads/movie.mp4.partial", "Downloads/archive.zip.incomplete", "Downloads/notes.partial"]
    )
    func partialNonModelDownloadsStayUserFiles(relative: String) async throws {
        try await expectTag(relative, "user-file")
    }

    @Test(
        "缺口 3：system-images/ 之下与 .avd/ 目录内的 *.img 为 vm-disk",
        arguments: [
            "Android/sdk/system-images/android-34/google_apis/arm64-v8a/system.img",
            "sdk/system-images/android-33/default/x86_64/vendor.img",
            "avds/Pixel_7.avd/userdata-qemu.img",
            ".android/avd/Pixel_7_API_34.avd/cache.img",
        ]
    )
    func androidEmulatorImages(relative: String) async throws {
        try await expectTag(relative, "vm-disk")
    }

    @Test(
        "缺口 3 反例：其他位置的 *.img 与 .avd 内的非 img 文件不判为 vm-disk",
        arguments: [
            ("Pictures/disk.img", "user-file"),
            ("avds/Pixel_7.avd/snapshot.pb", "user-file"),
        ]
    )
    func otherImagesNotVMDisk(relative: String, expected: String) async throws {
        try await expectTag(relative, expected)
    }

    @Test("缺口 1–3 不扩大受保护子树：新分类的位置不落入大文件模块的受保护子树")
    func protectedSubtreesUnchanged() {
        let home = "/Users/fixture"
        let policy = DeletionPolicyCatalog(home: home).policy(for: .largeFiles)
        let zones = LargeFileProtection.zones(home: home).map(\.path)
        #expect(Set(policy.protectedSubtrees).subtracting(zones) == Set([
            "/System", "/usr/bin", "/usr/lib", "/usr/sbin", "/usr/share", "/bin", "/sbin", "/private/var/db",
        ]))
        #expect(Set(zones) == Set([
            "\(home)/.colima", "\(home)/.lima", "\(home)/.orbstack", "\(home)/.cache/huggingface/hub",
        ]))
    }
}
