import Foundation
import os

/// Which column in the target data source holds what.
///
/// Resolved once from the live schema rather than hardcoded, so a database you built by
/// hand works as long as it has the right *types* — the column names are yours to choose.
/// Everything but the title is optional: a database with no Priority column simply never
/// receives a priority.
struct NotionSchema: Codable, Equatable {
    var titleProperty: String
    /// A checkbox column, if the database has one.
    var doneProperty: String?
    /// A `status` column, used when there's no checkbox — this is how Notion's own task
    /// templates model completion, so supporting it is what lets the app sync into them.
    var statusProperty: String?
    /// Option names within that status column, taken from its Complete / To-do groups.
    var statusDoneOption: String?
    var statusOpenOption: String?
    var categoryProperty: String?
    var priorityProperty: String?
    var effortProperty: String?
    var dueProperty: String?
    var sourceNoteProperty: String?

    var summary: String {
        let done = doneProperty.map { "Done → \($0)" }
            ?? statusProperty.map { property in
                let states = [statusOpenOption, statusDoneOption].compactMap { $0 }.joined(separator: " / ")
                return "Done → \(property)\(states.isEmpty ? "" : " (\(states))")"
            }
        let found = [
            "Title → \(titleProperty)",
            done,
            categoryProperty.map { "Category → \($0)" } ?? "Category → not mapped",
            dueProperty.map { "Due → \($0)" },
            priorityProperty.map { "Priority → \($0)" },
            effortProperty.map { "Effort level → \($0)" },
            sourceNoteProperty.map { "Source Note → \($0)" },
        ].compactMap { $0 }
        return found.joined(separator: "\n")
    }
}

enum NotionError: LocalizedError {
    case notConfigured
    case badIdentifier
    case http(status: Int, message: String)
    case malformedResponse
    case noDataSource
    case missingTitleProperty

    /// The page this referred to no longer exists as an editable row — deleted, or sitting
    /// in Notion's trash. Either way the mapping to it is dead and should be forgotten.
    var meansPageIsGone: Bool {
        guard case .http(let status, let message) = self else { return false }
        if status == 404 { return true }
        // Notion answers an edit to a trashed page with 400 and says so in the message.
        return status == 400 && message.localizedCaseInsensitiveContains("archived")
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Add your Notion token and database in Settings first."
        case .badIdentifier:
            "That doesn't look like a Notion link or ID."
        case .http(let status, let message):
            switch status {
            case 401: "Notion rejected the token (401). Check it was copied in full."
            case 403, 404:
                "Notion can't see that page (\(status)). Share it with your integration "
                + "via the ⋯ menu → Connections."
            case 429: "Notion is rate limiting (429). It'll retry on the next edit."
            default: "Notion returned \(status): \(message)"
            }
        case .malformedResponse:
            "Notion sent back something unexpected."
        case .noDataSource:
            "That database has no data source to write to."
        case .missingTitleProperty:
            "That database has no title column."
        }
    }
}

/// A thin, stateless wrapper over the handful of Notion endpoints this app needs.
///
/// Every call takes its credentials as arguments rather than holding them, which keeps it
/// free of the shared mutable state that would otherwise need an actor around it.
enum NotionAPIClient {

    /// Pinned deliberately. Notion keeps old versions working forever, so a pin is safe;
    /// what isn't safe is silently following whatever is current and having request shapes
    /// change underneath a shipped build.
    static let apiVersion = "2026-03-11"
    private static let base = URL(string: "https://api.notion.com/v1/")!
    private static let log = Logger(subsystem: "com.vidhaan.stickynotes", category: "notion-api")

    // MARK: - Setup

    /// A Notion database contains one or more *data sources*; pages are written to a data
    /// source, not to the database itself. This resolves the one to write to.
    static func resolveDataSourceID(databaseID: String, token: String) async throws -> String {
        let json = try await send("GET", "databases/\(databaseID)", token: token)
        guard let sources = json["data_sources"] as? [[String: Any]] else {
            throw NotionError.malformedResponse
        }
        guard let first = sources.first, let id = first["id"] as? String else {
            throw NotionError.noDataSource
        }
        return id
    }

    static func fetchSchema(dataSourceID: String, token: String) async throws -> NotionSchema {
        let json = try await send("GET", "data_sources/\(dataSourceID)", token: token)
        guard let properties = json["properties"] as? [String: Any] else {
            throw NotionError.malformedResponse
        }
        return try schema(from: properties)
    }

    /// Builds a correctly shaped database so first-run setup isn't an exercise in getting
    /// six column types right by hand.
    static func createDatabase(
        parentPageID: String, token: String, title: String = "Sticky Notes To-Dos"
    ) async throws -> (databaseID: String, dataSourceID: String, schema: NotionSchema) {
        let body: [String: Any] = [
            "parent": ["type": "page_id", "page_id": parentPageID],
            "title": [["type": "text", "text": ["content": title]]],
            "initial_data_source": [
                "properties": [
                    "Task": ["type": "title", "title": [:]],
                    "Done": ["type": "checkbox", "checkbox": [:]],
                    "Category": ["type": "select", "select": ["options": []]],
                    "Due": ["type": "date", "date": [:]],
                    "Priority": ["type": "select", "select": ["options": [
                        ["name": "High", "color": "red"],
                        ["name": "Medium", "color": "yellow"],
                        ["name": "Low", "color": "gray"],
                    ]]],
                    "Effort level": ["type": "select", "select": ["options": [
                        ["name": "Easy", "color": "green"],
                        ["name": "Medium", "color": "yellow"],
                        ["name": "Hard", "color": "red"],
                    ]]],
                    "Source Note": ["type": "rich_text", "rich_text": [:]],
                ]
            ],
        ]
        let json = try await send("POST", "databases", token: token, body: body)
        guard let databaseID = json["id"] as? String else { throw NotionError.malformedResponse }

        // The create response carries the new data source, but shapes vary by version —
        // re-reading the database is the one path that is always right.
        let dataSourceID = try await resolveDataSourceID(databaseID: databaseID, token: token)
        let schema = try await fetchSchema(dataSourceID: dataSourceID, token: token)
        return (databaseID, dataSourceID, schema)
    }

    // MARK: - Pages

    static func createPage(
        _ todo: ParsedTodo, dataSourceID: String, schema: NotionSchema, token: String
    ) async throws -> String {
        let body: [String: Any] = [
            "parent": ["type": "data_source_id", "data_source_id": dataSourceID],
            "properties": properties(for: todo, schema: schema),
        ]
        let json = try await send("POST", "pages", token: token, body: body)
        guard let id = json["id"] as? String else { throw NotionError.malformedResponse }
        return id
    }

    static func updatePage(
        _ pageID: String, todo: ParsedTodo, schema: NotionSchema, token: String
    ) async throws {
        _ = try await send("PATCH", "pages/\(pageID)", token: token,
                           body: ["properties": properties(for: todo, schema: schema)])
    }

    /// Notion has no hard delete over the API — moving a page to the trash is the remove
    /// operation.
    ///
    /// `in_trash` is the field as of the pinned `2026-03-11`, which dropped `archived`
    /// outright. The fallback is only there to keep this working if the pin is ever moved
    /// back to an older version, and costs nothing on the path that's actually taken.
    static func archivePage(_ pageID: String, token: String) async throws {
        do {
            _ = try await send("PATCH", "pages/\(pageID)", token: token, body: ["in_trash": true])
        } catch NotionError.http(let status, _) where status == 400 {
            _ = try await send("PATCH", "pages/\(pageID)", token: token, body: ["archived": true])
        }
    }

    // MARK: - Payload

    private static func properties(for todo: ParsedTodo, schema: NotionSchema) -> [String: Any] {
        var properties: [String: Any] = [
            schema.titleProperty: ["title": [richText(todo.title)]]
        ]
        if let done = schema.doneProperty {
            properties[done] = ["checkbox": todo.checked]
        } else if let status = schema.statusProperty,
                  let option = todo.checked ? schema.statusDoneOption : schema.statusOpenOption {
            // Ticking a box in the note moves the task between the status column's own
            // Complete and To-do groups, so it lands where Notion's board view expects it.
            properties[status] = ["status": ["name": option]]
        }
        if let category = schema.categoryProperty {
            properties[category] = ["select": ["name": selectName(todo.category)]]
        }
        if let priority = schema.priorityProperty {
            // Explicit null clears the column when a `!` is deleted, rather than leaving a
            // stale priority behind forever.
            properties[priority] = todo.priority
                .map { ["select": ["name": $0.notionName]] as [String: Any] }
                ?? ["select": NSNull()]
        }
        if let effort = schema.effortProperty {
            // Defaulting to "Easy" made every untagged item look deliberately triaged,
            // defeating the point of typing `/easy` at all — leave the column blank
            // instead, same as priority.
            properties[effort] = todo.effort
                .map { ["select": ["name": $0.notionName]] as [String: Any] }
                ?? ["select": NSNull()]
        }
        if let due = schema.dueProperty {
            properties[due] = todo.notionDueValue
                .map { ["date": ["start": $0]] as [String: Any] }
                ?? ["date": NSNull()]
        }
        if let source = schema.sourceNoteProperty {
            properties[source] = ["rich_text": [richText(todo.sourceNote)]]
        }
        return properties
    }

    private static func richText(_ string: String) -> [String: Any] {
        ["type": "text", "text": ["content": String(string.prefix(1_900))]]
    }

    /// Notion rejects commas in select option names, and caps their length.
    private static func selectName(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: ",", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = cleaned.isEmpty ? "Uncategorised" : cleaned
        return String(trimmed.prefix(100))
    }

    // MARK: - Schema discovery

    private static func schema(from properties: [String: Any]) throws -> NotionSchema {
        func names(ofType type: String) -> [String] {
            properties.compactMap { name, value in
                (value as? [String: Any])?["type"] as? String == type ? name : nil
            }.sorted()
        }

        /// Matches a column by name against a list of names that actually mean the thing.
        ///
        /// Deliberately not "any column of the right type". Notion's own task template has
        /// two selects — Priority and Effort level — and a loose match happily filed every
        /// category into Effort level. Writing real data into a column that merely happens
        /// to have the right *type* is worse than not mapping it at all.
        ///
        /// `soleFallback` allows an unnamed match only when the database has exactly one
        /// column of that type *in total*. Counting what's left after another field claimed
        /// its match is what caused the Effort level bug: two selects are ambiguous, and
        /// stay ambiguous after one of them is taken.
        func pick(
            _ aliases: [String], ofType type: String,
            excluding taken: Set<String> = [], soleFallback: Bool = true
        ) -> String? {
            let all = names(ofType: type)
            let candidates = all.filter { !taken.contains($0) }
            if let named = candidates.first(where: { candidate in
                aliases.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
            }) { return named }
            guard soleFallback, all.count == 1 else { return nil }
            return candidates.first
        }

        guard let title = names(ofType: "title").first else {
            throw NotionError.missingTitleProperty
        }

        // All three are selects, so whichever is claimed first must not be claimed again —
        // and none may fall back to "the one that's left", which is how a category ended up
        // in Effort level. A select has to be named for what it is.
        let priority = pick(["Priority", "Urgency"], ofType: "select", soleFallback: false)
        let category = pick(["Category", "Categories", "Tag", "Tags", "List", "Project"],
                            ofType: "select",
                            excluding: Set([priority].compactMap { $0 }),
                            soleFallback: false)
        let effort = pick(["Effort level", "Effort", "Size", "Estimate"], ofType: "select",
                          excluding: Set([priority, category].compactMap { $0 }),
                          soleFallback: false)

        // Completion is a checkbox in our own database and a `status` column in Notion's
        // task templates; support both rather than only the shape we happen to create.
        let checkbox = pick(["Done", "Complete", "Completed"], ofType: "checkbox")
        var statusProperty: String?
        var statusDone: String?
        var statusOpen: String?
        if checkbox == nil, let status = pick(["Status"], ofType: "status"),
           let config = (properties[status] as? [String: Any])?["status"] as? [String: Any] {
            let options = (config["options"] as? [[String: Any]]) ?? []
            let groups = (config["groups"] as? [[String: Any]]) ?? []
            func firstOption(inGroupNamed wanted: [String]) -> String? {
                guard let group = groups.first(where: { group in
                    let name = (group["name"] as? String) ?? ""
                    return wanted.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
                }) else { return nil }
                let ids = Set((group["option_ids"] as? [String]) ?? [])
                return options.first { ids.contains(($0["id"] as? String) ?? "") }?["name"] as? String
            }
            let done = firstOption(inGroupNamed: ["Complete", "Done"])
            let open = firstOption(inGroupNamed: ["To-do", "Todo", "Not started"])
            // Both directions or neither. With only one resolved, un-ticking would write
            // nothing and leave a task stuck in Complete forever — worse than never having
            // mapped the column.
            if let done, let open {
                statusProperty = status
                statusDone = done
                statusOpen = open
            }
        }

        return NotionSchema(
            titleProperty: title,
            doneProperty: checkbox,
            statusProperty: statusProperty,
            statusDoneOption: statusDone,
            statusOpenOption: statusOpen,
            categoryProperty: category,
            priorityProperty: priority,
            effortProperty: effort,
            dueProperty: pick(["Due", "Due date", "Date", "Deadline"], ofType: "date"),
            sourceNoteProperty: pick(["Source Note", "Description", "Notes"], ofType: "rich_text"))
    }

    // MARK: - Transport

    @discardableResult
    private static func send(
        _ method: String, _ path: String, token: String, body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        var request = URLRequest(url: base.appending(path: path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(apiVersion, forHTTPHeaderField: "Notion-Version")
        request.timeoutInterval = 20
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NotionError.malformedResponse }

        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            let message = (json?["message"] as? String) ?? String(data: data, encoding: .utf8) ?? ""
            log.error("\(method, privacy: .public) \(path, privacy: .public) → \(http.statusCode)")
            throw NotionError.http(status: http.statusCode, message: message)
        }
        return json ?? [:]
    }
}
