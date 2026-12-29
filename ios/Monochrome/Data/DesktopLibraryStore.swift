import Foundation
import Observation
import UIKit

struct DesktopLibraryPayload: Codable, Sendable {
    struct TrackItem: Codable, Sendable {
        var id: String
        var localPath: String?
        var title: String
        var artists: [String]
        var album: String
        var albumArtist: String
        var albumId: String
        var trackNumber: Int
        var discNumber: Int
        var durationMs: Int64
        var format: String
        var lossless: Bool
        var releaseDate: String?
        var isrc: String?
        var streamUrl: String
        var coverUrl: String?
    }

    struct AlbumItem: Codable, Sendable {
        var id: String
        var title: String
        var artist: String
        var releaseDate: String?
        var trackIds: [String]
        var coverUrl: String?
    }

    var version: Int
    var name: String
    var generatedAt: Int64
    var tracks: [TrackItem]
    var albums: [AlbumItem]
}

typealias DesktopStreamSource = (url: URL, format: String, lossless: Bool)

/// Must match the desktop sync server's `fnv1a_hex` of the folder-relative path.
private func desktopTrackId(forLocalPath path: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in path.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    return "desktop-" + String(format: "%016llx", hash)
}

final class DesktopStreams: @unchecked Sendable {
    static let shared = DesktopStreams()

    private struct Entry {
        let url: URL
        let format: String
        let lossless: Bool
    }

    private let lock = NSLock()
    private var remote: [String: Entry] = [:]
    private var local: [String: Entry] = [:]
    /// Maps playlist local-file IDs (`local-<path>`, lowercased) to desktop track IDs.
    private var aliases: [String: String] = [:]

    private func resolvedId(_ trackId: String) -> String {
        if local[trackId] != nil || remote[trackId] != nil { return trackId }
        if let mapped = aliases[trackId.lowercased()] { return mapped }
        guard trackId.lowercased().hasPrefix("local-") else { return trackId }
        return desktopTrackId(forLocalPath: String(trackId.dropFirst("local-".count)))
    }

    private static func entry(_ source: DesktopStreamSource) -> Entry {
        Entry(url: source.url, format: source.format, lossless: source.lossless)
    }

    func replace(remote nextRemote: [String: DesktopStreamSource], local nextLocal: [String: DesktopStreamSource], aliases nextAliases: [String: String] = [:]) {
        lock.lock()
        defer { lock.unlock() }
        remote = nextRemote.mapValues(Self.entry)
        local = nextLocal.mapValues(Self.entry)
        aliases = nextAliases
    }

    func setLocal(trackId: String, url: URL, format: String, lossless: Bool) {
        lock.lock()
        defer { lock.unlock() }
        local[trackId] = Entry(url: url, format: format, lossless: lossless)
    }

    func removeLocal(trackId: String) {
        lock.lock()
        defer { lock.unlock() }
        local[trackId] = nil
    }

    func clearLocal() {
        lock.lock()
        defer { lock.unlock() }
        local.removeAll()
    }

    func clear() {
        lock.lock()
        remote.removeAll()
        local.removeAll()
        aliases.removeAll()
        lock.unlock()
    }

    func isDesktop(_ trackId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let id = resolvedId(trackId)
        return local[id] != nil || remote[id] != nil
    }

    func isLocal(_ trackId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return local[resolvedId(trackId)] != nil
    }

    func streamInfo(trackId: String, quality: StreamQuality) -> StreamInfo? {
        lock.lock()
        defer { lock.unlock() }
        let id = resolvedId(trackId)
        guard let entry = local[id] ?? remote[id] else { return nil }
        return StreamInfo(
            url: entry.url,
            format: entry.format,
            source: "Local Files",
            lossless: entry.lossless,
            bitrate: nil,
            quality: quality,
            excluded: 0,
            choice: nil,
            resolvedAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }
}

/// Maps desktop cover URLs to locally cached image files so `ImagePipeline` can
/// keep showing local-file artwork when the desktop (or network) is unreachable.
final class DesktopCoverCache: @unchecked Sendable {
    static let shared = DesktopCoverCache()

    private let lock = NSLock()
    private var files: [String: String] = [:]

    func path(for url: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return files[url]
    }

    func replace(with next: [String: String]) {
        lock.lock()
        files = next
        lock.unlock()
    }

    func set(_ url: String, to path: String) {
        lock.lock()
        files[url] = path
        lock.unlock()
    }

    func clear() {
        lock.lock()
        files.removeAll()
        lock.unlock()
    }
}

enum DesktopLibraryError: LocalizedError {
    case badAddress
    case missingCode
    case unauthorized
    case notReady
    case server(Int)
    case downloadFailed

    var errorDescription: String? {
        switch self {
        case .badAddress:
            String(localized: "Enter a valid desktop address, like http://192.168.1.20:48321")
        case .missingCode:
            String(localized: "Enter the pairing code shown in Monochrome Desktop.")
        case .unauthorized:
            String(localized: "Pairing code is incorrect. Check Monochrome Desktop → Library → Local Files.")
        case .notReady:
            String(localized: "Monochrome Desktop is still scanning the shared folder. Try again in a moment.")
        case .server(let code):
            String(localized: "Desktop returned an error (\(code)).")
        case .downloadFailed:
            String(localized: "Couldn't download this track from Monochrome Desktop.")
        }
    }
}

enum DesktopDownloadStatus: Equatable {
    case downloading
    case downloaded
}

@MainActor
@Observable
final class DesktopLibraryStore {
    private(set) var configured = false
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var name = ""
    private(set) var tracks: [Track] = []
    private(set) var albums: [Album] = []
    private(set) var albumTracks: [String: [Track]] = [:]
    private(set) var error: String?
    private(set) var lastAddress = ""
    private(set) var lastToken = ""
    private(set) var downloadStatus: [String: DesktopDownloadStatus] = [:]
    private(set) var tracksById: [String: Track] = [:]
    /// Desktop tracks keyed by lowercased `local-<relative path>`, the id used in playlists.
    private(set) var tracksByLocalId: [String: Track] = [:]
    /// Portable playlist ID (`local-<relative path>`) for each desktop track ID.
    private(set) var portableIdsByTrackId: [String: String] = [:]
    private var collectionDownloads = 0

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var baseURL: URL?
    @ObservationIgnored private var token = ""
    @ObservationIgnored private var formats: [String: (format: String, lossless: Bool)] = [:]
    @ObservationIgnored private var remoteStreams: [String: DesktopStreamSource] = [:]
    @ObservationIgnored private var streamAliases: [String: String] = [:]
    @ObservationIgnored private var coverTask: Task<Void, Never>?
    private let urlKey = "desktopLibraryURL"
    private let tokenKey = "desktopLibraryToken"

    init() {
        let savedURL = defaults.string(forKey: urlKey) ?? ""
        let savedToken = defaults.string(forKey: tokenKey) ?? ""
        lastAddress = savedURL
        lastToken = savedToken
        guard let url = Self.normalize(savedURL), !savedToken.isEmpty else { return }
        baseURL = url
        token = savedToken
        configured = true
        if let payload = Self.readCache() {
            apply(payload, base: url, token: savedToken, persist: false)
        }
    }

    var downloadedCount: Int {
        downloadStatus.values.filter { $0 == .downloaded }.count
    }

    /// True while a Download All / Download Rest / album download batch is running.
    var isDownloadingCollection: Bool {
        collectionDownloads > 0
    }

    func isDownloaded(_ trackId: String) -> Bool {
        downloadStatus[trackId] == .downloaded
    }

    func isDownloading(_ trackId: String) -> Bool {
        downloadStatus[trackId] == .downloading
    }

    // MARK: Shared local files in playlists

    /// True for tracks that come from the shared desktop folder, including
    /// playlist entries that reference a local file by its `local-<path>` id.
    func isLocalFile(_ track: Track) -> Bool {
        track.id.lowercased().hasPrefix("local-") || tracksById[track.id] != nil
    }

    /// The phone's shared-desktop track for a playlist entry or desktop track id.
    func desktopTrack(for id: String) -> Track? {
        if let track = tracksById[id] { return track }
        guard id.lowercased().hasPrefix("local-") else { return nil }
        if let track = tracksByLocalId[id.lowercased()] { return track }
        // Cached libraries from older desktop builds lack localPath; the desktop
        // sync server derives its track ids from the same FNV-1a hash of the path.
        let path = String(id.dropFirst("local-".count))
        return tracksById[desktopTrackId(forLocalPath: path)]
    }

    func actualTrack(for track: Track) -> Track? {
        desktopTrack(for: track.id)
    }

    /// Re-attaches live metadata, artwork and availability from the phone's copy
    /// while keeping the playlist's `local-<path>` id so playlist edits still match.
    func hydrate(_ track: Track) -> Track {
        if track.id.lowercased().hasPrefix("local-"), let match = desktopTrack(for: track.id) {
            var copy = match
            copy.id = track.id
            return copy
        }
        return tracksById[track.id] ?? track
    }

    func hydratedTracks(_ tracks: [Track]) -> [Track] {
        tracks.map { hydrate($0) }
    }

    /// Portable `local-<path>` form stored in playlists and synced to desktop.
    func playlistTrack(from track: Track) -> Track? {
        let localId: String
        if track.id.lowercased().hasPrefix("local-") {
            localId = track.id
        } else if let mapped = portableIdsByTrackId[track.id] {
            localId = mapped
        } else {
            return nil
        }
        var copy = track
        copy.id = localId
        copy.artwork = nil
        copy.albumId = nil
        copy.isrc = nil
        copy.releaseDate = nil
        copy.explicit = false
        copy.playable = true
        return copy
    }

    func playlistTracks(from tracks: [Track]) -> [Track] {
        tracks.compactMap { playlistTrack(from: $0) }
    }

    /// Artwork for a playlist cover, filling in covers for local-file entries.
    func playlistImages(_ playlist: UserPlaylist) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for saved in playlist.tracks {
            let track = hydrate(saved.track)
            if let art = track.artwork, !art.isEmpty, seen.insert(art).inserted {
                out.append(art)
                if out.count == 4 { break }
            }
        }
        return out.isEmpty ? playlist.images : out
    }

    func playlistCover(_ playlist: UserPlaylist) -> String? {
        playlist.cover ?? playlistImages(playlist).first
    }

    // MARK: Local-file downloads for playlist tracks

    func downloadStatus(for track: Track) -> DesktopDownloadStatus? {
        guard let actual = actualTrack(for: track) else { return nil }
        return downloadStatus[actual.id]
    }

    func downloadStatus(forTrackId trackId: String) -> DesktopDownloadStatus? {
        if let status = downloadStatus[trackId] { return status }
        guard let actual = desktopTrack(for: trackId) else { return nil }
        return downloadStatus[actual.id]
    }

    func downloadLocal(_ track: Track) async {
        guard let actual = actualTrack(for: track) else { return }
        await download(track: actual)
    }

    func removeLocalDownload(_ track: Track) {
        guard let actual = actualTrack(for: track) else { return }
        removeDownload(trackId: actual.id)
    }

    func removeDownloads(trackIds: [String]) {
        for id in Set(trackIds) { removeDownload(trackId: id) }
    }

    static func normalize(_ input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://\(text)" }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else { return nil }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = trimmedPath.isEmpty ? "" : "/\(trimmedPath)"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func endpoint(base: URL, path: String, token: String?) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let joined = [prefix, suffix].filter { !$0.isEmpty }.joined(separator: "/")
        components.path = "/\(joined)"
        if let token { components.queryItems = [URLQueryItem(name: "token", value: token)] }
        return components.url
    }

    private static func cacheURL() -> URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("desktop-library.json")
    }

    private static func downloadsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("DesktopDownloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = directory
            try? mutable.setResourceValues(values)
        }
        return directory
    }

    private static func downloadURL(trackId: String, format: String) -> URL {
        let safeFormat = format.lowercased().filter { $0.isLetter || $0.isNumber }
        return downloadsDirectory().appendingPathComponent("\(trackId).\(safeFormat.isEmpty ? "audio" : safeFormat)")
    }

    private static func coversDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DesktopCovers", isDirectory: true)
    }

    private static func ensureCoversDirectory() -> URL {
        let directory = coversDirectory()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = directory
            try? mutable.setResourceValues(values)
        }
        return directory
    }

    private static func coverFileURL(forPath path: String) -> URL {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return coversDirectory().appendingPathComponent(String(format: "cover-%016llx.img", hash))
    }

    private static func readCache() -> DesktopLibraryPayload? {
        guard let data = try? Data(contentsOf: cacheURL()) else { return nil }
        return try? JSONDecoder().decode(DesktopLibraryPayload.self, from: data)
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        if error is URLError {
            return String(localized: "Couldn't reach Monochrome Desktop. Make sure it's open on the same Wi-Fi network and sharing is on.")
        }
        if error is DecodingError {
            return String(localized: "Monochrome Desktop sent an unexpected response. Make sure both apps are up to date.")
        }
        return error.localizedDescription
    }

    func connect(address: String, code: String) async -> Bool {
        guard let base = Self.normalize(address) else {
            error = DesktopLibraryError.badAddress.localizedDescription
            return false
        }
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmedCode.isEmpty else {
            error = DesktopLibraryError.missingCode.localizedDescription
            return false
        }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let data = try await fetch(base: base, token: trimmedCode)
            let payload = try JSONDecoder().decode(DesktopLibraryPayload.self, from: data)
            let displayAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
            baseURL = base
            token = trimmedCode
            configured = true
            lastAddress = displayAddress
            lastToken = trimmedCode
            defaults.set(displayAddress, forKey: urlKey)
            defaults.set(trimmedCode, forKey: tokenKey)
            apply(payload, base: base, token: trimmedCode, persist: true, raw: data)
            return true
        } catch {
            self.error = Self.message(for: error)
            return false
        }
    }

    func refresh() async {
        guard configured, let base = baseURL, !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let data = try await fetch(base: base, token: token)
            let payload = try JSONDecoder().decode(DesktopLibraryPayload.self, from: data)
            apply(payload, base: base, token: token, persist: true, raw: data)
        } catch {
            self.error = Self.message(for: error)
            loaded = true
        }
    }

    func refreshIfConfigured() async {
        guard configured else { return }
        await refresh()
    }

    func disconnect() {
        removeAllDownloads()
        coverTask?.cancel()
        coverTask = nil
        DesktopCoverCache.shared.clear()
        try? FileManager.default.removeItem(at: Self.coversDirectory())
        defaults.removeObject(forKey: urlKey)
        defaults.removeObject(forKey: tokenKey)
        configured = false
        baseURL = nil
        token = ""
        name = ""
        tracks = []
        albums = []
        albumTracks = [:]
        loaded = false
        error = nil
        lastAddress = ""
        lastToken = ""
        formats = [:]
        remoteStreams = [:]
        streamAliases = [:]
        downloadStatus = [:]
        tracksById = [:]
        tracksByLocalId = [:]
        portableIdsByTrackId = [:]
        DesktopStreams.shared.clear()
        try? FileManager.default.removeItem(at: Self.cacheURL())
    }

    func download(track: Track) async {
        guard configured, let base = baseURL, !token.isEmpty else { return }
        if isDownloaded(track.id) || isDownloading(track.id) { return }
        guard let source = formats[track.id],
              let url = Self.endpoint(base: base, path: "api/stream/\(track.id)", token: token) else { return }
        downloadStatus[track.id] = .downloading
        let destination = Self.downloadURL(trackId: track.id, format: source.format)
        do {
            let (temporary, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw DesktopLibraryError.downloadFailed
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            guard configured else {
                try? FileManager.default.removeItem(at: destination)
                downloadStatus[track.id] = nil
                return
            }
            DesktopStreams.shared.setLocal(trackId: track.id, url: destination, format: source.format, lossless: source.lossless)
            downloadStatus[track.id] = .downloaded
            if error == DesktopLibraryError.downloadFailed.localizedDescription { error = nil }
        } catch {
            downloadStatus[track.id] = nil
            self.error = Self.message(for: error)
        }
    }

    /// Downloads every track that isn't already downloaded or currently downloading.
    /// Used for both albums and the "Download All" / "Download Rest" library action.
    /// Runs up to three transfers at a time and keeps the screen awake until the batch ends.
    func downloadCollection(_ tracks: [Track], limit: Int = 3) async {
        let queue = tracks.filter { !isDownloaded($0.id) && !isDownloading($0.id) }
        guard !queue.isEmpty else { return }
        collectionDownloads += 1
        if collectionDownloads == 1 {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        defer {
            collectionDownloads -= 1
            if collectionDownloads == 0 {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        await withTaskGroup(of: Void.self) { group in
            var iterator = queue.makeIterator()
            var running = 0
            let width = max(1, limit)
            while running < width, let track = iterator.next() {
                group.addTask { [weak self] in
                    _ = await self?.download(track: track)
                }
                running += 1
            }
            while await group.next() != nil {
                if let track = iterator.next() {
                    group.addTask { [weak self] in
                        _ = await self?.download(track: track)
                    }
                }
            }
        }
    }

    func downloadAlbum(_ tracks: [Track]) async {
        await downloadCollection(tracks)
    }

    func downloadLibrary(_ tracks: [Track]) async {
        await downloadCollection(tracks)
    }

    func removeDownload(trackId: String) {
        guard let source = formats[trackId] else { return }
        let file = Self.downloadURL(trackId: trackId, format: source.format)
        try? FileManager.default.removeItem(at: file)
        DesktopStreams.shared.removeLocal(trackId: trackId)
        downloadStatus[trackId] = nil
    }

    func removeAllDownloads() {
        let directory = Self.downloadsDirectory()
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        DesktopStreams.shared.clearLocal()
        downloadStatus = [:]
    }

    private func fetch(base: URL, token: String) async throws -> Data {
        guard let url = Self.endpoint(base: base, path: "api/library", token: nil) else {
            throw DesktopLibraryError.badAddress
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
        request.setValue(token, forHTTPHeaderField: "X-Monochrome-Token")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw DesktopLibraryError.unauthorized
        case 503: throw DesktopLibraryError.notReady
        default: throw DesktopLibraryError.server(http.statusCode)
        }
    }

    private func apply(_ payload: DesktopLibraryPayload, base: URL, token: String, persist: Bool, raw: Data? = nil) {
        let covers = coverPlan(payload, base: base, token: token)
        DesktopCoverCache.shared.replace(with: covers.mapping)
        coverTask?.cancel()
        if persist, !covers.pending.isEmpty {
            coverTask = Task { [weak self] in
                await self?.downloadCovers(covers.pending)
            }
        }
        var albumCover: [String: String] = [:]
        for album in payload.albums {
            if let coverPath = album.coverUrl, let url = Self.endpoint(base: base, path: coverPath, token: token) {
                albumCover[album.id] = url.absoluteString
            }
        }

        var nextFormats: [String: (format: String, lossless: Bool)] = [:]
        var streams: [String: DesktopStreamSource] = [:]
        var mappedTracks: [Track] = []
        var nextById: [String: Track] = [:]
        var nextByLocalId: [String: Track] = [:]
        var nextPortable: [String: String] = [:]
        var nextAliases: [String: String] = [:]
        for item in payload.tracks {
            guard let streamURL = Self.endpoint(base: base, path: item.streamUrl, token: token) else { continue }
            let artists = (item.artists.isEmpty ? [String(localized: "Unknown artist")] : item.artists)
                .map { ArtistRef(id: "", name: $0) }
            let artwork: String? = {
                if let coverPath = item.coverUrl, let url = Self.endpoint(base: base, path: coverPath, token: token) {
                    return url.absoluteString
                }
                return albumCover[item.albumId]
            }()
            let track = Track(
                id: item.id,
                title: item.title,
                artists: artists,
                albumId: item.albumId,
                albumTitle: item.album,
                artwork: artwork,
                durationMs: item.durationMs,
                explicit: false,
                trackNumber: item.trackNumber > 0 ? item.trackNumber : nil,
                discNumber: item.discNumber > 0 ? item.discNumber : nil,
                playable: true,
                isrc: item.isrc,
                releaseDate: item.releaseDate
            )
            mappedTracks.append(track)
            nextById[item.id] = track
            if let path = item.localPath, !path.isEmpty {
                let portableId = "local-\(path)"
                let key = portableId.lowercased()
                nextPortable[item.id] = portableId
                nextByLocalId[key] = track
                nextAliases[key] = item.id
            }
            streams[item.id] = (url: streamURL, format: item.format, lossless: item.lossless)
            nextFormats[item.id] = (format: item.format, lossless: item.lossless)
        }

        let byId = Dictionary(mappedTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var mappedAlbums: [Album] = []
        var mappedAlbumTracks: [String: [Track]] = [:]
        for album in payload.albums {
            let list = album.trackIds.compactMap { byId[$0] }
            guard !list.isEmpty else { continue }
            let artist = album.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            mappedAlbums.append(Album(
                id: album.id,
                title: album.title,
                artists: [ArtistRef(id: "", name: artist.isEmpty ? String(localized: "Unknown artist") : artist)],
                artwork: albumCover[album.id],
                releaseDate: album.releaseDate,
                type: "ALBUM",
                explicit: false,
                label: nil,
                trackCount: list.count
            ))
            mappedAlbumTracks[album.id] = list
        }

        formats = nextFormats
        remoteStreams = streams
        streamAliases = nextAliases
        tracksById = nextById
        tracksByLocalId = nextByLocalId
        portableIdsByTrackId = nextPortable
        name = payload.name
        tracks = mappedTracks
        albums = mappedAlbums
        albumTracks = mappedAlbumTracks
        loaded = true
        refreshDownloads()
        if persist, let raw {
            try? raw.write(to: Self.cacheURL(), options: .atomic)
        }
    }

    /// Registers already-cached cover files for the URLs in this payload and lists
    /// the missing ones that should be fetched while the desktop is reachable.
    private func coverPlan(_ payload: DesktopLibraryPayload, base: URL, token: String) -> (mapping: [String: String], pending: [(remote: URL, local: URL)]) {
        var paths = Set<String>()
        for album in payload.albums {
            if let path = album.coverUrl, !path.isEmpty { paths.insert(path) }
        }
        for item in payload.tracks {
            if let path = item.coverUrl, !path.isEmpty { paths.insert(path) }
        }
        var mapping: [String: String] = [:]
        var pending: [(remote: URL, local: URL)] = []
        for path in paths {
            guard let remote = Self.endpoint(base: base, path: path, token: token) else { continue }
            let local = Self.coverFileURL(forPath: path)
            if FileManager.default.fileExists(atPath: local.path) {
                mapping[remote.absoluteString] = local.path
            } else {
                pending.append((remote, local))
            }
        }
        return (mapping, pending)
    }

    private func downloadCovers(_ items: [(remote: URL, local: URL)]) async {
        for item in items {
            if Task.isCancelled || !configured { return }
            if FileManager.default.fileExists(atPath: item.local.path) {
                DesktopCoverCache.shared.set(item.remote.absoluteString, to: item.local.path)
                continue
            }
            var request = URLRequest(url: item.remote, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
            request.setValue(token, forHTTPHeaderField: "X-Monochrome-Token")
            do {
                let (temporary, response) = try await URLSession.shared.download(for: request)
                guard !Task.isCancelled, configured else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { continue }
                _ = Self.ensureCoversDirectory()
                let local = item.local
                try? FileManager.default.removeItem(at: local)
                try FileManager.default.moveItem(at: temporary, to: local)
                DesktopCoverCache.shared.set(item.remote.absoluteString, to: local.path)
            } catch {
                if Task.isCancelled || !configured { return }
                // Desktop unreachable or cover missing; retry on the next successful refresh.
                return
            }
        }
    }

    private func refreshDownloads() {
        var nextStatus: [String: DesktopDownloadStatus] = [:]
        var local: [String: DesktopStreamSource] = [:]
        for track in tracks {
            guard let source = formats[track.id] else { continue }
            let file = Self.downloadURL(trackId: track.id, format: source.format)
            if FileManager.default.fileExists(atPath: file.path) {
                nextStatus[track.id] = .downloaded
                local[track.id] = (url: file, format: source.format, lossless: source.lossless)
            }
        }
        for (trackId, status) in downloadStatus where status == .downloading {
            nextStatus[trackId] = .downloading
        }
        downloadStatus = nextStatus
        DesktopStreams.shared.replace(remote: remoteStreams, local: local, aliases: streamAliases)
    }
}
