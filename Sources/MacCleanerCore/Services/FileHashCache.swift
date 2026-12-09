import Foundation

/// 持久化 full hash 缓存：同一物理对象（device + inode）在 size、mtime
/// 都不变时不重复计算 SHA-256。
///
/// 缓存键包含 schema version、device、inode、logical size 和 mtime 纳秒：
/// 任何一个变化都会得到不同的键，自然失效。符号链接、目录和无法获得
/// 稳定身份的对象不进入缓存（每次直接计算）。最多 50,000 条，LRU 淘汰；
/// 原子写入避免中途崩溃留下半个文件。
///
/// 落盘策略：不按条数写盘。调用方在扫描结束时 `flush()`，另外距上次
/// 落盘超过 10 秒且有未保存条目时再写一次。编码和写盘在 actor 外执行，
/// 进行中的写入不挡住其他哈希查询。LRU 用双向链表维护，命中与淘汰是 O(1)。
protocol HashCacheStoring: Sendable {
    func load() -> Data?
    func write(_ data: Data) async
}

struct FileHashCacheFileStore: HashCacheStoring {
    let url: URL

    func load() -> Data? {
        try? Data(contentsOf: url)
    }

    func write(_ data: Data) async {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

public actor FileHashCache {
    public struct Entry: Codable, Sendable {
        public let sha256: String
        public let computedAt: Date

        public init(sha256: String, computedAt: Date) {
            self.sha256 = sha256
            self.computedAt = computedAt
        }
    }

    private struct Store: Codable, Sendable {
        var entries: [String: Entry]
        /// 访问顺序，最旧的在前面（LRU 淘汰从头删除）。
        var accessOrder: [String]
    }

    public static let schemaVersion = 1
    public static let defaultCapacity = 50_000
    /// 有未保存条目时，距上次落盘超过这个间隔就再写一次。
    public static let persistIdleInterval: TimeInterval = 10

    private let storage: any HashCacheStoring
    private let hasher: any FileHashComputing
    private let capacity: Int
    private var entries: [String: Entry]
    /// 自上次成功取出快照以来的新条目数。
    private var unsavedInserts = 0
    private var lastPersist = Date()
    private var writeChain: Task<Void, Never>?

    // LRU 双向链表：head 最旧、tail 最新；nodes 提供 O(1) 定位。
    private final class Node {
        let key: String
        var prev: Node?
        var next: Node?
        init(key: String) { self.key = key }
    }
    private var nodes: [String: Node] = [:]
    private var head: Node?
    private var tail: Node?

    public convenience init(
        fileURL: URL = FileHashCache.defaultFileURL(),
        hasher: any FileHashComputing = FileHasher(),
        capacity: Int = FileHashCache.defaultCapacity
    ) {
        self.init(
            hasher: hasher,
            capacity: capacity,
            storage: FileHashCacheFileStore(url: fileURL)
        )
    }

    /// 测试注入存储。公开签名不暴露内部存储类型。
    init(
        hasher: any FileHashComputing = FileHasher(),
        capacity: Int = FileHashCache.defaultCapacity,
        storage: any HashCacheStoring
    ) {
        self.storage = storage
        self.hasher = hasher
        self.capacity = max(1, capacity)
        let store = Self.load(self.storage.load())
        self.entries = store.entries
        // init 是非隔离上下文，不能直接调用隔离的 appendToTail，内联建链
        for key in store.accessOrder {
            let node = Node(key: key)
            node.prev = tail
            tail?.next = node
            tail = node
            if head == nil { head = node }
            nodes[key] = node
        }
    }

    public static func defaultFileURL() -> URL {
        let home = DiskScanner.homeDirectory
        return URL(fileURLWithPath:
            "\(home)/Library/Application Support/DevClean/Scan/file-hashes-v1.json")
    }

    /// 缓存键：schema version + device + inode + logical size + mtime ns。
    static func key(for metadata: FileMetadata) -> String {
        "v\(schemaVersion):\(metadata.identity.device):\(metadata.identity.inode)"
            + ":\(metadata.logicalSize):\(metadata.modificationTimeNanoseconds)"
    }

    /// 返回 metadata 对应物理对象的 full SHA-256。缓存命中不触发任何 IO。
    /// 只有常规文件进入缓存；其他类型每次直接计算。
    public func fullHash(for metadata: FileMetadata) async throws -> String {
        guard metadata.kind == .regularFile else {
            return try await hasher.computeFullHash(at: metadata.path)
        }

        let key = Self.key(for: metadata)
        if let entry = entries[key] {
            touch(key)
            return entry.sha256
        }

        let hash = try await hasher.computeFullHash(at: metadata.path)
        entries[key] = Entry(sha256: hash, computedAt: Date())
        touch(key)
        evictIfNeeded()
        unsavedInserts += 1
        if Date().timeIntervalSince(lastPersist) >= Self.persistIdleInterval {
            enqueuePersist()
        }
        return hash
    }

    /// 显式落盘点：扫描阶段结束等时机调用，把累计的新条目写盘。
    public func flush() async {
        enqueuePersist()
        await writeChain?.value
    }

    /// 当前缓存条数（测试与诊断用）。
    public var count: Int { entries.count }

    // MARK: - LRU（O(1) touch / evict）

    private func touch(_ key: String) {
        if let node = nodes[key] {
            detach(node)
            appendToTail(node)
        } else {
            appendToTail(Node(key: key))
        }
    }

    private func detach(_ node: Node) {
        node.prev?.next = node.next
        node.next?.prev = node.prev
        if head === node { head = node.next }
        if tail === node { tail = node.prev }
        node.prev = nil
        node.next = nil
    }

    private func appendToTail(_ node: Node) {
        node.prev = tail
        node.next = nil
        tail?.next = node
        tail = node
        if head == nil { head = node }
        nodes[node.key] = node
    }

    private func evictIfNeeded() {
        while entries.count > capacity, let oldest = head {
            detach(oldest)
            nodes[oldest.key] = nil
            entries[oldest.key] = nil
        }
    }

    // MARK: - 持久化

    private func accessOrder() -> [String] {
        var order: [String] = []
        order.reserveCapacity(entries.count)
        var node = head
        while let current = node {
            order.append(current.key)
            node = current.next
        }
        return order
    }

    /// 取出当前快照并交给 actor 外的任务编码、写盘。写入串行，避免旧快照覆盖新快照。
    private func enqueuePersist() {
        guard unsavedInserts > 0 else { return }
        let snapshot = Store(entries: entries, accessOrder: accessOrder())
        unsavedInserts = 0
        lastPersist = Date()
        let previous = writeChain
        let storage = self.storage
        writeChain = Task.detached {
            await previous?.value
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            await storage.write(data)
        }
    }

    private static func load(_ data: Data?) -> Store {
        guard let data,
              let store = try? JSONDecoder().decode(Store.self, from: data)
        else {
            return Store(entries: [:], accessOrder: [])
        }
        // 清理 accessOrder 中已不存在于 entries 的残留键
        let cleanedOrder = store.accessOrder.filter { store.entries[$0] != nil }
        return Store(entries: store.entries, accessOrder: cleanedOrder)
    }
}
