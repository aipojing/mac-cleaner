import AppKit
import MacCleanerCore

struct LoadedApplicationIcon: @unchecked Sendable {
    let image: NSImage
}

extension AppUninstallerViewModel {
    /// 图标会话：在途取图只能写回发起它的会话，会话结束后完成的结果被拒绝。
    func currentIconSessionID() -> UUID {
        if let iconSessionRequestID { return iconSessionRequestID }
        let id = UUID()
        iconSessionRequestID = id
        return id
    }

    func scheduleIconIfNeeded(for app: InstalledApp) {
        let key = app.catalogKey
        guard iconsByCatalogKey[key] == nil,
              iconLoadTasks[key] == nil
        else { return }
        let generation = sessionGeneration
        let requestID = currentIconSessionID()

        let iconProvider = iconProvider
        let iconLoadLimiter = iconLoadLimiter
        iconLoadTasks[key] = Task { [weak self] in
            do {
                let loaded = try await iconLoadLimiter.withPermit {
                    LoadedApplicationIcon(image: await iconProvider.icon(for: app))
                }
                guard let self else { return }
                await self.finishIconLoad(
                    loaded.image,
                    for: key,
                    generation: generation,
                    requestID: requestID
                )
            } catch is CancellationError {
                // 会话失效负责清理；取消排队中的工作不再读图标。
            } catch {
                // 图标加载失败时界面继续使用占位图标。
            }
        }
    }

    func finishIconLoad(
        _ image: NSImage,
        for key: ApplicationCatalogKey,
        generation: UUID,
        requestID: UUID
    ) async {
        guard generation == sessionGeneration,
              requestID == iconSessionRequestID
        else {
            await scanStateObserver?(.staleIconCompletionRejected(key))
            return
        }
        iconLoadTasks[key] = nil
        iconsByCatalogKey[key] = image
        await scanStateObserver?(.iconLoaded(key))
    }
}
