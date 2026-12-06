import Foundation
import Testing
@testable import MacCleanerCore

/// Android SDK 各子扫描在夹具上的产出（build-tools、CMake、system-images、AVD）。
@Suite("Android SDK 夹具扫描")
struct AndroidSDKFixtureScanTests {
    private func scan(_ files: [String: String]) async throws -> (TemporaryHome, ScanResult) {
        let home = try TemporaryHome.fixture(files: files)
        let module = AndroidSDKModule(homeDirectory: home.url, environment: [:])
        let result = try await module.scan(context: moduleScanContext(for: module))
        return (home, result)
    }

    @Test("build-tools 每个可解析版本一条；无法解析的目录不产出")
    func buildToolsAreListed() async throws {
        let (home, result) = try await scan([
            "Library/Android/sdk/build-tools/33.0.1/aapt": "a",
            "Library/Android/sdk/build-tools/34.0.0/aapt": "b",
            "Library/Android/sdk/build-tools/latest/aapt": "c",
        ])
        defer { home.remove() }

        let items = result.items.filter { $0.subcategory == "build-tools" }
        #expect(Set(items.map(\.displayName)) == ["Build Tools 33.0.1", "Build Tools 34.0.0"])
    }

    @Test("CMake 至少两个版本才产出条目")
    func cmakeNeedsTwoVersions() async throws {
        let (single, singleResult) = try await scan(["Library/Android/sdk/cmake/3.22.1/bin": "a"])
        defer { single.remove() }
        #expect(!singleResult.items.contains { $0.subcategory == "cmake" })

        let (home, result) = try await scan([
            "Library/Android/sdk/cmake/3.18.1/bin": "a",
            "Library/Android/sdk/cmake/3.22.1/bin": "b",
        ])
        defer { home.remove() }
        #expect(result.items.filter { $0.subcategory == "cmake" }.count == 2)
    }

    @Test("system-images 按 API 目录列出，忽略非 android-XX 目录")
    func systemImagesAreListed() async throws {
        let (home, result) = try await scan([
            "Library/Android/sdk/system-images/android-34/google_apis/arm64-v8a/system.img": "img",
            "Library/Android/sdk/system-images/notes/readme": "x",
        ])
        defer { home.remove() }

        let items = result.items.filter { $0.subcategory == "system-images" }
        #expect(items.map(\.displayName) == ["模拟器镜像 android-34"])
    }

    @Test("AVD 每个虚拟设备一条，显示名去掉 .avd 后缀")
    func avdsAreListed() async throws {
        let (home, result) = try await scan([
            ".android/avd/Pixel_7.avd/userdata.img": "data",
        ])
        defer { home.remove() }

        let items = result.items.filter { $0.subcategory == "avd" }
        #expect(items.map(\.displayName) == ["AVD 虚拟设备 Pixel_7"])
    }
}
