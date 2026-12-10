import Foundation
import Testing
@testable import MacCleanerCore

extension ProcessIdentity {
    static func fixture(
        pid: Int32 = 42,
        executablePath: String = "/Applications/A.app/Contents/MacOS/A",
        startTimeTicks: UInt64 = 100,
        bundleID: String? = nil
    ) -> ProcessIdentity {
        ProcessIdentity(
            pid: pid,
            executablePath: executablePath,
            startTimeTicks: startTimeTicks,
            bundleIdentifier: bundleID
        )
    }
}

@Suite("Process termination guard")
struct ProcessTerminationGuardTests {
    @Test("拒绝 PID 1、自身和 helper")
    func rejectsProtectedProcesses() async {
        let guardrail = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: ["com.maccleaner.helper"],
            resolver: StubProcessResolver()
        )

        #expect(await guardrail.validate(.fixture(pid: 1)) == .protectedProcess)
        #expect(await guardrail.validate(.fixture(pid: 300)) == .protectedProcess)
        #expect(await guardrail.validate(.fixture(bundleID: "com.maccleaner.helper")) == .protectedProcess)
    }

    @Test("拒绝 PID 相同但可执行路径或启动时间变化")
    func rejectsReusedPID() async {
        let scanned = ProcessIdentity(pid: 99, executablePath: "/Applications/A.app/A", startTimeTicks: 10)
        let resolver = StubProcessResolver(
            identity: ProcessIdentity(pid: 99, executablePath: "/Applications/B.app/B", startTimeTicks: 11)
        )
        let guardrail = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: [],
            resolver: resolver
        )

        #expect(await guardrail.validate(scanned) == .identityChanged)
    }

    @Test("身份无法解析时拒绝终止")
    func rejectsUnavailableIdentity() async {
        let guardrail = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: [],
            resolver: StubProcessResolver()
        )

        #expect(await guardrail.validate(.fixture(pid: 99)) == .identityUnavailable)
    }

    @Test("身份一致时放行并按请求发送信号")
    func allowsMatchingIdentity() async {
        let scanned = ProcessIdentity.fixture(pid: 99, startTimeTicks: 555)
        let sender = StubProcessSignalSender()
        let guardrail = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: [],
            resolver: StubProcessResolver(identity: scanned),
            sender: sender
        )

        #expect(await guardrail.validate(scanned) == .allowed)
        #expect(await guardrail.terminate(scanned) == true)
        #expect(sender.sent.count == 1)
        #expect(sender.sent.first?.signal == SIGTERM)
        #expect(sender.sent.first?.pid == 99)

        #expect(await guardrail.terminate(scanned, force: true) == true)
        #expect(sender.sent.last?.signal == SIGKILL)
    }

    @Test("验证失败时不得发送任何信号")
    func failedValidationSendsNoSignal() async {
        let scanned = ProcessIdentity.fixture(pid: 99)
        let changed = ProcessIdentity.fixture(pid: 99, startTimeTicks: 999)
        let sender = StubProcessSignalSender()
        let guardrail = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: [],
            resolver: StubProcessResolver(identity: changed),
            sender: sender
        )

        #expect(await guardrail.terminate(scanned) == false)
        #expect(await guardrail.terminate(scanned, force: true) == false)
        #expect(sender.sent.isEmpty, "guard 失败时不得发送 SIGTERM 或 SIGKILL")
    }

    @Test("无权限、进程已退出和受保护进程是不同结果，拒绝时不发信号")
    func distinguishesSignalFailuresFromProtectedProcesses() async {
        let scanned = ProcessIdentity.fixture(pid: 99)
        let denied = ScriptedProcessSignalSender(result: .permissionDenied)
        let deniedGuard = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: [],
            resolver: StubProcessResolver(identity: scanned),
            sender: denied
        )
        #expect(await deniedGuard.attempt(scanned) == .permissionDenied)
        #expect(denied.sent.count == 1)
        #expect(denied.sent.first?.signal == SIGTERM)

        let gone = ScriptedProcessSignalSender(result: .noSuchProcess)
        let goneGuard = ProcessTerminationGuard(
            currentPID: 300,
            helperBundleIdentifiers: [],
            resolver: StubProcessResolver(identity: scanned),
            sender: gone
        )
        #expect(await goneGuard.attempt(scanned, force: true) == .noSuchProcess)
        #expect(gone.sent.first?.signal == SIGKILL)

        let protected = ScriptedProcessSignalSender(result: .sent)
        let protectedGuard = ProcessTerminationGuard(
            currentPID: 99,
            helperBundleIdentifiers: [],
            resolver: StubProcessResolver(identity: scanned),
            sender: protected
        )
        #expect(await protectedGuard.attempt(scanned) == .protectedProcess)
        #expect(protected.sent.isEmpty)
    }
}

private final class ScriptedProcessSignalSender: ProcessSignalSending, @unchecked Sendable {
    let result: ProcessSignalResult
    private(set) var sent: [(signal: Int32, pid: Int32)] = []

    init(result: ProcessSignalResult) {
        self.result = result
    }

    func send(_ signal: Int32, to pid: Int32) -> Bool {
        sent.append((signal, pid))
        return result == .sent
    }

    func sendReporting(_ signal: Int32, to pid: Int32) -> ProcessSignalResult {
        sent.append((signal, pid))
        return result
    }
}
