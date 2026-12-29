import SwiftUI

struct ProgressRing: View {
    let value: Double
    var color: Color = Mono.text
    var track: Color = Mono.line
    var lineWidth: CGFloat = 2

    var body: some View {
        ZStack {
            Circle().stroke(track, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.02, value))
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.2), value: value)
        }
    }
}

struct DownloadMark: View {
    let trackId: String
    var size: CGFloat = 12
    @Environment(DownloadStore.self) private var downloads
    @Environment(DesktopLibraryStore.self) private var desktop
    @Environment(\.accent) private var accent

    var body: some View {
        if let e = downloads.entry(trackId) {
            Group {
                switch e.state {
                case .done:
                    Image(systemName: "arrow.down.circle.fill").font(.system(size: size)).foregroundStyle(accent)
                case .running:
                    ProgressRing(value: downloads.progress[trackId] ?? 0, color: accent, lineWidth: 1.6).frame(width: size - 1, height: size - 1)
                case .queued:
                    Image(systemName: "arrow.down.circle").font(.system(size: size)).foregroundStyle(Mono.faint)
                case .failed:
                    Image(systemName: "exclamationmark.circle").font(.system(size: size)).foregroundStyle(Mono.error)
                }
            }
            .padding(.trailing, 5)
            .accessibilityLabel(label(e.state))
        } else if let local = desktop.downloadStatus(forTrackId: trackId) {
            Group {
                switch local {
                case .downloaded:
                    Image(systemName: "arrow.down.circle.fill").font(.system(size: size)).foregroundStyle(accent)
                case .downloading:
                    Image(systemName: "arrow.down.circle").font(.system(size: size)).foregroundStyle(Mono.faint)
                }
            }
            .padding(.trailing, 5)
            .accessibilityLabel(local == .downloaded ? String(localized: "Downloaded") : String(localized: "Downloading"))
        }
    }

    private func label(_ s: DownloadState) -> String {
        switch s {
        case .done: String(localized: "Downloaded")
        case .running: String(localized: "Downloading")
        case .queued: String(localized: "Waiting to download")
        case .failed: String(localized: "Download failed")
        }
    }
}

struct DownloadButton: View {
    let tracks: [Track]
    var size: CGFloat = 24
    var frame: CGFloat = 48
    var tint: Color?
    @Environment(DownloadStore.self) private var downloads
    @Environment(DesktopLibraryStore.self) private var desktop
    @Environment(Router.self) private var router
    @Environment(\.accent) private var accent
    @State private var confirm = false

    private struct Split {
        var catalog: [Track] = []
        var local: [Track] = []
        var count: Int { catalog.filter(\.playable).count + local.count }
    }

    private func split(_ tracks: [Track]) -> Split {
        var out = Split()
        for track in tracks {
            if desktop.isLocalFile(track) {
                if let actual = desktop.actualTrack(for: track) { out.local.append(actual) }
            } else {
                out.catalog.append(track)
            }
        }
        return out
    }

    private func combinedStatus(_ parts: Split) -> CollectionDownload {
        let catalogTracks = parts.catalog.filter(\.playable)
        let catalogStatus = downloads.status(catalogTracks)
        var localDone = 0
        var localDownloading = 0
        var localPending = 0
        for track in parts.local {
            switch desktop.downloadStatus[track.id] {
            case .some(.downloaded): localDone += 1
            case .some(.downloading): localDownloading += 1
            case .none: localPending += 1
            }
        }
        let total = catalogTracks.count + parts.local.count
        guard total > 0 else { return .none }
        let catalogDone: Int
        let catalogFraction: Double
        let catalogActive: Bool
        switch catalogStatus {
        case .none:
            catalogDone = 0; catalogFraction = 0; catalogActive = false
        case .partial(let n, _):
            catalogDone = n; catalogFraction = 0; catalogActive = false
        case .done:
            catalogDone = catalogTracks.count; catalogFraction = 0; catalogActive = false
        case .active(let f):
            catalogDone = 0; catalogFraction = f; catalogActive = true
        }
        let localActive = localDownloading > 0 || (desktop.isDownloadingCollection && localPending > 0)
        if catalogActive || localActive {
            let catalogPart = catalogActive ? catalogFraction * Double(catalogTracks.count) : Double(catalogDone)
            let fraction = (catalogPart + Double(localDone + localDownloading)) / Double(total)
            return .active(min(1, max(0, fraction)))
        }
        let done = catalogDone + localDone
        if done >= total { return .done }
        return done > 0 ? .partial(done, total) : .none
    }

    var body: some View {
        let parts = split(tracks)
        let status = combinedStatus(parts)
        let color = tint ?? accent
        if parts.count > 0 {
            Button {
                switch status {
                case .none, .partial:
                    if !parts.catalog.isEmpty { downloads.download(parts.catalog) }
                    let pendingLocal = parts.local.filter { desktop.downloadStatus[$0.id] == nil }
                    if !pendingLocal.isEmpty {
                        Task { await desktop.downloadCollection(pendingLocal) }
                    }
                    router.showToast(String(localized: "Downloading \(parts.count) songs"))
                case .active:
                    let unfinished = parts.catalog.contains {
                        let state = downloads.entry($0.id)?.state
                        return state == .queued || state == .running
                    }
                    if unfinished { downloads.cancelOrRemove(parts.catalog) }
                case .done:
                    confirm = true
                }
            } label: {
                ZStack {
                    switch status {
                    case .none:
                        Image(systemName: "arrow.down.circle").font(.system(size: size)).foregroundStyle(Mono.muted)
                    case .partial:
                        Image(systemName: "arrow.down.circle.dotted").font(.system(size: size)).foregroundStyle(Mono.muted)
                    case .active(let f):
                        ProgressRing(value: f, color: color, lineWidth: 2.2).frame(width: size - 2, height: size - 2)
                        RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: size * 0.3, height: size * 0.3)
                    case .done:
                        Image(systemName: "arrow.down.circle.fill").font(.system(size: size)).foregroundStyle(color)
                    }
                }
                .frame(width: frame, height: frame)
                .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(PressStyle(scale: 0.85))
            .accessibilityLabel(accessibility(status))
            .alert("Remove download?", isPresented: $confirm) {
                Button("Cancel", role: .cancel) {}
                if parts.catalog.contains(where: { downloads.isDownloaded($0.id) }) {
                    Button("Export to Files") { router.export = ExportRequest(ids: parts.catalog.filter { downloads.isDownloaded($0.id) }.map(\.id), folders: true) }
                }
                Button("Remove", role: .destructive) {
                    if !parts.catalog.isEmpty { downloads.remove(parts.catalog.map(\.id)) }
                    desktop.removeDownloads(trackIds: parts.local.map(\.id))
                    router.showToast(String(localized: "Download removed"))
                }
            } message: {
                Text("These songs won't be available offline anymore.")
            }
        }
    }

    private func accessibility(_ s: CollectionDownload) -> String {
        switch s {
        case .none: String(localized: "Download")
        case .partial(let n, let total): String(localized: "Download remaining, \(n) of \(total) downloaded")
        case .active(let f): String(localized: "Downloading, \(Int(f * 100)) percent. Tap to cancel")
        case .done: String(localized: "Downloaded")
        }
    }
}

struct OfflineBanner: View {
    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        if downloads.offline {
            HStack(spacing: 8) {
                Image(systemName: downloads.offlineMode ? "airplane" : "wifi.slash").font(.system(size: 12, weight: .semibold))
                Text(downloads.offlineMode ? "Offline mode · only downloads play" : "No connection · only downloads play").mono(.labelMedium)
            }
            .foregroundStyle(Mono.text)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .glassCapsule(fallback: Mono.elevated)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}
