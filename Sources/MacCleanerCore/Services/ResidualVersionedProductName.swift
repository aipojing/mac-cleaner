import Foundation

/// Compact spellings used to recognise per-version data directories that sit under a vendor
/// directory, such as `JetBrains/IntelliJIdea2026.1` for the app named "IntelliJ IDEA".
enum ResidualVersionedProductName {
    static let minimumLength = 3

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
        let stem = compact(String(String.UnicodeScalarView(scalars[...lastKept])))
        return stem.count >= minimumLength ? stem : nil
    }
}
