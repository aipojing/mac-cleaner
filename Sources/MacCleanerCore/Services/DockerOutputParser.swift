import Foundation

/// 解析 docker 命令输出。docker 的 `--format json` 在不同版本里可能是
/// 逐行 JSON 对象，也可能是一个 JSON 数组，两种都接受。
public enum DockerOutputParser {
    public enum ParseError: Error, Equatable, Sendable {
        case malformedJSON
        case missingCategory(String)
    }

    /// docker 上下文名称规则（`^[a-zA-Z0-9][a-zA-Z0-9_.+-]*$`）。以 `-` 开头
    /// 或含 `/` 的名称会被当成参数或路径，一律拒绝。
    public static func isValidContextName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first), first.isASCII
        else { return false }
        let allowed = CharacterSet(charactersIn: "_.+-")
        return name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || allowed.contains(scalar))
        }
    }

    public static func contexts(from output: String) throws -> [DockerContextInfo] {
        try jsonObjects(from: output).compactMap { object in
            guard let name = object["Name"] as? String, isValidContextName(name) else { return nil }
            let endpoint = object["DockerEndpoint"] as? String ?? ""
            return DockerContextInfo(name: name, endpoint: endpoint)
        }
    }

    public static func diskUsage(from output: String) throws -> DockerDiskUsage {
        var rows: [String: [String: Any]] = [:]
        for object in try jsonObjects(from: output) {
            if let type = object["Type"] as? String { rows[type] = object }
        }
        func value(_ type: String, _ field: String) throws -> (bytes: Int64, text: String) {
            guard let text = rows[type]?[field] as? String, let bytes = bytes(from: text) else {
                throw ParseError.missingCategory(type)
            }
            return (bytes, text)
        }
        let volumes = try value("Local Volumes", "Size")
        return DockerDiskUsage(
            imagesReclaimable: try value("Images", "Reclaimable").bytes,
            containersReclaimable: try value("Containers", "Reclaimable").bytes,
            buildCacheReclaimable: try value("Build Cache", "Reclaimable").bytes,
            volumesSize: volumes.bytes,
            volumesSizeText: volumes.text
        )
    }

    /// `system df -v` 中悬空镜像（无仓库名与标签、未被任何容器使用）的独占大小之和，
    /// 即 `docker image prune -f` 能回收的量。`UniqueSize` 异常（负数或无法解析）时
    /// 退回 `Size - SharedSize`。
    public static func danglingImageBytes(from output: String) throws -> Int64 {
        guard let data = output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let images = root["Images"] as? [[String: Any]]
        else { throw ParseError.malformedJSON }
        return images.reduce(Int64(0)) { total, image in
            guard image["Repository"] as? String == "<none>",
                  image["Tag"] as? String == "<none>",
                  image["Containers"] as? String == "0"
            else { return total }
            return total + uniqueBytes(of: image)
        }
    }

    /// prune 命令输出末尾的 `Total reclaimed space: 96.25MB`。
    public static func reclaimedBytes(from output: String) -> Int64? {
        let marker = "Total reclaimed space:"
        guard let line = output.split(separator: "\n").last(where: { $0.contains(marker) }),
              let range = line.range(of: marker)
        else { return nil }
        return bytes(from: String(line[range.upperBound...]))
    }

    /// docker 的大小文字（十进制单位，可带 `(64%)` 后缀）转换为字节；负数或无法解析返回 nil。
    public static func bytes(from text: String) -> Int64? {
        let token = text.trimmingCharacters(in: .whitespaces)
            .split(separator: " ").first.map(String.init) ?? ""
        let units: [(suffix: String, multiplier: Double)] = [
            ("kB", 1e3), ("KB", 1e3), ("MB", 1e6), ("GB", 1e9), ("TB", 1e12), ("PB", 1e15), ("B", 1),
        ]
        guard let unit = units.first(where: { token.hasSuffix($0.suffix) }),
              let number = Double(token.dropLast(unit.suffix.count)),
              number >= 0, number.isFinite
        else { return nil }
        return Int64((number * unit.multiplier).rounded())
    }

    // MARK: - 内部

    private static func uniqueBytes(of image: [String: Any]) -> Int64 {
        if let text = image["UniqueSize"] as? String, let unique = bytes(from: text) {
            return unique
        }
        let size = (image["Size"] as? String).flatMap(bytes(from:)) ?? 0
        let shared = (image["SharedSize"] as? String).flatMap(bytes(from:)) ?? 0
        return max(0, size - shared)
    }

    private static func jsonObjects(from output: String) throws -> [[String: Any]] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        if trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { throw ParseError.malformedJSON }
            return array
        }
        return try trimmed.split(separator: "\n").map { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw ParseError.malformedJSON }
            return object
        }
    }
}
