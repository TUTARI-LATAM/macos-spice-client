import Foundation

struct ClientHelpTopic: Identifiable, Sendable {
    let id: String
    let title: String
    let symbol: String
    let summary: String
    let sections: [Section]
    /// Hidden with `AppFeatureFlags.ravadaUI`; the content stays for when the UI returns.
    var requiresRavadaUI = false
    var links: [Reference] = []

    struct Section: Identifiable, Sendable {
        var id: String { title }
        let title: String
        let text: String
        /// Hidden with `AppFeatureFlags.ravadaUI`; the content stays for later.
        var requiresRavadaUI = false
    }
    struct Reference: Identifiable, Sendable {
        var id: String { address }
        let title: String
        let address: String
    }

    var isVisible: Bool { AppFeatureFlags.ravadaUI || !requiresRavadaUI }
    var visibleSections: [Section] { sections.filter(\.isVisible) }

    func matches(_ query: String) -> Bool {
        query.isEmpty || ([title, summary] + visibleSections.flatMap { [$0.title, $0.text] })
            .contains { $0.localizedStandardContains(query) }
    }
}

extension ClientHelpTopic.Section {
    var isVisible: Bool { AppFeatureFlags.ravadaUI || !requiresRavadaUI }
}
