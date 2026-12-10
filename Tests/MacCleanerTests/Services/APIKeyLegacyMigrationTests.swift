import Foundation
import Testing
@testable import MacCleanerCore

@Suite("API Key 从偏好迁移到钥匙串")
struct APIKeyLegacyMigrationTests {
    @Test("有旧 Key 时写入钥匙串并删除偏好中的值")
    func migratesLegacyKeyIntoKeychain() throws {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName(defaults)) }
        let legacy = UserDefaultsAPIKeyStore(defaults: defaults)
        try legacy.set("sk-legacy-secret")
        let store = KeychainAPIKeyStore(backend: InMemoryKeychainBackend())

        APIKeyLegacyMigration.migrate(from: defaults, into: store)

        #expect(try store.withAPIKey { $0 } == "sk-legacy-secret")
        #expect(defaults.object(forKey: UserDefaultsAPIKeyStore.storageKey) == nil)
    }

    @Test("钥匙串写入失败时保留偏好中的旧 Key")
    func keepsLegacyKeyWhenKeychainWriteFails() throws {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName(defaults)) }
        let legacy = UserDefaultsAPIKeyStore(defaults: defaults)
        try legacy.set("sk-keep-me")
        let backend = FailingWriteKeychainBackend()
        let store = KeychainAPIKeyStore(backend: backend)

        APIKeyLegacyMigration.migrate(from: defaults, into: store)

        #expect(defaults.string(forKey: UserDefaultsAPIKeyStore.storageKey) == "sk-keep-me")
        #expect(throws: APIKeyStoreError.notConfigured) {
            _ = try store.withAPIKey { $0 }
        }
        #expect(!String(describing: backend).contains("sk-keep-me"))
    }

    @Test("钥匙串已有 Key 时只删除偏好副本，不覆盖钥匙串")
    func doesNotOverwriteExistingKeychainValue() throws {
        let defaults = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName(defaults)) }
        try UserDefaultsAPIKeyStore(defaults: defaults).set("sk-old-plaintext")
        let store = KeychainAPIKeyStore(backend: InMemoryKeychainBackend())
        try store.set("sk-already-in-keychain")

        APIKeyLegacyMigration.migrate(from: defaults, into: store)

        #expect(try store.withAPIKey { $0 } == "sk-already-in-keychain")
        #expect(defaults.object(forKey: UserDefaultsAPIKeyStore.storageKey) == nil)
    }

    @Test("production() 不再构造 UserDefaultsAPIKeyStore")
    func productionDoesNotUseUserDefaultsStore() throws {
        let source = try String(contentsOf: appEnvironmentSourceURL(), encoding: .utf8)
        let body = try productionBody(in: source)
        #expect(!body.contains("UserDefaultsAPIKeyStore"))
    }

    private func makeDefaults() -> UserDefaults {
        let name = "APIKeyLegacyMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(name, forKey: "suiteName")
        return defaults
    }

    private func suiteName(_ defaults: UserDefaults) -> String {
        defaults.string(forKey: "suiteName") ?? ""
    }
}

private struct FailingWriteKeychainBackend: KeychainBackend {
    func read(service: String, account: String) throws -> Data? { nil }

    func write(_ data: Data, service: String, account: String) throws {
        throw APIKeyStoreError.keychainFailure
    }

    func delete(service: String, account: String) throws {}
}

private func appEnvironmentSourceURL() throws -> URL {
    var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let fileManager = FileManager.default
    while directory.path != "/" {
        let candidate = directory.appendingPathComponent("Sources/MacCleanerApp/App/AppEnvironment.swift")
        if fileManager.fileExists(atPath: candidate.path) {
            return candidate
        }
        directory.deleteLastPathComponent()
    }
    throw MigrationSourceError.missingProduction
}

private func productionBody(in source: String) throws -> String {
    guard let start = source.range(of: "static func production()") else {
        throw MigrationSourceError.missingProduction
    }
    let tail = source[start.lowerBound...]
    guard let open = tail.firstIndex(of: "{") else {
        throw MigrationSourceError.missingProduction
    }
    var depth = 0
    var index = open
    while index < tail.endIndex {
        let character = tail[index]
        if character == "{" { depth += 1 }
        if character == "}" {
            depth -= 1
            if depth == 0 {
                return String(tail[open...index])
            }
        }
        index = tail.index(after: index)
    }
    throw MigrationSourceError.missingProduction
}

private enum MigrationSourceError: Error {
    case missingProduction
}
