import OpenTuneCore
import SwiftUI
import UniformTypeIdentifiers

/**
 * Brings a playlist exported as CSV (Exportify for Spotify, TuneMyMusic,
 * Soundiiz…) over as a playlist on the phone: each song is looked up on
 * YouTube Music and the closest catalogue song kept. Lives outside the
 * screen so closing it doesn't stop the import.
 */
@MainActor
final class PlaylistImporter: ObservableObject {
    static let shared = PlaylistImporter()
    private static let parallel = 4

    struct Progress {
        var name: String
        var total: Int
        var done = 0
        var matched = 0
        var missed: [String] = []
        /** Songs whose lookup failed twice (no answer from YouTube Music), as opposed to not found. */
        var unreached: [String] = []
        var playlistId: String?
        var finished = false
        var error: String?
    }

    @Published private(set) var progress: Progress?
    private var task: Task<Void, Never>?

    var running: Bool { task != nil }

    func start(name: String, tracks: [ImportTrack], library: Library) {
        guard task == nil else { return }
        progress = Progress(name: name, total: tracks.count)
        task = Task {
            var found = [Song?](repeating: nil, count: tracks.count)
            var failed = 0
            await withTaskGroup(of: (Int, Result<Song?, Error>).self) { group in
                var next = 0
                func addNext() {
                    guard next < tracks.count else { return }
                    let i = next, track = tracks[i]
                    next += 1
                    group.addTask {
                        do { return (i, .success(try await PlaylistMatch.match(track))) } catch {
                            // One more try: a lookup that failed is often a moment's network trouble.
                            if Task.isCancelled { return (i, .failure(error)) }
                            do { return (i, .success(try await PlaylistMatch.match(track))) } catch { return (i, .failure(error)) }
                        }
                    }
                }
                for _ in 0..<Self.parallel { addNext() }
                while let (i, result) = await group.next() {
                    // Lookups cut short by Cancel weren't misses.
                    if Task.isCancelled { group.cancelAll(); continue }
                    let song = try? result.get()
                    if case .failure = result { failed += 1 }
                    found[i] = song
                    progress?.done += 1
                    let t = tracks[i]
                    let line = [t.artists.first, t.title].compactMap { $0 }.joined(separator: " – ")
                    if song != nil {
                        progress?.matched += 1
                    } else if case .failure = result {
                        progress?.unreached.append(line)
                    } else {
                        progress?.missed.append(line)
                    }
                    addNext()
                }
            }
            if Task.isCancelled {
                progress?.error = "Cancelled"
            } else if failed > 0 && progress?.matched == 0 {
                progress?.error = "Couldn't reach YouTube Music"
            } else if progress?.matched == 0 {
                // No empty playlist: the lists below say what wasn't found.
                progress?.error = "None of the songs were found on YouTube Music"
            } else {
                progress?.playlistId = library.createPlaylist(name, songs: found.compactMap { $0 })
                await library.syncCloudNow()
            }
            progress?.finished = true
            task = nil
        }
    }

    func cancel() { task?.cancel() }

    func dismiss() { if task == nil { progress = nil } }
}

struct ImportView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var importer = PlaylistImporter.shared
    let library: Library
    /** Opens the finished playlist in Library. */
    let open: (String) -> Void
    @State private var picking = false
    @State private var problem: String?
    @State private var spotifyLink = ""
    @State private var loadingLink = false
    @State private var linkNote: String?

    var body: some View {
        NavigationStack {
            Group {
                if let p = importer.progress { progressView(p) } else { start }
            }
            .navigationTitle("Import a Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Close") { dismiss() } } }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
            switch result {
            case let .success(url): read(url)
            case let .failure(error): problem = error.localizedDescription
            }
        }
        .alert("Couldn't import", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    private var start: some View {
        List {
            Section {
                Text("Paste a public Spotify playlist link (up to 100 tracks) or import a CSV export. Each song is matched on YouTube Music and saved as a permanent, editable OpenMusic playlist.")
                    .font(.subheadline).foregroundStyle(Theme.subtle)
            }
            Section("Import Spotify Playlist by Link") {
                TextField("https://open.spotify.com/playlist/…", text: $spotifyLink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    importFromSpotifyLink()
                } label: {
                    if loadingLink {
                        HStack { ProgressView(); Text("Reading Spotify playlist…") }
                    } else {
                        Label("Import from Link", systemImage: "link")
                    }
                }
                .disabled(loadingLink || spotifyLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let linkNote {
                    Text(linkNote).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Or Export as CSV (100+ tracks or private)") {
                Link(destination: URL(string: "https://exportify.app")!) {
                    Label("Open Exportify", systemImage: "safari")
                }
                Text("Sign in with Spotify there and tap Export next to a playlist, then choose the CSV file below.")
                    .font(.footnote).foregroundStyle(Theme.subtle)
                Button { picking = true } label: { Label("Choose CSV file", systemImage: "doc.text") }
            }
        }
    }

    private func importFromSpotifyLink() {
        let input = spotifyLink
        loadingLink = true
        linkNote = nil
        Task {
            do {
                let parsed = try await SpotifyLinkParser.fetchPublicPlaylist(input)
                if parsed.hasMoreThan100 {
                    linkNote = "Spotify link preview supports up to 100 tracks (\(parsed.totalCount) total). Use CSV Import for the full playlist."
                }
                loadingLink = false
                importer.start(name: parsed.name, tracks: parsed.tracks, library: library)
            } catch {
                loadingLink = false
                problem = error.localizedDescription
            }
        }
    }

    private func progressView(_ p: PlaylistImporter.Progress) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(p.name).font(.headline)
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                    Text(status(p)).font(.subheadline).foregroundStyle(Theme.subtle)
                }
                .padding(.vertical, 4)
                if !p.finished {
                    Button("Cancel", role: .destructive) { importer.cancel() }
                } else {
                    if let id = p.playlistId {
                        Button { dismiss(); open(id) } label: { Label("Open playlist", systemImage: "music.note.list") }
                    }
                    Button("Import another") { importer.dismiss() }
                }
            }
            if !p.unreached.isEmpty {
                Section("Couldn't look up: YouTube Music didn't answer (\(p.unreached.count))") {
                    ForEach(Array(p.unreached.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.subheadline).foregroundStyle(Theme.subtle)
                    }
                }
            }
            if !p.missed.isEmpty {
                Section("Not found on YouTube Music (\(p.missed.count))") {
                    ForEach(Array(p.missed.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.subheadline).foregroundStyle(Theme.subtle)
                    }
                }
            }
        }
    }

    private func status(_ p: PlaylistImporter.Progress) -> String {
        if let error = p.error { return "\(error). Nothing was saved." }
        if p.finished { return "Saved \(p.matched) of \(p.total) songs." }
        return "Finding songs: \(p.done) of \(p.total), \(p.matched) found"
    }

    private func read(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { problem = "The file couldn't be read."; return }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let tracks = PlaylistCsv.parse(text)
        guard !tracks.isEmpty else {
            problem = "No songs found. The file needs a header row with track name and artist columns."
            return
        }
        // Exportify names files like "liked_songs.csv".
        let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
        importer.start(name: name, tracks: tracks, library: library)
    }
}
