import Foundation

/// Historique des dernières dictées, en mémoire uniquement (jamais sur disque).
public struct DictationHistory: Sendable {
    public struct Entry: Sendable, Equatable {
        public let date: Date
        public let text: String
        public let appName: String?
        public let inserted: Bool
        public init(date: Date = Date(), text: String, appName: String?, inserted: Bool) {
            self.date = date
            self.text = text
            self.appName = appName
            self.inserted = inserted
        }
    }

    public private(set) var entries: [Entry] = []
    public var capacity: Int

    public init(capacity: Int = 10) {
        self.capacity = max(1, capacity)
    }

    public mutating func add(_ e: Entry) {
        entries.insert(e, at: 0)
        if entries.count > capacity { entries.removeLast(entries.count - capacity) }
    }

    public var last: Entry? { entries.first }

    public mutating func clear() { entries.removeAll() }
}
