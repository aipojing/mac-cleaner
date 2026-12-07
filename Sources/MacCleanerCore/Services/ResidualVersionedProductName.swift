import Foundation

/// Compact spellings used to recognise per-version data directories that sit under a vendor
/// directory, such as `JetBrains/IntelliJIdea2026.1` for the app named "IntelliJ IDEA".
enum ResidualVersionedProductName {
    static let minimumLength = 3
    /// A bundle-identifier component must be this long to stand for an app name on its own.
    static let minimumComponentLength = 6

    /// Lowercased letters and digits only: "IntelliJ IDEA" -> "intellijidea".
    static func compact(_ value: String) -> String {
        let scalars = InstalledApplicationCatalog.normalizedToken(value).unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
        return String(String.UnicodeScalarView(scalars))
    }

    /// The compact spelling of a directory name with a trailing version removed:
    /// "IntelliJIdea2026.1" -> "intellijidea". `nil` when nothing was removed or too little is left.
    static func compactStemWithoutVersion(_ directoryName: String) -> String? {
        let versionCharacters = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: ".-_ "))
        let scalars = Array(directoryName.unicodeScalars)
        guard let lastKept = scalars.lastIndex(where: { !versionCharacters.contains($0) }) else {
            return nil
        }
        let suffix = scalars[(lastKept + 1)...]
        guard suffix.contains(where: CharacterSet.decimalDigits.contains) else { return nil }
        var kept = scalars[...lastKept]
        // "t3code-v2": a `v` marker counts as part of the version when a separator precedes it.
        let separators = CharacterSet(charactersIn: ".-_ ")
        if kept.count >= 2, kept.last == "v" || kept.last == "V",
           separators.contains(kept[kept.index(before: kept.endIndex - 1)]) {
            kept = kept.dropLast()
        }
        let stem = compact(String(String.UnicodeScalarView(kept)))
        return stem.count >= minimumLength ? stem : nil
    }
}
