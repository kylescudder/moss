import Foundation

/// Matches a trip's plans against the text typed into its search field.
///
/// Every word of the query must appear somewhere in the plan (title, places,
/// notes, kind or transport mode), ignoring case and accents, so "lisbon
/// dinner" finds a food plan titled "Dinner" at a Lisbon restaurant.
enum PlanSearch {
    static func terms(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func filter(_ items: [ItineraryItem], query: String) -> [ItineraryItem] {
        let terms = terms(in: query)
        guard !terms.isEmpty else { return items }
        return items.filter { $0.matches(searchTerms: terms) }
    }
}

extension ItineraryItem {
    func matches(searchTerms terms: [String]) -> Bool {
        let fields = searchableText
        return terms.allSatisfy { term in
            fields.contains { field in
                field.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    private var searchableText: [String] {
        [title, locationName, destinationName, notes, kind.label, transportMode?.label]
            .compactMap { $0?.nilIfBlank }
    }
}
