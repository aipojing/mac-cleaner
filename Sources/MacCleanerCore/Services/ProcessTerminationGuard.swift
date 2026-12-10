import Foundation

/// 进程终止验证结论
public enum ProcessTerminationVerdict: String, Sendable, Equatable {
    case allowed
    case protectedProcess
    case identityChanged
    case identityUnavailable
}

/// `kill` 的结果。拒绝与系统错误分开，避免把无权限或已退出当成受保护进程。
public enum ProcessSignalResult: String, Sendable, Equatable {
    case sent
    case permissionDenied
    case noSuchProcess
    case rejected
}

/// 一次终止尝试的结果。验证失败时不会发送信号。
public enum ProcessTerminationAttempt: String, Sendable, Equatable {
    case sent
    case protectedProcess
    case identityChanged
    case identityUnavailable
    case permissionDenied
    case noSuchProcess
    case failed
}

/// 进程信号发送协议：实际 kill 的唯一出口，测试可替换
public protocol ProcessSignalSending: Sendable {
    func send(_ signal: Int32, to pid: Int32) -> Bool
    func sendReporting(_ signal: Int32, to pid: Int32) -> ProcessSignalResult
}

extension ProcessSignalSending {
    public func sendReporting(_ signal: Int32, to pid: Int32) -> ProcessSignalResult {
        send(signal, to: pid) ? .sent : .rejected
    }
}

/// 基于 Darwin kill 的信号发送实现
public struct DarwinProcessSignalSender: ProcessSignalSending {
    public init() {}

    public func send(_ signal: Int32, to pid: Int32) -> Bool {
        sendReporting(signal, to: pid) == .sent
    }

    public func sendReporting(_ signal: Int32, to pid: Int32) -> ProcessSignalResult {
        guard pid > 1 else { return .rejected }
        if kill(pid, signal) == 0 { return .sent }
        switch errno {
        case EPERM: return .permissionDenied
        case ESRCH: return .noSuchProcess
        default: return .rejected
        }
    }
}

/// 进程终止守卫：发送信号前重新解析同一 PID，
/// 只在 pid、可执行路径、启动时间均一致且不属于受保护集合时放行。
public struct ProcessTerminationGuard: Sendable {
    private let currentPID: Int32
    private let helperBundleIdentifiers: Set<String>
    private let resolver: any ProcessExecutableResolving
    private let sender: any ProcessSignalSending

    public init(
        currentPID: Int32 = getpid(),
        helperBundleIdentifiers: [String] = ["com.maccleaner.helper", "com.maccleaner.app"],
        resolver: any ProcessExecutableResolving = ProcessExecutableResolver(),
        sender: any ProcessSignalSending = DarwinProcessSignalSender()
    ) {
        self.currentPID = currentPID
        self.helperBundleIdentifiers = Set(helperBundleIdentifiers)
        self.resolver = resolver
        self.sender = sender
    }

    /// 验证扫描时记录的进程身份此刻仍然有效
    public func validate(_ scanned: ProcessIdentity) async -> ProcessTerminationVerdict {
        // PID > 1：拒绝 kernel_task/launchd 及非法 PID；拒绝自身与 helper
        guard scanned.pid > 1, scanned.pid != currentPID else { return .protectedProcess }
        if let bundleID = scanned.bundleIdentifier, helperBundleIdentifiers.contains(bundleID) {
            return .protectedProcess
        }

        guard let current = try? await resolver.identity(for: scanned.pid) else {
            return .identityUnavailable
        }

        guard current.executablePath == scanned.executablePath,
              current.startTimeTicks == scanned.startTimeTicks else {
            return .identityChanged
        }

        if let bundleID = current.bundleIdentifier, helperBundleIdentifiers.contains(bundleID) {
            return .protectedProcess
        }

        return .allowed
    }

    /// 验证通过后发送信号；验证失败时不发送任何信号。
    public func attempt(_ scanned: ProcessIdentity, force: Bool = false) async -> ProcessTerminationAttempt {
        switch await validate(scanned) {
        case .allowed:
            break
        case .protectedProcess:
            return .protectedProcess
        case .identityChanged:
            return .identityChanged
        case .identityUnavailable:
            return .identityUnavailable
        }
        switch sender.sendReporting(force ? SIGKILL : SIGTERM, to: scanned.pid) {
        case .sent:
            return .sent
        case .permissionDenied:
            return .permissionDenied
        case .noSuchProcess:
            return .noSuchProcess
        case .rejected:
            return .failed
        }
    }

    /// 验证通过且信号已送出时为 true。验证失败时不发送任何信号。
    public func terminate(_ scanned: ProcessIdentity, force: Bool = false) async -> Bool {
        await attempt(scanned, force: force) == .sent
    }
}
