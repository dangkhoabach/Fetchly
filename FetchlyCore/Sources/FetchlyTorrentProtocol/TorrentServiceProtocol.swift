import Foundation

/// One call to the torrent service. Session calls name the session the
/// service handed out when it was opened.
package enum TorrentServiceRequest: Codable, Sendable {
    case open(TorrentSettings)
    case close(session: Int)
    case apply(session: Int, TorrentSettings)
    case listenPort(session: Int)
    case add(session: Int, TorrentAddParams)
    case status(session: Int, id: Int64)
    case pause(session: Int, id: Int64)
    case resume(session: Int, id: Int64)
    case remove(session: Int, id: Int64, deleteFiles: Bool)
    case saveResume(session: Int, id: Int64)
    case connectPeer(session: Int, id: Int64, host: String, port: Int)
    case setLimits(session: Int, id: Int64, download: Int64?, upload: Int64?)
    case setSequential(session: Int, id: Int64, sequential: Bool)
    case setFilePriorities(session: Int, id: Int64, priorities: [UInt8])
    case forceRecheck(session: Int, id: Int64)
    case moveStorage(session: Int, id: Int64, path: String)
    case peers(session: Int, id: Int64)
    case trackers(session: Int, id: Int64)
    case setTrackers(session: Int, id: Int64, trackers: [TorrentTrackerEntry])
    case pieces(session: Int, id: Int64)
    case files(session: Int, id: Int64)
    case torrentFile(session: Int, id: Int64)
    case popAlerts(session: Int)
    case parse(Data)
    case magnetLink(Data)
    case infoHash(magnet: String)
    case setIPFilter(session: Int, TorrentIPFilter)
    /// Answered when the torrent is made; meanwhile `createProgress` reads
    /// how far it got and `cancelCreate` stops it. `job` is the caller's
    /// number for it.
    case create(TorrentCreateParams, job: Int)
    case createProgress(job: Int)
    case cancelCreate(job: Int)
}

/// The service's answer.
package enum TorrentServiceReply: Codable, Sendable {
    case done
    case failed(String)
    /// The session is not in the service: it was closed, or the service
    /// started again since.
    case noSession
    case session(Int)
    case number(Int)
    case status(TorrentStatus?)
    case peers([TorrentPeer])
    case trackers([TorrentTracker])
    /// One byte per piece, 1 for those the torrent has.
    case pieces(Data)
    case files([TorrentFile])
    case data(Data?)
    case alerts([TorrentAlert])
    case info(TorrentInfo)
    case text(String?)
    case fraction(Double)
}

package enum TorrentServiceCodec {
    package static func encode<T: Encodable>(_ value: T) -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(value)
    }

    package static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? PropertyListDecoder().decode(type, from: data)
    }
}

/// What the app and its torrent service say to each other: one encoded
/// request, one encoded reply.
@objc(FetchlyTorrentService)
public protocol TorrentServiceXPC {
    func call(_ request: Data, reply: @escaping (Data?) -> Void)
}
