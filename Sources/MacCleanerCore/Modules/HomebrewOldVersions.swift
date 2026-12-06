import Foundation

/// Homebrew Cellar 中可清理的旧版本目录。纯文件系统判断，不调用 `brew`。
///
/// 在用版本 = `<prefix>/opt/<formula>` 符号链接解析出的版本目录（`<prefix>` 是
/// Cellar 的父目录）；同一公式下其余版本为候选。`opt` 链接不存在、无法解析，
/// 或解析结果不是该公式的某个版本目录时，该公式不产出任何候选。
enum HomebrewOldVersions {
    static func candidates(cellarPaths: [String], scanner: DiskScanner) -> [String] {
        cellarPaths.flatMap { cellarPath in
            let prefix = (cellarPath as NSString).deletingLastPathComponent
            return scanner.subdirectories(at: cellarPath).flatMap { formulaDir in
                candidates(formulaDir: formulaDir, prefix: prefix, scanner: scanner)
            }
        }
    }

    private static func candidates(formulaDir: String, prefix: String, scanner: DiskScanner) -> [String] {
        let formula = (formulaDir as NSString).lastPathComponent
        guard let inUse = realPath("\(prefix)/opt/\(formula)") else { return [] }
        let versions = scanner.subdirectories(at: formulaDir)
        let resolved = versions.map { (path: $0, real: realPath($0)) }
        guard resolved.contains(where: { $0.real == inUse }) else { return [] }
        return resolved.filter { $0.real != inUse }.map(\.path)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
