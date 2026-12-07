import Testing
@testable import MacCleanerCore

@Suite("Residual candidate ancestors")
struct ResidualCandidateAncestorsTests {
    private let root = "/Users/u/Library"

    @Test func collectsCandidateAncestorsUpToRoot() {
        let candidates: Set<String> = [
            "/Users/u/Library",
            "/Users/u/Library/Caches/com.a",
            "/Users/u/Library/Caches/com.b",
            "/Users/u",
        ]
        let matches = SharedResidualPathMeasurementProvider.candidateAncestors(
            of: "/Users/u/Library/Caches/com.a/x/y.bin",
            root: root,
            candidatePaths: candidates
        )
        #expect(matches == ["/Users/u/Library/Caches/com.a", "/Users/u/Library"])
    }

    @Test func includesThePathItselfAndIgnoresSiblingPrefixes() {
        let candidates: Set<String> = ["/Users/u/Library/Caches/com.a", "/Users/u/Library/Caches/com"]
        let matches = SharedResidualPathMeasurementProvider.candidateAncestors(
            of: "/Users/u/Library/Caches/com.a",
            root: root,
            candidatePaths: candidates
        )
        #expect(matches == ["/Users/u/Library/Caches/com.a"])
    }

    @Test func pathsOutsideRootYieldNothing() {
        let matches = SharedResidualPathMeasurementProvider.candidateAncestors(
            of: "/Users/u/LibraryOther/file",
            root: root,
            candidatePaths: ["/Users/u/LibraryOther", "/Users/u/Library"]
        )
        #expect(matches.isEmpty)
    }

    @Test func differentlySpelledPathsStillMatchCandidatesByExactSpelling() {
        let matches = SharedResidualPathMeasurementProvider.candidateAncestors(
            of: "/Users/u/./Library/Caches/com.a/f",
            root: root,
            candidatePaths: ["/Users/u/Library", "/Users/u/./Library/Caches/com.a"]
        )
        #expect(matches == ["/Users/u/./Library/Caches/com.a"])
    }

    @Test func filesystemRootKeepsItsOwnCandidate() {
        let matches = SharedResidualPathMeasurementProvider.candidateAncestors(
            of: "/opt/tool/bin",
            root: "/",
            candidatePaths: ["/", "/opt/tool"]
        )
        #expect(matches == ["/opt/tool", "/"])
    }
}
