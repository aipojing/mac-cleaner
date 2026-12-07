import Testing
@testable import MacCleanerCore

@Suite("Residual ancestor lookup")
struct ResidualAncestorLookupTests {
    @Test func unionsValuesFromThePathAndEveryAncestor() {
        var lookup = ResidualAncestorLookup(valuesByPath: [
            "/": ["root"],
            "/a/b": ["b"],
            "/a/b/c.txt": ["file"],
            "/a/bb": ["sibling"],
        ])
        #expect(lookup.values(coveringObjectAt: "/a/b/c.txt") == ["root", "b", "file"])
        #expect(lookup.values(coveringObjectAt: "/a/b/d/e") == ["root", "b"])
        #expect(lookup.values(coveringObjectAt: "/a/b") == ["root", "b"])
        #expect(lookup.values(coveringObjectAt: "/a/bb/x") == ["root", "sibling"])
        #expect(lookup.values(coveringObjectAt: "/") == ["root"])
    }

    @Test func pathsWithoutCoveringCandidatesAreEmpty() {
        var lookup = ResidualAncestorLookup(valuesByPath: ["/a/b": ["b"]])
        #expect(lookup.values(coveringObjectAt: "/a/c/file").isEmpty)
        #expect(lookup.values(coveringObjectAt: "/a").isEmpty)
        #expect(lookup.values(coveringObjectAt: "relative").isEmpty)
    }

    @Test func nonCanonicalSpellingsAreNormalizedFirst() {
        var lookup = ResidualAncestorLookup(valuesByPath: ["/a/b": ["b"]])
        #expect(lookup.values(coveringObjectAt: "/a/./b/file") == ["b"])
        #expect(lookup.values(coveringObjectAt: "/a//b/file") == ["b"])
        #expect(lookup.values(coveringObjectAt: "/a/x/../b/file") == ["b"])
        #expect(lookup.values(coveringObjectAt: "/a/b/") == ["b"])
    }

    @Test func canonicalSpellingDetection() {
        typealias Lookup = ResidualAncestorLookup<String>
        #expect(Lookup.isCanonicalSpelling("/Users/u/Library/名称/file.txt"))
        #expect(Lookup.isCanonicalSpelling("/"))
        #expect(Lookup.isCanonicalSpelling("/a/.hidden/..rc/...x"))
        #expect(!Lookup.isCanonicalSpelling("/a/./b"))
        #expect(!Lookup.isCanonicalSpelling("/a/../b"))
        #expect(!Lookup.isCanonicalSpelling("/a/b/.."))
        #expect(!Lookup.isCanonicalSpelling("/a//b"))
        #expect(!Lookup.isCanonicalSpelling("/a/b/"))
        #expect(!Lookup.isCanonicalSpelling("/private/var/x"))
        #expect(!Lookup.isCanonicalSpelling("a/b"))
        #expect(Lookup.normalized("/a/.hidden") == "/a/.hidden")
    }
}
