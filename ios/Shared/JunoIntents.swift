import AppIntents
import Foundation

// Juno App Intents — log money without opening the app.
//
// Used by Siri ("Log an expense in Juno"), the Shortcuts app, Back Tap, the
// Action Button, and the widget's buttons. Each run appends one JSON entry to
// an inbox in the shared App Group; Juno imports it on its next launch or
// resume (lib/core/ios/intent_inbox.dart — keep the two in sync).
//
// Built into the Runner target (and the JunoWidget target, if you add one).

let junoAppGroup = "group.com.kronbii.juno"

// MARK: - Inbox

enum JunoInbox {
    static let key = "juno.inbox"

    /// Appends an entry. UserDefaults is shared with the app through the
    /// App Group; home_widget reads the same key from Flutter.
    static func append(_ entry: [String: Any]) {
        guard let defaults = UserDefaults(suiteName: junoAppGroup) else { return }
        var list: [[String: Any]] = []
        if let raw = defaults.string(forKey: key),
           let data = raw.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            list = parsed
        }
        list.append(entry)
        if let data = try? JSONSerialization.data(withJSONObject: list),
           let text = String(data: data, encoding: .utf8) {
            defaults.set(text, forKey: key)
        }
    }

    static func entry(amount: Double?, currency: String?, category: String?, scope: String?,
                      type: String?, note: String?, text: String?) -> [String: Any] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss" // local time, no zone: Juno uses the local day
        var e: [String: Any] = ["id": UUID().uuidString.lowercased(), "at": f.string(from: Date())]
        if let amount { e["amount"] = amount }
        if let currency { e["currency"] = currency }
        if let category { e["category"] = category }
        if let scope { e["scope"] = scope }
        if let type { e["type"] = type }
        if let note, !note.isEmpty { e["note"] = note }
        if let text, !text.isEmpty { e["text"] = text }
        return e
    }
}

// MARK: - Catalog (categories Juno publishes for Siri)

struct JunoCatalog: Decodable {
    struct Cat: Decodable { let name: String; let kind: String; let scope: String }
    let categories: [Cat]
    let currencies: [String]

    static func load() -> JunoCatalog {
        guard let raw = UserDefaults(suiteName: junoAppGroup)?.string(forKey: "juno.catalog"),
              let data = raw.data(using: .utf8),
              let c = try? JSONDecoder().decode(JunoCatalog.self, from: data)
        else { return JunoCatalog(categories: [], currencies: ["USD"]) }
        return c
    }
}

/// A spending category belongs to one scope, and two scopes can each have
/// one of the same name ("Subscriptions"), so the scope is part of its id.
struct CategoryEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Category")
    static var defaultQuery = CategoryQuery()

    var id: String { kind == "expense" ? "\(scope):\(name)" : name }
    let name: String
    let kind: String
    let scope: String

    var displayRepresentation: DisplayRepresentation {
        kind == "expense"
            ? DisplayRepresentation(title: "\(name)", subtitle: "\(scope.capitalized)")
            : DisplayRepresentation(title: "\(name)")
    }
}

struct CategoryQuery: EntityStringQuery {
    private func all() -> [CategoryEntity] {
        JunoCatalog.load().categories.map { CategoryEntity(name: $0.name, kind: $0.kind, scope: $0.scope) }
    }

    // Shortcuts saved before categories had a scope stored the bare name.
    func entities(for identifiers: [String]) async throws -> [CategoryEntity] {
        all().filter { identifiers.contains($0.id) || identifiers.contains($0.name) }
    }

    func entities(matching string: String) async throws -> [CategoryEntity] {
        let q = string.lowercased()
        return all().filter { $0.name.lowercased().contains(q) }
    }

    func suggestedEntities() async throws -> [CategoryEntity] {
        all().filter { $0.kind == "expense" }
    }
}

/// Personal or household: the only two scopes since December 2026.
enum ScopeOption: String, AppEnum {
    case personal, household
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Personal or household")
    static var caseDisplayRepresentations: [ScopeOption: DisplayRepresentation] = [
        .personal: "Personal",
        .household: "Household",
    ]
}

enum CurrencyOption: String, AppEnum {
    case usd = "USD", lbp = "LBP"
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Currency")
    static var caseDisplayRepresentations: [CurrencyOption: DisplayRepresentation] = [
        .usd: "US dollars",
        .lbp: "Lebanese pounds",
    ]
}

// MARK: - Intents

/// The Back Tap action: always asks how much, what it was and who it was
/// for, in that order (all three required, so iPhone asks every time). Juno
/// picks the category from what it was when it imports the entry: your
/// history, else keywords at once, which the AI then checks once reachable.
struct LogPurchaseIntent: AppIntent {
    static var title: LocalizedStringResource = "Log purchase"
    static var description = IntentDescription(
        "Asks how much, what it was and who it was for, and adds it to Juno without opening it. Juno picks the category from what you wrote.")
    static var openAppWhenRun = false

    @Parameter(title: "Amount", requestValueDialog: "How much?")
    var amount: Double

    @Parameter(title: "What was it", requestValueDialog: "What was it?")
    var note: String

    @Parameter(title: "Personal or household", requestValueDialog: "Personal or household?")
    var scope: ScopeOption

    @Parameter(title: "Currency", default: .usd)
    var currency: CurrencyOption

    init() {}

    static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$amount) for \(\.$note), \(\.$scope)") {
            \.$currency
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let entry = JunoInbox.entry(
            amount: amount, currency: currency.rawValue, category: nil,
            scope: scope.rawValue, type: "expense", note: note, text: nil)
        JunoInbox.append(entry)
        let sent = await JunoUpload.send(entry)
        let money = currency == .lbp
            ? "LBP \(Int(amount).formatted())"
            : amount.formatted(.currency(code: "USD"))
        return .result(dialog: "Saved \(money) · \(note) · \(scope.rawValue.capitalized).\(JunoUpload.later(sent))")
    }
}

/// "Log expense" — amount, optional category and who it was for. Also the
/// widget's one-tap buttons, which can't ask anything.
struct LogExpenseIntent: AppIntent {
    static var title: LocalizedStringResource = "Log expense"
    static var description = IntentDescription("Adds an expense to Juno without opening it.")
    static var openAppWhenRun = false

    @Parameter(title: "Amount", requestValueDialog: "How much?")
    var amount: Double

    @Parameter(title: "Currency", default: .usd)
    var currency: CurrencyOption

    @Parameter(title: "Category", requestValueDialog: "What for?")
    var category: CategoryEntity?

    @Parameter(title: "Personal or household", requestValueDialog: "Personal or household?")
    var scope: ScopeOption?

    // Left without a category, Juno files the entry from this note.
    @Parameter(title: "Note", requestValueDialog: "What was it?")
    var note: String?

    init() {}

    init(amount: Double, category: String?, scope: String? = nil, currency: CurrencyOption = .usd) {
        self.amount = amount
        self.currency = currency
        self.category = category.map { CategoryEntity(name: $0, kind: "expense", scope: scope ?? "personal") }
        self.scope = scope.flatMap { ScopeOption(rawValue: $0) }
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$amount) \(\.$currency) on \(\.$category)") {
            \.$scope
            \.$note
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // A spending category's own scope says who it was for.
        let who = category.flatMap { $0.kind == "expense" ? $0.scope : nil } ?? scope?.rawValue
        let entry = JunoInbox.entry(
            amount: amount, currency: currency.rawValue, category: category?.name,
            scope: who, type: "expense", note: note, text: nil)
        JunoInbox.append(entry)
        let sent = await JunoUpload.send(entry)
        let money = currency == .lbp
            ? "LBP \(Int(amount).formatted())"
            : amount.formatted(.currency(code: "USD"))
        let what = category.map { " · \($0.name)" } ?? ""
        let forWhom = who.map { " · \($0.capitalized)" } ?? ""
        return .result(dialog: "Saved \(money)\(what)\(forWhom).\(JunoUpload.later(sent))")
    }
}

/// "Tell Juno what I spent" — one sentence, parsed by Juno like the add
/// sheet's quick line ("40k taxi yesterday", "salary 5200").
struct LogByTextIntent: AppIntent {
    static var title: LocalizedStringResource = "Log by sentence"
    static var description = IntentDescription("Say or type it naturally, e.g. “12 coffee kalei” or “40k taxi yesterday”.")
    static var openAppWhenRun = false

    @Parameter(title: "What you spent", requestValueDialog: "What did you spend?")
    var text: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let entry = JunoInbox.entry(
            amount: nil, currency: nil, category: nil, scope: nil, type: nil, note: nil, text: text)
        JunoInbox.append(entry)
        // Without a number there is nothing to log yet: say so now rather
        // than let it wait unseen. Juno lists it for you to finish.
        guard text.rangeOfCharacter(from: .decimalDigits) != nil else {
            return .result(dialog: "No amount in “\(text)”. Open Juno to finish it.")
        }
        let sent = await JunoUpload.send(entry)
        return .result(dialog: "Saved “\(text)”.\(JunoUpload.later(sent))")
    }
}

/// Opens Juno's add sheet (Control Center, Action Button fallback).
@available(iOS 18.0, *)
struct OpenQuickAddIntent: AppIntent {
    static var title: LocalizedStringResource = "New Juno entry"
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "juno://add")!))
    }
}

// MARK: - Siri phrases

struct JunoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: LogPurchaseIntent(),
            phrases: [
                "Log a purchase in \(.applicationName)",
                "Log an expense in \(.applicationName)",
                "Add to \(.applicationName)",
            ],
            shortTitle: "Log purchase",
            systemImageName: "plus.circle"
        )
        AppShortcut(
            intent: LogExpenseIntent(),
            phrases: [
                "Log a \(\.$category) expense in \(.applicationName)",
            ],
            shortTitle: "Log expense",
            systemImageName: "tag"
        )
        AppShortcut(
            intent: LogByTextIntent(),
            phrases: [
                "Tell \(.applicationName) what I spent",
                "Log in \(.applicationName) by voice",
            ],
            shortTitle: "Log by sentence",
            systemImageName: "text.bubble"
        )
    }
}

// MARK: - Upload (server inbox)

/// Sends an entry to Juno's server inbox (the `inbox` edge function), so the
/// other devices get it on their next sync without this phone opening Juno.
/// Juno writes `juno.upload` (a JSON string: url, anonKey, secret) into the
/// App Group while it is signed in to sync (lib/core/sync/server_inbox.dart).
/// Best effort: every failure is ignored. The entry is always in the local
/// inbox too, and both copies carry the same id, so Juno never adds it twice.
enum JunoUpload {
    static let key = "juno.upload"

    private struct Config: Decodable {
        let url: String
        let anonKey: String
        let secret: String
    }

    /// True when the server took it: the entry reaches your other devices
    /// within minutes, without opening Juno.
    @discardableResult
    static func send(_ item: [String: Any]) async -> Bool {
        guard let raw = UserDefaults(suiteName: junoAppGroup)?.string(forKey: key),
              let data = raw.data(using: .utf8),
              let config = try? JSONDecoder().decode(Config.self, from: data),
              !config.secret.isEmpty
        else { return false }
        var base = config.url
        while base.hasSuffix("/") { base.removeLast() }
        guard let endpoint = URL(string: base + "/functions/v1/inbox") else { return false }

        // data(withJSONObject:) raises an Objective-C exception, which Swift
        // can't catch, for anything that isn't valid JSON: check first.
        let body: [String: Any] = ["items": [item]]
        guard JSONSerialization.isValidJSONObject(body),
              let payload = try? JSONSerialization.data(withJSONObject: body)
        else { return false }

        var request = URLRequest(url: endpoint, timeoutInterval: 6)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue(config.secret, forHTTPHeaderField: "x-juno-device")
        request.httpBody = payload

        // The resource timeout caps the whole exchange at 6 seconds.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 6
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let result = try? await session.data(for: request),
              let http = result.1 as? HTTPURLResponse
        else { return false }
        return http.statusCode == 200
    }

    /// What the dialog adds when the upload didn't go through.
    static func later(_ sent: Bool) -> String {
        sent ? "" : " It syncs when you next open Juno."
    }
}
