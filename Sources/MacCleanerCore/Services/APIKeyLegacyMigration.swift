import Foundation

/// 把旧版偏好里的 API Key 迁入钥匙串。
///
/// 写入失败时保留偏好中的明文，下次启动再试。
/// 钥匙串里已经有 Key 时只删除明文副本，不覆盖钥匙串里的值。
public enum APIKeyLegacyMigration {
    /// 从 `UserDefaults.standard` 迁移。生产启动调用；失败不抛出。
    public static func migrate(into store: KeychainAPIKeyStore) {
        migrate(from: .standard, into: store)
    }

    static func migrate(from defaults: UserDefaults, into store: KeychainAPIKeyStore) {
        let legacy = UserDefaultsAPIKeyStore(defaults: defaults)
        guard (try? legacy.isConfigured()) == true else { return }
        guard let key = try? legacy.withAPIKey({ $0 }), !key.isEmpty else { return }

        if (try? store.isConfigured()) != true {
            do {
                try store.set(key)
            } catch {
                return
            }
        }
        try? legacy.delete()
    }
}
