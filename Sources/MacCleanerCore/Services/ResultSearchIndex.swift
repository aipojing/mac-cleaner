/// Session-only search index. Documents are normalized before entering the actor;
/// queries only read the current immutable engine snapshot.
public actor ResultSearchIndex {
    public struct Metrics: Sendable, Equatable {
        public let fullBuildCount: Int
        public let batchUpsertCount: Int
        public let documentNormalizationCount: Int
        public let queryCount: Int
    }

    /// Actor-issued capability for one document ID in the current full-build
    /// epoch. Callers cannot manufacture or advance revisions themselves.
    public struct IncrementalToken: Sendable, Equatable {
        public let id: String
        fileprivate let fullBuildEpoch: UInt64
        fileprivate let revision: UInt64
    }

    public struct IncrementalUpdate: Sendable {
        public let document: SearchDocument
        public let token: IncrementalToken

        public init(document: SearchDocument, token: IncrementalToken) {
            self.document = document
            self.token = token
        }
    }

    public struct IncrementalUpsertResult: Sendable, Equatable {
        public let acceptedIDs: Set<String>
        public let acceptedDocumentCount: Int

        fileprivate init(acceptedIDs: Set<String>, acceptedDocumentCount: Int) {
            self.acceptedIDs = acceptedIDs
            self.acceptedDocumentCount = acceptedDocumentCount
        }
    }

    private var orderedIDs: [String] = []
    private var documentsByID: [String: SearchDocument] = [:]
    private var engine = ResultSearchEngine(documents: [])

    private var fullBuildCount = 0
    private var batchUpsertCount = 0
    private var documentNormalizationCount = 0
    private var queryCount = 0
    private var latestFullBuildGeneration: UInt64?
    private var fullBuildEpoch: UInt64 = 0
    private var incrementalRevisionByID: [String: UInt64] = [:]

    public init() {}

    /// Replaces the complete snapshot. The first occurrence owns the stable
    /// position while the last occurrence supplies the document content.
    public func replaceAll(_ documents: [SearchDocument]) {
        invalidateAllIncrementalUpdates()
        replaceContents(with: documents)
    }

    /// Invalidates every older versioned full build, including when this build
    /// later fails before it has documents to publish.
    public func beginFullBuild(generation: UInt64) {
        guard latestFullBuildGeneration.map({ generation > $0 }) ?? true else { return }
        latestFullBuildGeneration = generation
        invalidateAllIncrementalUpdates()
    }

    /// Atomically accepts and replaces only the snapshot belonging to the
    /// latest generation registered in this actor isolation domain.
    @discardableResult
    public func replaceAll(_ documents: [SearchDocument], generation: UInt64) -> Bool {
        guard !Task.isCancelled,
              generation == latestFullBuildGeneration
        else { return false }
        invalidateAllIncrementalUpdates()
        replaceContents(with: documents)
        return true
    }

    /// Registers a new revision independently for every unique target ID.
    /// Registration happens before callers build documents, so a later
    /// registration for the same ID can make that work stale while unrelated
    /// IDs remain valid.
    public func beginIncrementalUpdate(ids: [String]) -> [String: IncrementalToken] {
        guard !ids.isEmpty else { return [:] }
        var tokens: [String: IncrementalToken] = [:]
        tokens.reserveCapacity(ids.count)
        for id in ids where tokens[id] == nil {
            let revision = incrementalRevisionByID[id, default: 0] &+ 1
            incrementalRevisionByID[id] = revision
            tokens[id] = IncrementalToken(
                id: id,
                fullBuildEpoch: fullBuildEpoch,
                revision: revision
            )
        }
        return tokens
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

        invalidateIncrementalUpdates(ids: Set(documents.map(\.id)))

        applyUpsert(documents)
    }

    /// Atomically applies only documents whose per-ID revision and full-build
    /// epoch are still current. An empty or wholly rejected batch is a strict
    /// no-op: it neither rebuilds the engine nor changes metrics.
    @discardableResult
    public func upsertIfCurrent(_ updates: [IncrementalUpdate]) -> IncrementalUpsertResult {
        guard !updates.isEmpty else {
            return IncrementalUpsertResult(acceptedIDs: [], acceptedDocumentCount: 0)
        }

        let accepted = updates.filter { update in
            update.document.id == update.token.id
                && update.token.fullBuildEpoch == fullBuildEpoch
                && incrementalRevisionByID[update.token.id] == update.token.revision
        }
        guard !accepted.isEmpty else {
            return IncrementalUpsertResult(acceptedIDs: [], acceptedDocumentCount: 0)
        }

        let acceptedIDs = Set(accepted.map(\.document.id))
        invalidateIncrementalUpdates(ids: acceptedIDs)
        applyUpsert(accepted.map(\.document))
        return IncrementalUpsertResult(
            acceptedIDs: acceptedIDs,
            acceptedDocumentCount: accepted.count
        )
    }

    private func applyUpsert(_ documents: [SearchDocument]) {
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

        let removedIDs = ids.filter { documentsByID[$0] != nil }
        invalidateIncrementalUpdates(ids: Set(removedIDs))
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

    private func invalidateAllIncrementalUpdates() {
        fullBuildEpoch &+= 1
        incrementalRevisionByID.removeAll(keepingCapacity: true)
    }

    private func invalidateIncrementalUpdates(ids: Set<String>) {
        for id in ids {
            incrementalRevisionByID[id, default: 0] &+= 1
        }
    }
}
