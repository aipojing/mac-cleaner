import Foundation
import Darwin

/// 大文件的受限事实分类：虚拟机磁盘、数据库、模型权重、工具状态。
///
/// 只输出类型标签，不做风险判断；`CleanupSelectionPolicy` 负责解释这些标签
/// （四类均不具备批量资格）。判定顺序：vm-disk → database → model-weights → tool-state。
public enum LargeFileClassifier {
    public static let vmDiskTag = "vm-disk"
    public static let databaseTag = "database"
    public static let modelWeightsTag = "model-weights"
    public static let toolStateTag = "tool-state"

    /// 不具备批量资格的大文件标签。
    public static let restrictedTags: Set<String> = [vmDiskTag, databaseTag, modelWeightsTag, toolStateTag]

    static let vmRuntimeDirectories = [".colima", ".lima", ".orbstack", "Library/Containers/com.docker.docker"]
    static let vmDiskExtensions: Set<String> = ["qcow2", "vmdk", "vdi"]
    static let vmDiskFileNames: Set<String> = ["datadisk", "diffdisk", "basedisk", "Docker.raw"]
    static let databaseExtensions: Set<String> = ["sqlite", "sqlite3", "db"]
    static let modelWeightExtensions: Set<String> = ["safetensors", "gguf", "ckpt", "pt", "onnx"]
    static let huggingFaceHubMarker = "/huggingface/hub/"
    /// 任意位置的 HuggingFace 缓存仓库目录（其下 `blobs/` 存放实际内容）。
    static let huggingFaceRepoMarkers = ["/hub/models--", "/hub/datasets--"]
    /// 下载中文件的后缀（接在模型扩展名之后，如 `x.safetensors.partial`）。
    static let downloadInProgressExtensions: Set<String> = ["partial", "incomplete", "part"]
    /// Android 模拟器镜像：`system-images/` 之下或 `.avd/` 目录内的 `*.img`。
    static let emulatorImageExtension = "img"

    /// 返回受限标签；不属于四类时返回 nil。
    public static func restrictedKind(path: String, home: String) -> String? {
        let fileName = (path as NSString).lastPathComponent
        let ext = (fileName as NSString).pathExtension.lowercased()
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home

        if isVMDisk(path: path, fileName: fileName, ext: ext, home: base) { return vmDiskTag }
        if databaseExtensions.contains(ext) || isRegularFile(path + "-wal") { return databaseTag }
        if isModelWeights(path: path, fileName: fileName, ext: ext) { return modelWeightsTag }
        if isUnderTopLevelHiddenDirectory(path: path, home: base) { return toolStateTag }
        return nil
    }

    static func isVMDisk(path: String, fileName: String, ext: String, home: String) -> Bool {
        if vmRuntimeDirectories.contains(where: { path.hasPrefix("\(home)/\($0)/") }) { return true }
        if ext == emulatorImageExtension, isAndroidEmulatorLocation(path) { return true }
        return vmDiskExtensions.contains(ext) || vmDiskFileNames.contains(fileName)
    }

    static func isModelWeights(path: String, fileName: String, ext: String) -> Bool {
        if modelWeightExtensions.contains(ext) || path.contains(huggingFaceHubMarker) { return true }
        if isHuggingFaceBlob(path) { return true }
        // 下载中的模型：去掉下载中后缀后仍是模型扩展名
        guard downloadInProgressExtensions.contains(ext) else { return false }
        let innerExt = ((fileName as NSString).deletingPathExtension as NSString).pathExtension.lowercased()
        return modelWeightExtensions.contains(innerExt)
    }

    /// `.../hub/models--<org>--<name>/.../blobs/<hash>` 或 `datasets--` 同构路径。
    private static func isHuggingFaceBlob(_ path: String) -> Bool {
        huggingFaceRepoMarkers.contains { marker in
            guard let range = path.range(of: marker) else { return false }
            return path[range.upperBound...].contains("/blobs/")
        }
    }

    private static func isAndroidEmulatorLocation(_ path: String) -> Bool {
        if path.contains("/system-images/") { return true }
        let directories = path.split(separator: "/").dropLast()
        return directories.contains { $0.hasSuffix(".avd") }
    }

    /// 路径位于主目录第一层隐藏目录之下（`~/.x/...`），主目录第一层的隐藏文件本身不算。
    static func isUnderTopLevelHiddenDirectory(path: String, home: String) -> Bool {
        let prefix = home + "/"
        guard path.hasPrefix(prefix) else { return false }
        let components = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 2, let first = components.first else { return false }
        return first.hasPrefix(".") && first != "." && first != ".."
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }
}
