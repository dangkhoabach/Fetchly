import AppKit
import FetchlyCore
import SwiftUI
import UniformTypeIdentifiers

/// The pieces a torrent has, as blocks: each as full as the share of its
/// pieces that are in.
struct PieceMap: View {
    let pieces: [Bool]

    var body: some View {
        BlockGrid(fill: .pieces(pieces, before: []), rows: 4, blockSize: InspectorGrid.block)
            .accessibilityElement()
            .accessibilityLabel(t("inspector.pieceMap"))
            .accessibilityValue(t("inspector.pieceMapValue", [
                "done": "\(pieces.lazy.filter { $0 }.count)", "total": "\(pieces.count)",
            ]))
    }
}

/// A torrent's files as folders that open and close, each with a box to
/// download it or not, its priority, how much is in, and Play once a media
/// file can open in a player.
struct TorrentFilesList: View {
    let id: Int64
    let details: TorrentDetails
    /// Where the files are; Play opens them there.
    let folder: String
    /// A finished torrent keeps what it has.
    let editable: Bool
    @State private var collapsed: Set<String> = []
    /// Sent and not yet reported back by the torrent.
    @State private var pending: [UInt8]?

    struct Row: Identifiable {
        let id: String
        let name: String
        let depth: Int
        let isFolder: Bool
        /// Its file, or every file in the folder.
        let indices: [Int]
    }

    private var priorities: [UInt8] { pending ?? details.files.map(\.priority) }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(Self.rows(details.files, collapsed: collapsed)) { row in
                rowView(row)
            }
        }
        .onChange(of: details.files.map(\.priority)) { _, reported in
            if reported == pending { pending = nil }
        }
    }

    /// The visible rows in torrent order, folders before what they hold.
    static func rows(_ files: [TorrentFile], collapsed: Set<String>) -> [Row] {
        var entries: [String: [(name: String, file: Int?)]] = [:]
        var inFolder: [String: [Int]] = [:]
        var folders: Set<String> = []
        for (index, file) in files.enumerated() where !file.isPad {
            let parts = file.path.split(separator: "/").map(String.init)
            var parent = ""
            for (depth, part) in parts.enumerated() {
                let path = parent.isEmpty ? part : parent + "/" + part
                if depth == parts.count - 1 {
                    entries[parent, default: []].append((part, index))
                } else {
                    inFolder[path, default: []].append(index)
                    if folders.insert(path).inserted { entries[parent, default: []].append((part, nil)) }
                }
                parent = path
            }
        }
        var rows: [Row] = []
        func walk(_ folder: String, depth: Int) {
            for entry in entries[folder] ?? [] {
                let path = folder.isEmpty ? entry.name : folder + "/" + entry.name
                if let file = entry.file {
                    rows.append(Row(id: path, name: entry.name, depth: depth, isFolder: false, indices: [file]))
                } else {
                    rows.append(Row(id: path, name: entry.name, depth: depth, isFolder: true, indices: inFolder[path] ?? []))
                    if !collapsed.contains(path) { walk(path, depth: depth + 1) }
                }
            }
        }
        walk("", depth: 0)
        return rows
    }

    private func wanted(_ row: Row) -> (all: Bool, none: Bool) {
        let chosen = row.indices.filter { priorities[$0] > 0 }.count
        return (chosen == row.indices.count, chosen == 0)
    }

    private func rowView(_ row: Row) -> some View {
        let state = wanted(row)
        let size = row.indices.reduce(Int64(0)) { $0 + details.files[$1].size }
        // How far along counts only what is wanted.
        let wantedIndices = row.indices.filter { priorities[$0] > 0 }
        let wantedSize = wantedIndices.reduce(Int64(0)) { $0 + details.files[$1].size }
        let done = wantedIndices.reduce(Int64(0)) { $0 + min(details.files[$1].done, details.files[$1].size) }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Color.clear.frame(width: CGFloat(row.depth) * 14, height: 1)
            if row.isFolder {
                Button {
                    if collapsed.remove(row.id) == nil { collapsed.insert(row.id) }
                } label: {
                    Image(systemName: collapsed.contains(row.id) ? "chevron.right" : "chevron.down")
                        .frame(width: 10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed.contains(row.id) ? t("inspector.expand") : t("inspector.collapse"))
            } else {
                Color.clear.frame(width: 10, height: 1)
            }
            Button {
                choose(row, wanted: !state.all)
            } label: {
                Image(systemName: state.all ? "checkmark.square.fill" : state.none ? "square" : "minus.square.fill")
                    .foregroundStyle(state.none ? Theme.tertiary : Theme.accent)
            }
            .buttonStyle(.plain)
            .disabled(!editable)
            .accessibilityLabel(row.name)
            .accessibilityValue(t(state.all ? "inspector.fileWanted" : state.none ? "inspector.fileSkipped" : "inspector.fileSome"))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.name).lineLimit(1).truncationMode(.middle).help(row.id)
                HStack(spacing: 6) {
                    Text(Figures.size(size))
                    if wantedSize > 0 {
                        Text("\(Int(Double(done) / Double(wantedSize) * 100))%")
                    }
                    if !row.isFolder, let index = row.indices.first, priorities[index] >= 7 {
                        Text(t("home.torrentPriorityHigh")).foregroundStyle(Theme.warning)
                    }
                }
                .foregroundStyle(Theme.tertiary)
                .monospacedDigit()
            }
            Spacer(minLength: 4)
            if !row.isFolder, let index = row.indices.first {
                if canPlay(index) {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: folder).appendingPathComponent(details.files[index].path))
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.plain)
                    .help(t("inspector.play"))
                    .accessibilityLabel(t("inspector.play"))
                }
                if editable, priorities[index] > 0 {
                    Menu {
                        Button(t("home.torrentPriorityNormal")) { setPriority(index, 4) }
                        Button(t("home.torrentPriorityHigh")) { setPriority(index, 7) }
                    } label: {
                        Image(systemName: "flag")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(t("home.torrentPriority"))
                    .accessibilityLabel(t("home.torrentPriority"))
                }
            }
        }
        .font(.caption)
    }

    /// A media file that is in, or far enough along to open in a player.
    private func canPlay(_ index: Int) -> Bool {
        let file = details.files[index]
        guard let type = UTType(filenameExtension: (file.path as NSString).pathExtension),
              type.conforms(to: .audiovisualContent)
        else { return false }
        return TorrentEngine.canPreview(file, pieces: details.pieces)
    }

    private func choose(_ row: Row, wanted: Bool) {
        var next = priorities
        for index in row.indices {
            next[index] = wanted ? (next[index] > 0 ? next[index] : 4) : 0
        }
        apply(next)
    }

    private func setPriority(_ index: Int, _ priority: UInt8) {
        var next = priorities
        next[index] = priority
        apply(next)
    }

    private func apply(_ next: [UInt8]) {
        guard next != priorities else { return }
        pending = next
        Task {
            do {
                try await AppServices.downloadManager.setTorrentFilePriorities(downloadId: id, next)
            } catch {
                pending = nil
                TorrentActions.showError(t("inspector.filesFailed"), error)
            }
        }
    }
}

/// The peers a torrent is connected to, the fastest first.
struct TorrentPeersList: View {
    let peers: [TorrentPeer]

    var body: some View {
        ForEach(peers.sorted { ($0.downloadRate, $0.uploadRate) > ($1.downloadRate, $1.uploadRate) }, id: \.address) { peer in
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: peer.address).font(.caption.monospaced()).textSelection(.enabled)
                    Spacer()
                    if peer.isEncrypted {
                        Image(systemName: "lock.fill").help(t("inspector.peerEncrypted"))
                            .accessibilityLabel(t("inspector.peerEncrypted"))
                    }
                    if peer.isIncoming {
                        Image(systemName: "arrow.down.left").help(t("inspector.peerIncoming"))
                            .accessibilityLabel(t("inspector.peerIncoming"))
                    }
                    if peer.usesUTP {
                        Text(verbatim: "µTP").help(t("inspector.peerUTP"))
                    }
                }
                HStack(spacing: 8) {
                    Text(verbatim: peer.client.isEmpty ? t("inspector.peerUnknown") : peer.client).lineLimit(1)
                    Spacer()
                    Text(verbatim: "↓ " + Figures.speed(Double(peer.downloadRate)))
                    Text(verbatim: "↑ " + Figures.speed(Double(peer.uploadRate)))
                    Text(peer.isSeed ? t("inspector.peerSeed") : "\(Int(peer.progress * 100))%")
                }
                .foregroundStyle(Theme.tertiary)
                .monospacedDigit()
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            Divider()
        }
    }
}

/// The trackers of a torrent, how each answered, and an editor.
struct TorrentTrackersList: View {
    let id: Int64
    let trackers: [TorrentTracker]
    @State private var editing = false

    var body: some View {
        if trackers.isEmpty {
            Text(t("inspector.noTrackers")).foregroundStyle(Theme.tertiary)
        }
        ForEach(trackers, id: \.url) { tracker in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: tracker.url).font(.caption).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                HStack(spacing: 8) {
                    Text(state(tracker.state)).foregroundStyle(tracker.state == .failed ? Theme.bad : Theme.tertiary)
                    if trackers.contains(where: { $0.tier != tracker.tier }) {
                        Text(t("inspector.trackerTier", ["tier": "\(tracker.tier + 1)"]))
                    }
                    if let seeds = tracker.seeds, let peers = tracker.peers {
                        Text(t("queue.peers", ["peers": "\(peers)", "seeds": "\(seeds)"]))
                    }
                    Spacer()
                    if let next = tracker.nextAnnounce {
                        Text(t("inspector.trackerNext", [
                            "time": Duration.seconds(next).formatted(
                                .units(allowed: [.hours, .minutes, .seconds], width: .narrow)
                                    .locale(Locale(identifier: LocalizationCenter.shared.locale.rawValue))
                            ),
                        ]))
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.tertiary)
                if let message = tracker.message {
                    Text(verbatim: message).font(.caption).foregroundStyle(Theme.tertiary).lineLimit(3)
                }
            }
            .accessibilityElement(children: .combine)
            Divider()
        }
        Button(t("inspector.editTrackers")) { editing = true }
            .sheet(isPresented: $editing) {
                TrackerEditor(id: id, text: TrackerList.text(trackers))
            }
    }

    private func state(_ state: TorrentTracker.State) -> String {
        switch state {
        case .idle: t("inspector.trackerIdle")
        case .working: t("inspector.trackerWorking")
        case .updating: t("inspector.trackerUpdating")
        case .failed: t("inspector.trackerFailed")
        }
    }
}

private struct TrackerEditor: View {
    let id: Int64
    @State var text: String
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("inspector.trackers")).font(.headline)
            Text(t("inspector.trackersHint")).font(.caption).foregroundStyle(Theme.tertiary)
            TextEditor(text: $text)
                .font(.body.monospaced())
                .frame(minWidth: 460, minHeight: 200)
                .accessibilityLabel(t("inspector.editTrackers"))
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(Theme.bad)
            }
            HStack {
                Spacer()
                Button(t("queue.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(t("inspector.save")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }

    private func save() {
        do {
            let trackers = try TrackerList.parse(text)
            Task { await AppServices.downloadManager.setTorrentTrackers(downloadId: id, trackers) }
            dismiss()
        } catch {
            problem = failureText("\(error)")
        }
    }
}

/// A torrent's own speed limits and when it stops seeding.
struct TorrentOptionsSheet: View {
    let id: Int64
    @Environment(\.dismiss) private var dismiss

    enum Limit: Hashable { case standard, none, custom }

    /// What the torrent had when the sheet opened.
    @State private var saved = TorrentLimits()
    @State private var downloadKB = 0
    @State private var uploadKB = 0
    @State private var ratioMode = Limit.standard
    @State private var ratio = 1.0
    @State private var timeMode = Limit.standard
    @State private var minutes = 60
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("torrentOptions.title")).font(.headline)
            Form {
                Section(t("torrentOptions.speed")) {
                    kilobytes(t("torrentOptions.download"), $downloadKB)
                    kilobytes(t("torrentOptions.upload"), $uploadKB)
                    Text(t("torrentOptions.speedHint")).font(.caption).foregroundStyle(Theme.tertiary)
                }
                Section(t("torrentOptions.seeding")) {
                    Picker(t("torrentOptions.ratio"), selection: $ratioMode) {
                        Text(t("torrentOptions.default")).tag(Limit.standard)
                        Text(t("torrentOptions.noLimit")).tag(Limit.none)
                        Text(t("torrentOptions.custom")).tag(Limit.custom)
                    }
                    if ratioMode == .custom {
                        TextField(t("torrentOptions.ratioValue"), value: $ratio, format: .number.precision(.fractionLength(0...2)))
                    }
                    Picker(t("torrentOptions.time"), selection: $timeMode) {
                        Text(t("torrentOptions.default")).tag(Limit.standard)
                        Text(t("torrentOptions.noLimit")).tag(Limit.none)
                        Text(t("torrentOptions.custom")).tag(Limit.custom)
                    }
                    if timeMode == .custom {
                        TextField(t("torrentOptions.minutes"), value: $minutes, format: .number)
                    }
                    Text(t("torrentOptions.seedingHint")).font(.caption).foregroundStyle(Theme.tertiary)
                }
            }
            .formStyle(.grouped)
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(Theme.bad)
            }
            HStack {
                Spacer()
                Button(t("queue.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(t("inspector.save")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 440)
        .onAppear(perform: load)
    }

    private func kilobytes(_ title: String, _ value: Binding<Int>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: value, format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                Text(verbatim: "KB/s").foregroundStyle(Theme.tertiary)
            }
        }
    }

    private func load() {
        let limits = (try? AppServices.downloadRepo.torrentState(id: id))?.limits ?? TorrentLimits()
        saved = limits
        downloadKB = LimitUnit.kilobytesPerSecond.count(limits.downloadLimit)
        uploadKB = LimitUnit.kilobytesPerSecond.count(limits.uploadLimit)
        (ratioMode, ratio) = switch limits.ratioLimit {
        case nil: (.standard, 1.0)
        case let value? where value < 0: (.none, 1.0)
        case let value?: (.custom, value)
        }
        (timeMode, minutes) = switch limits.seedingMinutes {
        case nil: (.standard, 60)
        case let value? where value < 0: (.none, 60)
        case let value?: (.custom, value)
        }
    }

    private func save() {
        let limits = TorrentLimits(
            downloadLimit: LimitUnit.kilobytesPerSecond.limit(downloadKB, was: saved.downloadLimit),
            uploadLimit: LimitUnit.kilobytesPerSecond.limit(uploadKB, was: saved.uploadLimit),
            ratioLimit: ratioMode == .standard ? nil : ratioMode == .none ? -1 : max(0, ratio),
            seedingMinutes: timeMode == .standard ? nil : timeMode == .none ? -1 : max(0, minutes)
        )
        Task {
            do {
                try await AppServices.downloadManager.setTorrentLimits(downloadId: id, limits)
                dismiss()
            } catch {
                problem = failureText("\(error)")
            }
        }
    }
}
