import Testing
@testable import MacCleanerCore

@Suite("MockShellExecutor Tests")
struct MockShellExecutorTests {
    @Test("FIFO exhaustion and response resets are deterministic")
    func fifoAndResetContract() async throws {
        let mock = MockShellExecutor()
        let command = "tool action"
        mock.setResponses(for: command, [
            ShellOutput(stdout: "one", stderr: "", exitCode: 0),
            ShellOutput(stdout: "two", stderr: "", exitCode: 0),
        ])

        #expect(try await mock.run("tool", arguments: ["action"]).stdout == "one")
        #expect(try await mock.run("tool", arguments: ["action"]).stdout == "two")
        await #expect(throws: UnstubbedCommandError.self) {
            try await mock.run("tool", arguments: ["action"])
        }

        mock.setResponse(for: command, stdout: "steady")
        #expect(try await mock.run("tool", arguments: ["action"]).stdout == "steady")
        #expect(try await mock.run("tool", arguments: ["action"]).stdout == "steady")

        mock.setResponses(for: command, [
            ShellOutput(stdout: "queued", stderr: "", exitCode: 0),
        ])
        #expect(try await mock.run("tool", arguments: ["action"]).stdout == "queued")
        await #expect(throws: UnstubbedCommandError.self) {
            try await mock.run("tool", arguments: ["action"])
        }
        #expect(mock.unmatchedCommands.count == 2)
    }

    @Test("Concurrent calls record every command without races")
    func concurrentCommandRecording() async {
        let mock = MockShellExecutor()
        mock.setResponse(for: "tool action")
        let callCount = 1_000

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<callCount {
                group.addTask {
                    _ = try? await mock.run("tool", arguments: ["action"])
                }
            }
        }

        #expect(mock.executedCommands.count == callCount)
        #expect(mock.unmatchedCommands.isEmpty)
    }
}
