import FetchlyCore
import SwiftUI

/// Downloads handed over by the browser extension, and which browsers have
/// talked to the app.
struct BrowsersSection: View {
    @State private var enabled = AppSettings.browserIntegration()
    @State private var seen = BrowserBridge.lastSeen()

    /// Until the stores list the extension, its folder in the source code.
    private static let extensionPage = URL(string: "https://github.com/dangkhoabach/Fetchly/tree/main/extension")!

    var body: some View {
        Section {
            Toggle(t("settings.browsers.enabled"), isOn: $enabled)
            if enabled {
                let installed = NativeHostManifests.browsers.filter {
                    NativeHostManifests.isInstalled($0, in: BrowserBridge.manifestRoot)
                }
                if installed.isEmpty {
                    Text(t("settings.browsers.none")).foregroundStyle(.secondary)
                }
                ForEach(installed) { browser in
                    LabeledContent(browser.name) {
                        if let date = seen[browser.name] {
                            Text(t("settings.browsers.seen", ["time": date.formatted(Date.RelativeFormatStyle(
                                presentation: .named, locale: Locale(identifier: LocalizationCenter.shared.locale.rawValue)
                            ))]))
                        } else {
                            Text(t("settings.browsers.notSeen")).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button(t("settings.browsers.getExtension")) { NSWorkspace.shared.open(Self.extensionPage) }
                }
            }
            Text(t("settings.browsers.hint")).font(.caption).foregroundStyle(.secondary)
        } header: {
            Text(t("settings.section.browsers"))
        }
        .onChange(of: enabled) { _, on in
            AppSettings.setBrowserIntegration(on)
            if on { BrowserBridge.start() } else { BrowserBridge.stop() }
        }
        .onAppear { seen = BrowserBridge.lastSeen() }
    }
}
