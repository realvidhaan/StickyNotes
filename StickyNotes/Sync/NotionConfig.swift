import Foundation

/// Where the Notion integration keeps its settings.
///
/// The secret lives in the keychain; everything else is a plain preference. Split that way
/// because only one of them is a credential — and because the ids and schema are things you
/// want to be able to read and fix by hand if setup ever goes sideways.
enum NotionConfig {
    private enum Key {
        static let databaseID = "notion.databaseID"
        static let dataSourceID = "notion.dataSourceID"
        static let schema = "notion.schema"
        static let enabled = "notion.enabled"
    }

    private static var defaults: UserDefaults { .standard }

    static var token: String? {
        get { KeychainStore.readToken() }
        set { KeychainStore.writeToken(newValue ?? "") }
    }

    static var databaseID: String? {
        get { defaults.string(forKey: Key.databaseID) }
        set { defaults.set(newValue, forKey: Key.databaseID) }
    }

    /// Pages are written to a data source, not to the database itself.
    static var dataSourceID: String? {
        get { defaults.string(forKey: Key.dataSourceID) }
        set { defaults.set(newValue, forKey: Key.dataSourceID) }
    }

    static var schema: NotionSchema? {
        get {
            guard let data = defaults.data(forKey: Key.schema) else { return nil }
            return try? JSONDecoder().decode(NotionSchema.self, from: data)
        }
        set {
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else {
                defaults.removeObject(forKey: Key.schema)
                return
            }
            defaults.set(data, forKey: Key.schema)
        }
    }

    /// Defaults to on, so finishing setup is all it takes to start syncing. The switch
    /// exists to pause syncing without throwing the credentials away.
    static var isEnabled: Bool {
        get { defaults.object(forKey: Key.enabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    static var isConfigured: Bool {
        token != nil && dataSourceID != nil && schema != nil
    }

    static var isActive: Bool { isEnabled && isConfigured }

    /// The database as a browsable page.
    static var databaseURL: URL? {
        guard let id = databaseID?.replacingOccurrences(of: "-", with: "") else { return nil }
        return URL(string: "https://www.notion.so/\(id)")
    }

    static func forget() {
        token = nil
        databaseID = nil
        dataSourceID = nil
        schema = nil
    }

    // MARK: - Identifiers

    private static let idExpression = try? NSRegularExpression(
        pattern: "[0-9a-fA-F]{32}|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

    /// Pulls a Notion id out of whatever was pasted — a bare id, a dashed uuid, or a full
    /// share URL with a title slug in front of it.
    static func extractID(from raw: String) -> String? {
        // Drop the query string first: a database URL carries `?v=<view id>`, which is a
        // second 32-hex run and would otherwise win as the last match.
        let path = raw.split(separator: "?").first.map(String.init) ?? raw
        guard let expression = idExpression else { return nil }

        let ns = path as NSString
        let matches = expression.matches(in: path, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return nil }

        let hex = ns.substring(with: last.range)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard hex.count == 32 else { return nil }

        func slice(_ from: Int, _ to: Int) -> String {
            let start = hex.index(hex.startIndex, offsetBy: from)
            let end = hex.index(hex.startIndex, offsetBy: to)
            return String(hex[start..<end])
        }
        return [slice(0, 8), slice(8, 12), slice(12, 16), slice(16, 20), slice(20, 32)]
            .joined(separator: "-")
    }
}
