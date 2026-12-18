import Foundation

/// Where search terms match in a row's text: every word starting with a term, as Mail marks them.
public enum SearchHighlight {
    public static func ranges(of terms: [String], in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for term in terms where !term.isEmpty {
            var searchRange = text.startIndex ..< text.endIndex
            while let found = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
                if found.lowerBound == text.startIndex || !isWordCharacter(text[text.index(before: found.lowerBound)]) {
                    ranges.append(found)
                }
                searchRange = found.upperBound ..< text.endIndex
            }
        }
        return ranges
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}
