import AppKit
import FetchlyCore
import Security

/// User names and passwords for servers that ask, kept in the login
/// Keychain by host and port. With nothing saved, or when the server refused what was sent, the
/// user is asked; every connection asking at that moment waits for the
/// same answer instead of opening its own dialog.
actor KeychainHTTPCredentials: HTTPCredentialProvider {
    typealias Answer = (user: String, password: String)

    /// An answer this recent is given to connections whose own attempt
    /// failed before the user answered, instead of asking again.
    private static let fresh: TimeInterval = 5

    private var asking: [String: Task<Answer?, Never>] = [:]
    /// Answers for this run, remembered or not, with when they were given.
    private var given: [String: (answer: Answer?, at: Date)] = [:]

    func credential(for challenge: HTTPAuthChallenge) async -> Answer? {
        let key = "\(challenge.host):\(challenge.port)"
        if challenge.failures == 0 {
            if let answer = given[key]?.answer { return answer }
            if let saved = Self.load(host: challenge.host, port: challenge.port) { return saved }
        } else if let recent = given[key], Date().timeIntervalSince(recent.at) < Self.fresh {
            return recent.answer
        }
        if let running = asking[key] { return await running.value }

        let task = Task { @MainActor in
            Self.ask(challenge, user: Self.load(host: challenge.host, port: challenge.port)?.user)
        }
        asking[key] = Task { await task.value.map { ($0.user, $0.password) } }
        let reply = await task.value
        asking[key] = nil
        let answer = reply.map { Answer(user: $0.user, password: $0.password) }
        given[key] = (answer, Date())
        if let reply, reply.remember {
            Self.save(host: challenge.host, port: challenge.port, user: reply.user, password: reply.password)
        }
        return answer
    }

    // MARK: - Asking

    @MainActor
    private static func ask(_ challenge: HTTPAuthChallenge, user: String?) -> (user: String, password: String, remember: Bool)? {
        let alert = NSAlert()
        alert.messageText = t("auth.title", ["host": challenge.host])
        alert.informativeText = t(challenge.failures == 0 ? "auth.message" : "auth.messageRetry")
        alert.addButton(withTitle: t("auth.signIn"))
        alert.addButton(withTitle: t("auth.cancel"))

        let userField = NSTextField(string: user ?? "")
        userField.placeholderString = t("auth.user")
        let passwordField = NSSecureTextField(string: "")
        passwordField.placeholderString = t("auth.password")
        let remember = NSButton(checkboxWithTitle: t("auth.remember"), target: nil, action: nil)
        remember.state = .on
        let stack = NSStackView(views: [userField, passwordField, remember])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 280, height: 84)
        for field in [userField, passwordField] {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        }
        alert.accessoryView = stack
        alert.window.initialFirstResponder = user == nil ? userField : passwordField

        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn, !userField.stringValue.isEmpty else { return nil }
        return (userField.stringValue, passwordField.stringValue, remember.state == .on)
    }

    // MARK: - Keychain

    /// Fetchly's own items only, so nothing a browser saved for the same
    /// host is ever read or replaced.
    private static let service = "Fetchly sign-in"

    private struct Saved: Codable {
        var user: String
        var password: String
    }

    /// "host:port" when saved from a server's question, "host" when set in
    /// Settings for every port of the server.
    private static func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func load(host: String, port: Int) -> Answer? {
        load(account: "\(host):\(port)") ?? load(account: host)
    }

    private static func load(account: String) -> Answer? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let saved = try? JSONDecoder().decode(Saved.self, from: data)
        else { return nil }
        return (saved.user, saved.password)
    }

    private static func save(host: String, port: Int, user: String, password: String) {
        save(account: "\(host):\(port)", label: host, user: user, password: password)
    }

    // MARK: - Settings

    /// The user name saved for the server in Settings, if any. Read from the
    /// item's attributes, never its secret, so showing it asks for nothing.
    static func signInUser(host: String) -> String? {
        var query = query(account: host)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any]
        else { return nil }
        return (attributes[kSecAttrGeneric as String] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func saveSignIn(host: String, user: String, password: String) {
        save(account: host, label: host, user: user, password: password)
    }

    static func removeSignIn(host: String) {
        SecItemDelete(query(account: host) as CFDictionary)
    }

    private static func save(account: String, label host: String, user: String, password: String) {
        guard let data = try? JSONEncoder().encode(Saved(user: user, password: password)) else { return }
        let match = query(account: account)
        // The user name also goes in an attribute, for Settings to show it.
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrGeneric as String: Data(user.utf8)]
        if SecItemUpdate(match as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            var item = match.merging(update) { _, new in new }
            item[kSecAttrLabel as String] = "Fetchly: \(host)"
            SecItemAdd(item as CFDictionary, nil)
        }
    }
}
