import Foundation
import Testing
import FetchlyTorrentProtocol
@testable import FetchlyCore

struct FailureTextTests {
    /// The key and the values, sorted, in place of a sentence.
    private func found(_ message: String) -> String {
        FailureText.translated(message) { key, values in
            "<" + ([key] + values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }).joined(separator: " ") + ">"
        }
    }

    /// Every sentence the engines write is known, whatever its values.
    @Test func whatTheEnginesSayIsKnown() {
        let errors: [any LocalizedError] = [
            HTTPTransferError.status(404), HTTPTransferError.status(503), HTTPTransferError.notHTTP, HTTPTransferError.changedOnServer,
            HTTPTransferError.ignoredRange, HTTPTransferError.incomplete(expected: 20, got: 10),
            HTTPTransferError.checksumMismatch(algorithm: "SHA-256", expected: "aa", got: "bb"), HTTPTransferError.needsSignIn,
            PartFileError.notEnoughSpace(needed: 5_000_000, available: 1_000), PartFileError.cannotOpen(path: "/tmp/a: b", errno: 13), PartFileError.writeFailed(errno: 5),
            ShareLinkError.megaNoKey, ShareLinkError.megaWrongKey, ShareLinkError.megaGone, ShareLinkError.mega(-9),
            ShareLinkError.driveFolderNotShared, ShareLinkError.emptyFolder, ShareLinkError.pageInsteadOfFile,
            FTPError.needsSignIn, FTPError.notFound, Metalink.MetalinkError.notMetalink, Metalink.MetalinkError.noFiles, FeedError.notAFeed,
            TorrentError.sessionUnavailable, TorrentError.metadataTimedOut, TorrentError.tooLarge,
        ]
        for error in errors {
            let message = error.errorDescription ?? ""
            #expect(found(message).hasPrefix("<failure."), "\(message)")
        }
    }

    @Test(arguments: [
        ("The server answered 404 (not found).", "<failure.status404 name=not found>"),
        ("The server answered 503 (service unavailable).", "<failure.status code=503 name=service unavailable>"),
        ("The server answered 503", "<failure.feedStatus code=503>"),
        ("The download ended early: 10 of 20 bytes.", "<failure.incomplete expected=20 got=10>"),
        // The reason inside a sentence too
        ("Couldn't rename the finished file: The network connection was lost.", "<failure.cannotRename reason=<failure.connectionLost>>"),
        // After the name of a film, a connection or a mirror
        ("Night: part 2: Not a torrent link", "Night: part 2: <failure.notTorrentLink>"),
        ("#2 (1): The request timed out.", "#2 (1): <failure.timedOut>"),
        ("files.example (The request timed out.)", "files.example (<failure.timedOut>)"),
        // Someone else's words
        ("ERROR: [site] abc: Video unavailable", "ERROR: [site] abc: Video unavailable"),
        ("", ""),
    ])
    func sentencesAreFound(message: String, expected: String) {
        #expect(found(message) == expected)
    }

    /// The app's catalog has each sentence, the English one word for word,
    /// and the other one asks for no value the sentence lacks.
    @Test func everySentenceIsTranslated() throws {
        struct Catalog: Decodable {
            struct Entry: Decodable { var localizations: [String: Localization]? }
            struct Localization: Decodable { var stringUnit: Unit? }
            struct Unit: Decodable { var value: String }
            var strings: [String: Entry]
        }
        let file = URL(fileURLWithPath: #filePath).appending(path: "../../../../FetchlyApp/Resources/Localizable.xcstrings").standardized
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: file))
        let names = { (text: String) in Set(text.matches(of: /\{(\w+)\}/).map { String($0.1) }) }
        for sentence in FailureText.known {
            let texts = catalog.strings[sentence.key]?.localizations
            #expect(texts?["en"]?.stringUnit?.value == sentence.english, "\(sentence.key)")
            let vietnamese = texts?["vi"]?.stringUnit?.value ?? ""
            #expect(!vietnamese.isEmpty && vietnamese != sentence.english, "\(sentence.key)")
            #expect(names(vietnamese).isSubset(of: names(sentence.english)), "\(sentence.key)")
        }
        #expect(Set(FailureText.known.map(\.key)).count == FailureText.known.count)
    }
}
