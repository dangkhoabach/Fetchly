import Foundation

/// A server asking who is downloading.
public struct HTTPAuthChallenge: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var realm: String?
    /// How many answers the server already refused for this request.
    public var failures: Int

    public init(host: String, port: Int, realm: String?, failures: Int) {
        self.host = host
        self.port = port
        self.realm = realm
        self.failures = failures
    }
}

/// Where file downloads get a user name and password: the app answers from
/// the Keychain, and asks the user when it has nothing or the server
/// refused what it had.
public protocol HTTPCredentialProvider: Sendable {
    /// The user name and password to send, or nil to give up, which leaves
    /// the download failed with "needs sign-in".
    func credential(for challenge: HTTPAuthChallenge) async -> (user: String, password: String)?
}

/// Answers Basic and Digest challenges, for the probe and every connection.
/// A user name and password written in the link are tried first.
enum HTTPAuthentication {
    typealias SignIn = (user: String, password: String)

    /// The link without its user name and password, which are returned
    /// apart: URLSession would send them still percent-encoded, and they
    /// don't belong in "Where from" either.
    static func split(_ url: URL) -> (url: URL, signIn: SignIn?) {
        guard let user = url.user(percentEncoded: false),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return (url, nil) }
        let password = url.password(percentEncoded: false) ?? ""
        components.user = nil
        components.password = nil
        return (components.url ?? url, (user, password))
    }

    static func answer(
        _ challenge: URLAuthenticationChallenge, signIn: SignIn?, provider: (any HTTPCredentialProvider)?
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic
                || space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest
        else { return (.performDefaultHandling, nil) }

        var failures = challenge.previousFailureCount
        if let signIn {
            if failures == 0 {
                return (.useCredential, URLCredential(user: signIn.user, password: signIn.password, persistence: .forSession))
            }
            failures -= 1
        }
        let asked = HTTPAuthChallenge(host: space.host, port: space.port, realm: space.realm, failures: failures)
        guard let provider, let answer = await provider.credential(for: asked) else {
            // URLSession then hands over the 401 itself, which ends the
            // download as needing sign-in.
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(user: answer.user, password: answer.password, persistence: .forSession))
    }
}

/// The probe's per-task delegate, for challenges only.
final class HTTPChallengeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let signIn: HTTPAuthentication.SignIn?
    private let provider: (any HTTPCredentialProvider)?

    init(signIn: HTTPAuthentication.SignIn?, provider: (any HTTPCredentialProvider)?) {
        self.signIn = signIn
        self.provider = provider
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await HTTPAuthentication.answer(challenge, signIn: signIn, provider: provider)
    }
}
