import SwiftUI

struct DesktopLibraryPage: View {
    @Environment(DesktopLibraryStore.self) private var desktop
    @Environment(PlayerEngine.self) private var player
    @State private var address = ""
    @State private var code = ""
    @State private var selectedAlbum: Album?
    @State private var connecting = false
    @State private var confirmRemoveDownloads = false

    var body: some View {
        Group {
            if desktop.configured {
                connected
            } else {
                connectForm
            }
        }
        .task {
            if address.isEmpty { address = desktop.lastAddress }
            if code.isEmpty { code = desktop.lastToken }
            await desktop.refreshIfConfigured()
        }
    }

    private var connectForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Mono.text)
                        .frame(width: 44, height: 44)
                        .background(Mono.elevated, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local Files").mono(.titleLarge).foregroundStyle(Mono.text)
                        Text("Sync from Monochrome Desktop").mono(.bodySmall).foregroundStyle(Mono.muted)
                    }
                }
                Text("On your PC, open Monochrome Desktop → Library → Local Files and look under “Sync with Monochrome for iPhone”. Enter the address and pairing code below on the same Wi-Fi network.")
                    .mono(.bodyMedium)
                    .foregroundStyle(Mono.muted)
                    .fixedSize(horizontal: false, vertical: true)
                EditorField(label: String(localized: "Desktop address"), text: $address, keyboard: .URL)
                EditorField(label: String(localized: "Pairing code"), text: $code, keyboard: .URL)
                if let error = desktop.error {
                    Text(error)
                        .mono(.bodySmall)
                        .foregroundStyle(Mono.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button {
                        connect()
                    } label: {
                        HStack(spacing: 6) {
                            if connecting || desktop.loading {
                                ProgressView().controlSize(.small).tint(Mono.onText)
                            }
                            Text(connecting ? String(localized: "Connecting…") : String(localized: "Connect"))
                                .mono(.labelLarge)
                        }
                        .foregroundStyle(Mono.onText)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 11)
                        .background(Mono.text, in: Capsule())
                    }
                    .buttonStyle(PressStyle())
                    .disabled(connecting || desktop.loading)
                }
            }
            .padding(20)
        }
    }

    private var connected: some View {
        let totalMs = desktop.tracks.reduce(Int64(0)) { $0 + $1.durationMs }
        let allTracks = desktop.tracks
        let hasDownloaded = allTracks.contains { desktop.isDownloaded($0.id) }
        let allDownloaded = !allTracks.isEmpty && allTracks.allSatisfy { desktop.isDownloaded($0.id) }
        let libraryDownloading = desktop.isDownloadingCollection
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(desktop.name.isEmpty ? String(localized: "Monochrome Desktop") : desktop.name)
                            .mono(.titleLarge)
                            .foregroundStyle(Mono.text)
                        Text(summary(totalMs))
                            .mono(.bodySmall)
                            .foregroundStyle(Mono.muted)
                    }
                    Spacer(minLength: 8)
                    if desktop.loading {
                        ProgressView().controlSize(.small).tint(Mono.muted)
                    }
                    if desktop.downloadedCount > 0 && !libraryDownloading {
                        Button {
                            confirmRemoveDownloads = true
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Mono.muted)
                                .frame(width: 38, height: 38)
                                .background(Mono.elevated, in: Circle())
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityLabel("Remove downloads")
                    }
                    Button {
                        Task { await desktop.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Mono.text)
                            .frame(width: 38, height: 38)
                            .background(Mono.elevated, in: Circle())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("Refresh local files")
                    Button {
                        desktop.disconnect()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Mono.muted)
                            .frame(width: 38, height: 38)
                            .background(Mono.elevated, in: Circle())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("Disconnect desktop")
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 8)

                if let error = desktop.error {
                    Text(error)
                        .mono(.bodySmall)
                        .foregroundStyle(Mono.error)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if desktop.tracks.isEmpty {
                    if desktop.loading {
                        LoadingState()
                    } else {
                        MessageState(
                            icon: "desktopcomputer",
                            title: String(localized: "No local files yet"),
                            message: String(localized: "Tap refresh to sync your shared folder from Monochrome Desktop.")
                        )
                        .padding(.top, 24)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            PillButton(title: String(localized: "Shuffle"), icon: "shuffle") {
                                player.play(desktop.tracks, shuffle: true, from: String(localized: "Local Files"))
                            }
                            PillButton(title: String(localized: "Play"), icon: "play.fill", filled: true) {
                                player.play(desktop.tracks, from: String(localized: "Local Files"))
                            }
                            Spacer(minLength: 0)
                        }
                        DownloadCollectionButton(
                            title: libraryDownloading
                                ? String(localized: "Downloading \(desktop.downloadedCount) of \(allTracks.count)")
                                : allDownloaded
                                  ? String(localized: "Downloaded")
                                  : hasDownloaded
                                    ? String(localized: "Download Rest")
                                    : String(localized: "Download All"),
                            icon: allDownloaded ? "checkmark.circle.fill" : "arrow.down.circle",
                            busy: libraryDownloading,
                            done: allDownloaded
                        ) {
                            guard !libraryDownloading, !allDownloaded else { return }
                            Task { await desktop.downloadLibrary(allTracks) }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 8)

                    if !desktop.albums.isEmpty {
                        SectionHeader(title: String(localized: "Albums"))
                        AdaptiveCardGrid(minWidth: 150) { width in
                            ForEach(desktop.albums) { album in
                                Button {
                                    selectedAlbum = album
                                } label: {
                                    MediaCard(artwork: album.cover, title: album.title, subtitle: album.artistLine, width: width)
                                }
                                .buttonStyle(PressStyle())
                            }
                        }
                    }

                    SectionHeader(title: String(localized: "Songs"))
                    ForEach(Array(desktop.tracks.enumerated()), id: \.element.id) { index, track in
                        DesktopTrackRow(track: track, index: nil) {
                            player.play(desktop.tracks, start: index, from: String(localized: "Local Files"))
                        }
                    }
                }
                Color.clear.frame(height: 8)
            }
        }
        .refreshable { await desktop.refresh() }
        .sheet(item: $selectedAlbum) { album in
            DesktopAlbumSheet(album: album, tracks: desktop.albumTracks[album.id] ?? [])
        }
        .alert("Remove downloaded files?", isPresented: $confirmRemoveDownloads) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                desktop.removeAllDownloads()
            }
        } message: {
            Text("This removes downloaded local files from this iPhone. You can download them again while connected to Monochrome Desktop.")
        }
    }

    private func summary(_ totalMs: Int64) -> String {
        var parts = [
            String(localized: "\(desktop.albums.count) albums"),
            String(localized: "\(desktop.tracks.count) songs"),
            formatDuration(totalMs),
        ]
        if desktop.downloadedCount > 0 {
            parts.append(String(localized: "\(desktop.downloadedCount) downloaded"))
        }
        return parts.joined(separator: " • ")
    }

    @MainActor
    private func connect() {
        guard !connecting else { return }
        connecting = true
        Task {
            _ = await desktop.connect(address: address, code: code)
            connecting = false
        }
    }
}

private struct DesktopTrackRow: View {
    let track: Track
    let index: Int?
    let onTap: () -> Void
    @Environment(PlayerEngine.self) private var player
    @Environment(DesktopLibraryStore.self) private var desktop
    @Environment(Router.self) private var router
    @Environment(\.accent) private var accent

    var body: some View {
        let current = player.currentTrack?.id == track.id
        HStack(spacing: 12) {
            if let index {
                ZStack {
                    if current {
                        EqualizerBars(playing: player.isPlaying, color: accent)
                    } else {
                        Text(verbatim: "\(index)")
                            .mono(.bodyMedium)
                            .foregroundStyle(Mono.muted)
                            .monospacedDigit()
                    }
                }
                .frame(width: 24)
            } else {
                Artwork(url: track.cover, radius: 4, pixels: 144)
                    .frame(width: 48, height: 48)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .mono(.titleMedium)
                    .foregroundStyle(current ? accent : Mono.text)
                    .lineLimit(1)
                Text(track.artistLine)
                    .mono(.bodySmall)
                    .foregroundStyle(Mono.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(formatDuration(track.durationMs))
                .mono(.bodySmall)
                .foregroundStyle(Mono.muted)
                .monospacedDigit()
            Button {
                guard let portable = desktop.playlistTrack(from: track) else { return }
                router.addToPlaylist = [portable]
            } label: {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Mono.muted)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(PressStyle(scale: 0.88))
            .accessibilityLabel("Add to playlist")
            downloadButton
        }
        .padding(.horizontal, 20)
        .padding(.vertical, ThemeLook.space(7))
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    @ViewBuilder private var downloadButton: some View {
        if desktop.isDownloaded(track.id) {
            Button {
                desktop.removeDownload(trackId: track.id)
                router.showToast(String(localized: "Download removed"))
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(PressStyle(scale: 0.88))
            .accessibilityLabel("Remove download")
        } else if desktop.isDownloading(track.id) {
            ProgressView()
                .controlSize(.small)
                .tint(Mono.muted)
                .frame(width: 30, height: 30)
        } else {
            Button {
                Task { await desktop.download(track: track) }
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Mono.muted)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(PressStyle(scale: 0.88))
            .accessibilityLabel("Download")
        }
    }
}

private struct DesktopAlbumSheet: View {
    let album: Album
    let tracks: [Track]
    @Environment(PlayerEngine.self) private var player
    @Environment(DesktopLibraryStore.self) private var desktop
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss

    private var isDownloading: Bool {
        tracks.contains { desktop.isDownloading($0.id) }
    }

    private var hasDownloaded: Bool {
        tracks.contains { desktop.isDownloaded($0.id) }
    }

    private var allDownloaded: Bool {
        !tracks.isEmpty && tracks.allSatisfy { desktop.isDownloaded($0.id) }
    }

    private var downloadedCount: Int {
        tracks.filter { desktop.isDownloaded($0.id) }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .bottom, spacing: 16) {
                        Artwork(url: album.cover, radius: 8, pixels: 320)
                            .frame(width: 128, height: 128)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(album.title)
                                .mono(.titleLarge)
                                .foregroundStyle(Mono.text)
                                .lineLimit(3)
                            Text(album.artistLine)
                                .mono(.bodyMedium)
                                .foregroundStyle(Mono.muted)
                            Text("\(tracks.count) songs")
                                .mono(.bodySmall)
                                .foregroundStyle(Mono.muted)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(20)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            PillButton(title: String(localized: "Play"), icon: "play.fill", filled: true) {
                                player.play(tracks, from: album.title)
                            }
                            PillButton(title: String(localized: "Shuffle"), icon: "shuffle") {
                                player.play(tracks, shuffle: true, from: album.title)
                            }
                            Spacer(minLength: 0)
                        }
                        DownloadCollectionButton(
                            title: isDownloading
                                ? String(localized: "Downloading \(downloadedCount) of \(tracks.count)")
                                : allDownloaded
                                  ? String(localized: "Downloaded")
                                  : hasDownloaded
                                    ? String(localized: "Download Rest")
                                    : String(localized: "Download"),
                            icon: allDownloaded ? "checkmark.circle.fill" : "arrow.down.circle",
                            busy: isDownloading,
                            done: allDownloaded
                        ) {
                            guard !isDownloading, !allDownloaded else { return }
                            Task { await desktop.downloadAlbum(tracks) }
                        }
                        PillButton(title: String(localized: "Add album to playlist"), icon: "text.badge.plus") {
                            let list = desktop.playlistTracks(from: tracks)
                            guard !list.isEmpty else { return }
                            dismiss()
                            Task {
                                try? await Task.sleep(for: .milliseconds(450))
                                router.addToPlaylist = list
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        DesktopTrackRow(track: track, index: track.trackNumber ?? index + 1) {
                            player.play(tracks, start: index, from: album.title)
                        }
                    }
                    Color.clear.frame(height: 12)
                }
            }
            .background(Mono.black)
            .navigationTitle(album.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark").foregroundStyle(Mono.text)
                    }
                }
                .solidWithoutGlass()
            }
            .sheetBarBackground()
        }
        .presentationDetents([.large])
        .sheetChrome()
    }
}

private struct DownloadCollectionButton: View {
    let title: String
    let icon: String
    let busy: Bool
    let done: Bool
    let action: () -> Void
    @Environment(\.accent) private var accent

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Mono.muted)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(done ? accent : Mono.text)
                }
                Text(title)
                    .mono(.labelLarge)
                    .foregroundStyle(done && !busy ? Mono.muted : Mono.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .contentShape(Capsule())
            .glassChip(selected: false)
        }
        .buttonStyle(PressStyle())
        .disabled(busy || done)
        .accessibilityLabel(title)
    }
}

struct LocalTrackPickerSheet: View {
    let playlist: UserPlaylist
    @Environment(DesktopLibraryStore.self) private var desktop
    @Environment(LibraryStore.self) private var library
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected = Set<String>()
    @State private var adding = false

    private var existing: Set<String> {
        Set(playlist.tracks.compactMap { desktop.playlistTrack(from: $0.track)?.id.lowercased() })
    }

    private var available: [Track] {
        let taken = existing
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return desktop.tracks.filter { track in
            guard let id = desktop.playlistTrack(from: track)?.id.lowercased(), !taken.contains(id) else { return false }
            guard !q.isEmpty else { return true }
            return track.title.lowercased().contains(q)
                || track.artistLine.lowercased().contains(q)
                || (track.albumTitle ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        let items = available
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Mono.muted)
                    TextField("", text: $query, prompt: Text("Search local files").foregroundStyle(Mono.faint))
                        .font(ThemeLook.fixed(size: 15))
                        .foregroundStyle(Mono.text)
                        .tint(Mono.text)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 15)).foregroundStyle(Mono.faint)
                        }
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .glassField()
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                if items.isEmpty {
                    MessageState(
                        icon: "desktopcomputer",
                        title: String(localized: "No local files to add"),
                        message: desktop.tracks.isEmpty
                            ? String(localized: "Connect to Monochrome Desktop in Local Files first.")
                            : String(localized: "Every matching local file is already in this playlist.")
                    )
                    .padding(.top, 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(items) { track in
                                Button {
                                    toggle(track.id)
                                } label: {
                                    HStack(spacing: 12) {
                                        Artwork(url: track.cover, radius: 4, pixels: 132).frame(width: 44, height: 44)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(track.title).mono(.titleMedium).foregroundStyle(Mono.text).lineLimit(1)
                                            Text(subtitle(track)).mono(.bodySmall).foregroundStyle(Mono.muted).lineLimit(1)
                                        }
                                        Spacer(minLength: 8)
                                        Image(systemName: selected.contains(track.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 20))
                                            .foregroundStyle(selected.contains(track.id) ? Mono.text : Mono.faint)
                                    }
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(RowPressStyle())
                            }
                        }
                        .padding(.bottom, 12)
                    }
                }
            }
            .background(Mono.black)
            .navigationTitle(String(localized: "Add Local Files"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }.foregroundStyle(Mono.muted)
                }
                .solidWithoutGlass()
                ToolbarItem(placement: .confirmationAction) {
                    Button(addTitle) { add() }
                        .foregroundStyle(selected.isEmpty ? Mono.faint : Mono.text)
                        .disabled(selected.isEmpty || adding)
                        .fontWeight(.semibold)
                }
                .solidWithoutGlass()
            }
            .sheetBarBackground()
        }
        .presentationDetents([.large])
        .sheetChrome()
    }

    private var addTitle: String {
        selected.isEmpty ? String(localized: "Add") : String(localized: "Add (\(selected.count))")
    }

    private func subtitle(_ track: Track) -> String {
        [track.artistLine, track.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func toggle(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }

    private func add() {
        guard !adding else { return }
        adding = true
        let chosen = desktop.tracks.filter { selected.contains($0.id) }
        let portable = desktop.playlistTracks(from: chosen)
        let added = library.addTracks(playlist.id, portable)
        router.showToast(added == 0 ? String(localized: "Already in \(playlist.name)") : String(localized: "Added \(added) songs to \(playlist.name)"))
        adding = false
        dismiss()
    }
}
