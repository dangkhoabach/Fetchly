import FetchlyCore
import SwiftUI

/// Downloads handed over by the browser extension, and which browsers have
/// talked to the app.
struct BrowsersSection: View {
    @State private var enabled = AppSettings.browserIntegration()
    @State private var seen = BrowserBridge.lastSeen()

    /// The extension's section on the app's page: its download and install steps.
    private static let extensionPage = URL(string: "https://apps.dangkhoabach.vn/fetchly#extension")!

    var body: some View {
        Section {
            Toggle(t("settings.browsers.enabled"), isOn: $enabled)
            if enabled {
                let installed = NativeHostManifests.browsers.filter {
                    NativeHostManifests.isInstalled($0, in: BrowserBridge.manifestRoot)
                }
                if installed.isEmpty {
                    Text(t("settings.browsers.none")).foregroundStyle(Theme.tertiary)
                }
                ForEach(installed) { browser in
                    LabeledContent(browser.name) {
                        if let date = seen[browser.name] {
                            Text(t("settings.browsers.seen", ["time": date.formatted(Date.RelativeFormatStyle(
                                presentation: .named, locale: Locale(identifier: LocalizationCenter.shared.locale.rawValue)
                            ))]))
                        } else {
                            Text(t("settings.browsers.notSeen")).foregroundStyle(Theme.tertiary)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button(t("settings.browsers.getExtension")) { NSWorkspace.shared.open(Self.extensionPage) }
                }
            }
            Text(t("settings.browsers.hint")).font(.caption).foregroundStyle(Theme.tertiary)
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
