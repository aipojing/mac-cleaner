import Foundation

/// 定位容器运行时命令行工具的绝对路径。图形界面从 launchd 启动时 PATH 通常
/// 不含 Homebrew 目录，所以除 PATH 外还检查常见安装位置。
public protocol ContainerToolLocating: Sendable {
    var dockerExecutable: String? { get }
    var colimaExecutable: String? { get }
}

/// 固定结果的定位器：测试注入，或隔离运行时表示“工具不可用”。
public struct StaticContainerToolLocator: ContainerToolLocating {
    public let dockerExecutable: String?
    public let colimaExecutable: String?

    public init(docker: String?, colima: String?) {
        self.dockerExecutable = docker
        self.colimaExecutable = colima
    }
}

/// 生产定位器：按 PATH 与常见安装目录查找可执行文件。
public struct SystemContainerToolLocator: ContainerToolLocating {
    private let home: String
    private let searchPath: String

    public init(
        home: String = DiskScanner.homeDirectory,
        searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) {
        self.home = home
        self.searchPath = searchPath
    }

    public var dockerExecutable: String? {
        locate("docker", extraDirectories: [
            "\(home)/.orbstack/bin",
            "/Applications/Docker.app/Contents/Resources/bin",
            "/Applications/OrbStack.app/Contents/MacOS/xbin",
        ])
    }

    public var colimaExecutable: String? {
        locate("colima", extraDirectories: [])
    }

    private func locate(_ name: String, extraDirectories: [String]) -> String? {
        let pathDirectories = searchPath.split(separator: ":").map(String.init)
        let directories = pathDirectories + ["/opt/homebrew/bin", "/usr/local/bin"] + extraDirectories
        return directories
            .filter { $0.hasPrefix("/") }
            .map { ($0 as NSString).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
