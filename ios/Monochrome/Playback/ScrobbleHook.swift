import Foundation
import MonochromeCore
import Network
import Observation

@MainActor
@Observable
final class ScrobbleHook {
    static let shared = ScrobbleHook()

    @ObservationIgnored let core: Scrobbler
    private(set) var state: ScrobbleState
    @ObservationIgnored private var last: (String, Bool)?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var online = true

    private init() {
        let dir = URL.applicationSupportDirectory.appending(path: "core", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        core = Scrobbler(dataDir: dir.path, userAgent: "Monochrome-iOS/\(version)", storage: ScrobbleKeychain())
        state = core.state()
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let cameOnline = ok && !self.online
                self.online = ok
                if cameOnline { self.flush() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "st.monochrome.scrobble.path"))
    }

    func refresh() { state = core.state() }

    /// Sends anything waiting in the persistent Last.fm/ListenBrainz queue and resets retry backoff.
    func flush() {
        core.flush()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            self?.refresh()
        }
    }

    func update(_ item: QueueItem?, playing: Bool) {
        playback(item.map { MonochromeCore.Track($0.track) }, session: item?.id.uuidString ?? "", playing: playing)
    }

    func playback(_ track: MonochromeCore.Track?, session: String, playing: Bool) {
        guard let track else {
            if last != nil { core.playback(track: nil, session: "", playing: false) }
            last = nil
            return
        }
        if let last, last.0 == session, last.1 == playing { return }
        last = (session, playing)
        core.playback(track: track, session: session, playing: playing)
    }

    func liked(_ track: Track, _ liked: Bool) {
        core.love(track: MonochromeCore.Track(track), loved: liked)
    }
}

private final class ScrobbleKeychain: SecureStorage, @unchecked Sendable {
    func read(key: String) -> String? { Keychain.get(String.self, for: "scrobble." + key) }
    func write(key: String, value: String?) { Keychain.set(value, for: "scrobble." + key) }
}
