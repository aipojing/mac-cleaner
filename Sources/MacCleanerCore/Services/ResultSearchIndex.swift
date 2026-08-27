/// Session-only search index. Documents are normalized before entering the actor;
/// queries only read the current immutable engine snapshot.
public actor ResultSearchIndex {
    public struct Metrics: Sendable, Equatable {
        public let fullBuildCount: Int
        public let batchUpsertCount: Int
        public let documentNormalizationCount: Int
        public let queryCount: Int
    }

    private var orderedIDs: [String] = []
    private var documentsByID: [String: SearchDocument] = [:]
    private var engine = ResultSearchEngine(documents: [])

    private var fullBuildCount = 0
    private var batchUpsertCount = 0
    private var documentNormalizationCount = 0
    private var queryCount = 0
    private var latestFullBuildGeneration: UInt64?

    public init() {}

    /// Replaces the complete snapshot. The first occurrence owns the stable
    /// position while the last occurrence supplies the document content.
    public func replaceAll(_ documents: [SearchDocument]) {
        replaceContents(with: documents)
    }

    /// Invalidates every older versioned full build, including when this build
    /// later fails before it has documents to publish.
    public func beginFullBuild(generation: UInt64) {
        guard latestFullBuildGeneration.map({ generation > $0 }) ?? true else { return }
        latestFullBuildGeneration = generation
    }

    /// Atomically accepts and replaces only the snapshot belonging to the
    /// latest generation registered in this actor isolation domain.
    @discardableResult
    public func replaceAll(_ documents: [SearchDocument], generation: UInt64) -> Bool {
        guard !Task.isCancelled,
              generation == latestFullBuildGeneration
        else { return false }
        replaceContents(with: documents)
        return true
    }

    private func replaceContents(with documents: [SearchDocument]) {
        var newOrderedIDs: [String] = []
        newOrderedIDs.reserveCapacity(documents.count)
        var newDocumentsByID: [String: SearchDocument] = [:]
        newDocumentsByID.reserveCapacity(documents.count)

        for document in documents {
            if newDocumentsByID[document.id] == nil {
                newOrderedIDs.append(document.id)
            }
            newDocumentsByID[document.id] = document
        }

        orderedIDs = newOrderedIDs
        documentsByID = newDocumentsByID
        fullBuildCount += 1
        documentNormalizationCount += documents.count
        rebuildEngine()
    }

    /// Updates existing IDs in place and appends new IDs in first-seen order.
    /// An empty batch is a strict no-op and does not change metrics.
    public func upsert(_ documents: [SearchDocument]) {
        guard !documents.isEmpty else { return }

        for document in documents {
            if documentsByID[document.id] == nil {
                orderedIDs.append(document.id)
            }
            documentsByID[document.id] = document
        }

        batchUpsertCount += 1
        documentNormalizationCount += documents.count
        rebuildEngine()
    }

    /// Removes matching IDs without changing the relative order of survivors.
    /// Empty or wholly unknown sets are strict no-ops.
    public func remove(ids: Set<String>) {
        guard !ids.isEmpty,
              ids.contains(where: { documentsByID[$0] != nil })
        else { return }

        for id in ids {
            documentsByID.removeValue(forKey: id)
        }
        orderedIDs.removeAll(where: ids.contains)
        rebuildEngine()
    }

    public func searchIDs(_ query: ResultSearchQuery) -> [String] {
        queryCount += 1
        return engine.search(query).map(\.id)
    }

    public var allIDs: [String] {
        orderedIDs
    }

    public var metrics: Metrics {
        Metrics(
            fullBuildCount: fullBuildCount,
            batchUpsertCount: batchUpsertCount,
            documentNormalizationCount: documentNormalizationCount,
            queryCount: queryCount
        )
    }

    private func rebuildEngine() {
        engine = ResultSearchEngine(documents: orderedIDs.compactMap { documentsByID[$0] })
    }
}
