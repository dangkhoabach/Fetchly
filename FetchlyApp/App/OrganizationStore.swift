import FetchlyCore
import Foundation
import Observation

/// Categories and server rules as edited in Settings, for the screens that
/// sort, file and filter downloads.
@Observable
@MainActor
final class OrganizationStore {
    static let shared = OrganizationStore()

    private(set) var rules = CategoryRules()
    private(set) var hostRules: [HostRule] = []
    /// Servers with a sign-in saved in Settings; the Keychain itself isn't observable.
    private(set) var signedInHosts: Set<String> = []

    private init() {
        reload()
    }

    func reload() {
        rules = (try? AppServices.organizationRepo.categoryRules()) ?? CategoryRules()
        hostRules = (try? AppServices.organizationRepo.hostRules()) ?? []
        signedInHosts = Set(hostRules.map(\.host).filter { KeychainHTTPCredentials.signInUser(host: $0) != nil })
    }

    /// Where a new download of the category goes: its own folder, if set and
    /// still usable, else the download folder.
    func outputDir(for category: FileCategory) -> String {
        if let folder = rules.settings(for: category).folder,
           (try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)) != nil {
            return folder
        }
        return AppSettings.ensureOutputDir()
    }

    func save(_ settings: CategorySettings, for category: FileCategory) throws {
        try AppServices.organizationRepo.save(settings, for: category)
        reload()
    }

    func save(_ rule: HostRule) async throws {
        try AppServices.organizationRepo.save(rule)
        reload()
        await AppServices.downloadManager.reloadHostRules()
    }

    func deleteHostRule(_ host: String) async throws {
        try AppServices.organizationRepo.deleteHostRule(host: host)
        KeychainHTTPCredentials.removeSignIn(host: host)
        reload()
        await AppServices.downloadManager.reloadHostRules()
    }
}
