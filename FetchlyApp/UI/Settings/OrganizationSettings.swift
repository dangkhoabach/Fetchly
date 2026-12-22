import FetchlyCore
import SwiftUI

extension FileCategory {
    @MainActor
    var label: String { t("category.\(rawValue)") }

    var systemImage: String {
        switch self {
        case .video: "film"
        case .audio: "music.note"
        case .document: "doc.text"
        case .archive: "archivebox"
        case .application: "app.badge"
        case .diskImage: "opticaldiscdrive"
        case .other: "doc"
        }
    }
}

/// The categories: where each one's downloads go and what happens to them.
struct CategoriesSection: View {
    @State private var editing: FileCategory?
    private var store: OrganizationStore { .shared }

    var body: some View {
        Section {
            ForEach(FileCategory.allCases, id: \.self) { category in
                let settings = store.rules.settings(for: category)
                HStack {
                    Label(category.label, systemImage: category.systemImage)
                    Spacer()
                    Text(summary(settings))
                        .font(.caption)
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(t("settings.edit")) { editing = category }
                }
            }
            Text(t("settings.categoriesHint")).font(.caption).foregroundStyle(Theme.tertiary)
        } header: {
            Text(t("settings.section.categories"))
        }
        .sheet(item: $editing) { category in
            CategoryEditor(category: category, settings: store.rules.settings(for: category))
        }
    }

    private func summary(_ settings: CategorySettings) -> String {
        var parts = [settings.folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? t("settings.category.defaultFolder")]
        let actions = settings.actions
        if actions.extract { parts.append(t("settings.category.extract")) }
        if let preset = actions.convert { parts.append(preset.rawValue.uppercased()) }
        if actions.shortcut?.isEmpty == false { parts.append(t("settings.category.shortcut")) }
        if actions.reveal { parts.append(t("settings.category.reveal")) }
        if actions.open { parts.append(t("settings.category.open")) }
        return parts.joined(separator: " · ")
    }
}

private struct CategoryEditor: View {
    let category: FileCategory
    @State var settings: CategorySettings
    @State private var extensions = ""
    @State private var hosts = ""
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(category.label, systemImage: category.systemImage)
                .font(.headline)
                .padding([.horizontal, .top])
            Form {
                Section {
                    TextField(t("settings.category.extensions"), text: $extensions, prompt: Text("mp4, mkv, webm"))
                    TextField(t("settings.category.hosts"), text: $hosts, prompt: Text("example.com"))
                    Text(t("settings.category.hostsHint")).font(.caption).foregroundStyle(Theme.tertiary)
                    LabeledContent(t("settings.category.folder")) {
                        HStack {
                            Text(verbatim: settings.folder.map { ($0 as NSString).abbreviatingWithTildeInPath }
                                ?? t("settings.category.defaultFolder"))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(Theme.tertiary)
                            Button(t("settings.browse")) {
                                if let picked = OutputDirWarningView.pickOutputDir(current: settings.folder ?? AppSettings.ensureOutputDir()) {
                                    settings.folder = picked
                                }
                            }
                            if settings.folder != nil {
                                Button(t("settings.category.useDefaultFolder")) { settings.folder = nil }
                            }
                        }
                    }
                }
                Section(t("settings.category.afterDownload")) {
                    Toggle(t("settings.category.extract"), isOn: $settings.actions.extract)
                    Toggle(t("settings.category.deleteArchive"), isOn: $settings.actions.deleteArchive)
                        .disabled(!settings.actions.extract)
                    Picker(t("settings.category.convert"), selection: $settings.actions.convert) {
                        Text(t("settings.category.convert.none")).tag(ConvertPreset?.none)
                        Text(t("settings.category.convert.mp4")).tag(ConvertPreset?.some(.mp4))
                        Text(t("settings.category.convert.mp3")).tag(ConvertPreset?.some(.mp3))
                        Text(t("settings.category.convert.m4a")).tag(ConvertPreset?.some(.m4a))
                    }
                    TextField(t("settings.category.shortcut"), text: Binding(
                        get: { settings.actions.shortcut ?? "" },
                        set: { settings.actions.shortcut = $0.isEmpty ? nil : $0 }
                    ), prompt: Text(t("settings.category.shortcutPrompt")))
                    Toggle(t("settings.category.reveal"), isOn: $settings.actions.reveal)
                    Toggle(t("settings.category.open"), isOn: $settings.actions.open)
                    Text(t("settings.category.afterDownloadHint")).font(.caption).foregroundStyle(Theme.tertiary)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(Theme.bad)
                }
            }
            .formStyle(.grouped)
            HStack {
                Button(t("settings.category.reset")) {
                    load(CategoryRules.defaults[category] ?? settings)
                }
                Spacer()
                Button(t("settings.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(t("settings.save")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 520, height: 600)
        .onAppear { load(settings) }
    }

    private func load(_ value: CategorySettings) {
        settings = value
        extensions = value.extensions.joined(separator: ", ")
        hosts = value.hosts.joined(separator: ", ")
    }

    private func save() {
        settings.extensions = Self.list(extensions).map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
        settings.hosts = Self.list(hosts)
        if !settings.actions.extract { settings.actions.deleteArchive = false }
        do {
            try OrganizationStore.shared.save(settings, for: category)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Comma or space separated, lowercased, without repeats.
    static func list(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.lowercased() }
            .filter { seen.insert($0).inserted }
    }
}

/// Rules per server: connections, speed, headers and a saved sign-in.
struct ServerRulesSection: View {
    @State private var editing: HostRule?
    private var store: OrganizationStore { .shared }

    var body: some View {
        Section {
            ForEach(store.hostRules) { rule in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: rule.host)
                        Text(summary(rule)).font(.caption).foregroundStyle(Theme.tertiary)
                    }
                    Spacer()
                    Button(t("settings.edit")) { editing = rule }
                    Button(t("settings.server.delete"), role: .destructive) {
                        Task { try? await store.deleteHostRule(rule.host) }
                    }
                }
            }
            HStack {
                Text(t("settings.serversHint")).font(.caption).foregroundStyle(Theme.tertiary)
                Spacer()
                Button(t("settings.server.add")) { editing = HostRule(host: "") }
            }
        } header: {
            Text(t("settings.section.servers"))
        }
        .sheet(item: $editing) { rule in
            HostRuleEditor(rule: rule, isNew: rule.host.isEmpty, savedRate: rule.rateLimit)
        }
    }

    private func summary(_ rule: HostRule) -> String {
        var parts: [String] = []
        if let connections = rule.maxConnections { parts.append(t("queue.connections", ["count": "\(connections)"])) }
        if let rate = rule.rateLimit { parts.append(LimitUnit.megabytesPerSecond.label(rate)) }
        if !rule.headers.isEmpty { parts.append(t("settings.server.headerCount", ["count": "\(rule.headers.count)"])) }
        if store.signedInHosts.contains(rule.host) { parts.append(t("settings.server.signedIn")) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

private struct HostRuleEditor: View {
    @State var rule: HostRule
    let isNew: Bool
    /// The limit the rule came with; it stays a choice when it isn't a round one.
    let savedRate: Int64?
    @State private var headers = ""
    @State private var user = ""
    @State private var password = ""
    @State private var savedUser: String?
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? t("settings.server.newTitle") : rule.host)
                .font(.headline)
                .padding([.horizontal, .top])
            Form {
                Section {
                    TextField(t("settings.server.host"), text: $rule.host, prompt: Text("files.example.com"))
                        .disabled(!isNew)
                    Text(t("settings.server.hostHint")).font(.caption).foregroundStyle(Theme.tertiary)
                    Picker(t("settings.perHostConnections"), selection: $rule.maxConnections) {
                        Text(t("settings.server.default")).tag(Int?.none)
                        ForEach([1, 2, 4, 6, 8, 12, 16], id: \.self) { Text("\($0)").tag(Int?.some($0)) }
                    }
                    Picker(t("settings.rateLimit"), selection: $rule.rateLimit) {
                        Text(t("settings.rateLimit.unlimited")).tag(Int64?.none)
                        ForEach(LimitUnit.megabytesPerSecond.choices([1, 2, 5, 10, 20, 50], saved: savedRate), id: \.self) { rate in
                            Text(LimitUnit.megabytesPerSecond.label(rate)).tag(Int64?.some(rate))
                        }
                    }
                }
                Section(t("settings.server.headers")) {
                    TextEditor(text: $headers)
                        .font(.body.monospaced())
                        .frame(minHeight: 70)
                    Text(t("settings.server.headersHint")).font(.caption).foregroundStyle(Theme.tertiary)
                }
                Section(t("settings.server.signIn")) {
                    if let savedUser {
                        HStack {
                            Text(t("settings.server.savedSignIn", ["user": savedUser]))
                            Spacer()
                            Button(t("settings.server.removeSignIn")) {
                                KeychainHTTPCredentials.removeSignIn(host: rule.host.lowercased())
                                self.savedUser = nil
                                OrganizationStore.shared.reload()
                            }
                        }
                    }
                    TextField(t("auth.user"), text: $user)
                    SecureField(t("auth.password"), text: $password)
                    Text(t("settings.server.signInHint")).font(.caption).foregroundStyle(Theme.tertiary)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(Theme.bad)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(t("settings.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(t("settings.save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(Self.host(rule.host) == nil)
            }
            .padding()
        }
        .frame(width: 520, height: 600)
        .onAppear {
            headers = rule.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
            if !isNew { savedUser = KeychainHTTPCredentials.signInUser(host: rule.host) }
        }
    }

    /// A bare host, also when a whole link was pasted.
    static func host(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        let host = URL(string: trimmed)?.host ?? URL(string: "https://" + trimmed)?.host
        guard let host, !host.isEmpty, !host.contains(" ") else { return nil }
        return host
    }

    private func save() {
        guard let host = Self.host(rule.host) else { return }
        var parsed: [String: String] = [:]
        for line in headers.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else {
                errorMessage = t("settings.server.headerInvalid", ["line": String(line)])
                return
            }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else {
                errorMessage = t("settings.server.headerInvalid", ["line": String(line)])
                return
            }
            parsed[name] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        rule.host = host
        rule.headers = parsed
        if !user.isEmpty {
            KeychainHTTPCredentials.saveSignIn(host: host, user: user, password: password)
        }
        Task {
            do {
                try await OrganizationStore.shared.save(rule)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
