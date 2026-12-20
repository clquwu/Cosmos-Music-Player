import SwiftUI
import GRDB

// MARK: - Listening history

/// The songs played most recently, newest first, kept in UserDefaults.
///
/// The database records when a *playlist* was last played but not songs, and
/// a Recently Played shelf needs songs. A capped list of ids is all it takes,
/// and keeping it out of the database means no migration.
@MainActor
final class ListeningHistory: ObservableObject {
    static let shared = ListeningHistory()

    @Published private(set) var recentTrackIds: [String]
    /// Albums, playlists, artists and mixes recently opened or played from,
    /// newest first.
    @Published private(set) var recentSources: [LibraryRoute]
    /// What was actually played most recently (playlists or albums), newest first.
    /// Playing songs from a playlist keeps the playlist itself here instead of
    /// flooding Recently Played with each song's individual album.
    @Published private(set) var recentPlayedItems: [LibraryRoute]

    private var activePlayContext: (source: LibraryRoute, trackIds: Set<String>)?

    private static let storageKey = "cosmos.recentlyPlayedTrackIds"
    private static let sourcesKey = "cosmos.recentSources"
    private static let playedItemsKey = "cosmos.recentlyPlayedItems"
    private static let capacity = 60
    private static let sourceCapacity = 12
    private static let playedItemsCapacity = 24

    private init() {
        recentTrackIds = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
        recentSources = (UserDefaults.standard.stringArray(forKey: Self.sourcesKey) ?? []).compactMap(Self.decode)
        recentPlayedItems = (UserDefaults.standard.stringArray(forKey: Self.playedItemsKey) ?? []).compactMap(Self.decode)
    }

    func clear() {
        recentTrackIds = []
        recentSources = []
        recentPlayedItems = []
        activePlayContext = nil
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
        UserDefaults.standard.removeObject(forKey: Self.sourcesKey)
        UserDefaults.standard.removeObject(forKey: Self.playedItemsKey)
    }

    /// Records the collection playback was started from (e.g. a playlist or album)
    /// so subsequent tracks from the same queue keep that collection at the top
    /// of Recently Played.
    func recordPlayContext(_ source: LibraryRoute, tracks: [Track]) {
        activePlayContext = (source, Set(tracks.map(\.stableId)))
        recordPlayedItem(source)
    }

    private func recordPlayedItem(_ route: LibraryRoute) {
        switch route {
        case .playlist, .album:
            break
        default:
            return
        }
        guard recentPlayedItems.first != route else { return }
        var items = recentPlayedItems
        items.removeAll { $0 == route }
        items.insert(route, at: 0)
        if items.count > Self.playedItemsCapacity {
            items.removeLast(items.count - Self.playedItemsCapacity)
        }
        recentPlayedItems = items
        UserDefaults.standard.set(items.compactMap(Self.encode), forKey: Self.playedItemsKey)
    }

    func recordSource(_ route: LibraryRoute) {
        guard Self.encode(route) != nil, recentSources.first != route else { return }
        var sources = recentSources
        sources.removeAll { $0 == route }
        sources.insert(route, at: 0)
        if sources.count > Self.sourceCapacity {
            sources.removeLast(sources.count - Self.sourceCapacity)
        }
        recentSources = sources
        UserDefaults.standard.set(sources.compactMap(Self.encode), forKey: Self.sourcesKey)
    }

    private static func encode(_ route: LibraryRoute) -> String? {
        switch route {
        case .album(let id): return "album:\(id)"
        case .playlist(let id): return "playlist:\(id)"
        case .artist(let id?, let name): return "artist:\(id):\(name)"
        case .mix(let id): return "mix:\(id)"
        case .allSongs: return "songs:"
        case .likedSongs: return "liked:"
        default: return nil
        }
    }

    private static func decode(_ string: String) -> LibraryRoute? {
        // Empty parts kept: "songs:" has nothing after its colon, and
        // dropping it lost Songs from Start Listening on every relaunch.
        let parts = string.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        switch parts[0] {
        case "album": return Int64(parts[1]).map { .album(id: $0) }
        case "playlist": return Int64(parts[1]).map { .playlist(id: $0) }
        case "artist": return parts.count == 3 ? Int64(parts[1]).map { .artist(id: $0, name: parts[2]) } : nil
        case "mix": return .mix(id: parts.dropFirst().joined(separator: ":"))
        case "songs": return .allSongs
        case "liked": return .likedSongs
        default: return nil
        }
    }

    func record(_ track: Track) {
        if let context = activePlayContext, context.trackIds.contains(track.stableId) {
            recordPlayedItem(context.source)
        } else {
            activePlayContext = nil
            if let albumId = track.albumId {
                recordPlayedItem(.album(id: albumId))
            }
        }
        guard recentTrackIds.first != track.stableId else { return }
        var ids = recentTrackIds
        ids.removeAll { $0 == track.stableId }
        ids.insert(track.stableId, at: 0)
        if ids.count > Self.capacity {
            ids.removeLast(ids.count - Self.capacity)
        }
        recentTrackIds = ids
        UserDefaults.standard.set(ids, forKey: Self.storageKey)
    }
}

// MARK: - Quick play

/// One-tap playback of a whole collection, shared by the play buttons on
/// Home, Library and Search tiles.
@MainActor
enum QuickPlay {
    static func album(_ albumId: Int64) {
        ListeningHistory.shared.recordSource(.album(id: albumId))
        let tracks = (try? DatabaseManager.shared.getTracksByAlbumId(albumId)) ?? []
        ListeningHistory.shared.recordPlayContext(.album(id: albumId), tracks: tracks)
        start(tracks, source: "album")
    }

    static func playlist(_ playlistId: Int64) {
        ListeningHistory.shared.recordSource(.playlist(id: playlistId))
        let ids = ((try? DatabaseManager.shared.getPlaylistItems(playlistId: playlistId)) ?? []).map(\.trackStableId)
        let tracks = (try? DatabaseManager.shared.getTracksByStableIdsPreservingOrder(ids)) ?? []
        try? AppCoordinator.shared.updatePlaylistLastPlayed(playlistId: playlistId)
        ListeningHistory.shared.recordPlayContext(.playlist(id: playlistId), tracks: tracks)
        start(tracks, source: "playlist")
    }

    /// An artist's songs, shuffled.
    static func artistMix(_ artistId: Int64) {
        let tracks = (try? DatabaseManager.shared.getTracksByArtistId(artistId)) ?? []
        start(tracks.shuffled(), source: "artist")
    }

    static func liked(from library: [Track]) {
        let favorites = Set((try? AppCoordinator.shared.getFavorites()) ?? [])
        start(library.filter { favorites.contains($0.stableId) }, source: "liked")
    }

    static func start(_ tracks: [Track], source: String? = nil) {
        guard let first = tracks.first else { return }
        if let source { ListeningLog.shared.tagQueue(source, tracks: tracks) }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task { await AppCoordinator.shared.playTrack(first, queue: tracks) }
    }
}

/// The play button on artwork tiles: a small dark disc with a white glyph,
/// as Music draws it - it sits on any cover without fighting it.
struct TilePlayButton: View {
    var size: CGFloat = 32
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(.white)
                .offset(x: size * 0.03)
                .frame(width: size, height: size)
                .background(Color.black.opacity(0.55), in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                .frame(width: max(size, Design.Size.minTouch), height: max(size, Design.Size.minTouch))
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(Localized.play)
    }
}

// MARK: - Home

/// The Home tab. Built like the big music apps' home screens, from what is
/// in the library and what has been played. Shortcuts and recent albums
/// come first, with the personalised Start Listening grid further down.
/// The mini player already shows what is playing, so Home does not repeat it.
struct HomeView: View {
    let tracks: [Track]
    @Binding var showSettings: Bool
    @Binding var showEqualizer: Bool
    let onManualSync: (() async -> (before: Int, after: Int))?

    @EnvironmentObject private var appCoordinator: AppCoordinator
    @ObservedObject private var history = ListeningHistory.shared
    @ObservedObject private var theme = ThemeStore.shared
    @ObservedObject private var mixes = MixStore.shared
    @AppStorage(MixStore.mixesEnabledKey) private var mixesEnabled = true
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.pageMargin) private var pageMargin
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var minimumCardWidth: CGFloat = 240

    @AppStorage(CosmosInterfaceStyle.storageKey) private var interfaceStyle: CosmosInterfaceStyle = .expressive
    @Environment(\.isFoldableDisplay) private var isFoldable
    @State private var shortcutCounts: [AirCollection: Int] = [:]
    @State private var albumArtists: [Int64: String] = [:]
    @State private var isSyncing = false
    @State private var recentlyPlayed: [RecentPlayedItem] = []
    @State private var recentlyAdded: [ShelfAlbum] = []
    @State private var rediscover: [ShelfAlbum] = []
    @State private var playlists: [ShelfPlaylist] = []
    @State private var topArtists: [ShelfArtist] = []
    @State private var playlistToRename: Playlist?
    @State private var playlistToDelete: Playlist?
    /// Home is on screen. A song change while it is not only marks the
    /// recent shelves stale; they refresh when Home shows again.
    @State private var isVisible = false
    @State private var recentIsStale = false
    @State private var recentRefresh: Task<Void, Never>?

    /// An album on a shelf, with the track its artwork is read from.
    struct ShelfAlbum: Identifiable {
        let album: Album
        let artworkTrack: Track?
        var id: Int64 { album.id ?? -1 }
    }

    struct ShelfPlaylist: Identifiable {
        let playlist: Playlist
        let tracks: [Track]
        var id: Int64 { playlist.id ?? -1 }
    }

    enum RecentPlayedItem: Identifiable {
        case album(ShelfAlbum)
        case playlist(ShelfPlaylist)

        var id: String {
            switch self {
            case .album(let item): return "album-\(item.id)"
            case .playlist(let item): return "playlist-\(item.id)"
            }
        }
    }

    private var startShelfWidth: CGFloat { shelfWidth - pageMargin * 2 }

    struct ShelfArtist: Identifiable {
        let artist: Artist
        let artworkTrack: Track?
        var id: Int64 { artist.id ?? -1 }
    }

    private var isRegular: Bool { horizontalSizeClass == .regular }
    private var artistTileWidth: CGFloat { fitted(minimum: isRegular ? 120 : 96) ?? (isRegular ? 124 : 104) }

    /// The width the shelves have for their items, measured from the page.
    @State private var shelfWidth: CGFloat = 0

    private func fitted(minimum: CGFloat, spacing: CGFloat = Design.Spacing.l) -> CGFloat? {
        // The shelf's side margins, whatever the gap between items.
        let available = shelfWidth - pageMargin * 2
        guard available > minimum else { return nil }
        let count = max(1, Int((available + spacing) / (minimum + spacing)))
        return (available - spacing * CGFloat(count - 1)) / CGFloat(count)
    }

    var body: some View {
        ScrollView {
            if tracks.isEmpty {
                welcome
                    .containerRelativeFrame(.vertical, alignment: .center)
            } else {
                LazyVStack(alignment: .leading, spacing: Design.Spacing.xxl) {
                    shortcuts.pagePadding()

                    if !recentlyPlayed.isEmpty {
                        shelf(Localized.recentlyPlayed, seeAll: nil) {
                            ForEach(recentlyPlayed) { item in
                                recentPlayedTile(item)
                            }
                        }
                    }

                    let foldMomentsIntoMadeForYou = mixesEnabled && !mixes.moments.isEmpty && mixes.moments.allSatisfy { $0.id == "recent" }
                    let madeForYouItems = foldMomentsIntoMadeForYou ? (mixes.madeForYou + mixes.moments) : mixes.madeForYou

                    if mixesEnabled && !madeForYouItems.isEmpty {
                        shelf(Localized.madeForYou, seeAll: nil) {
                            ForEach(madeForYouItems) { mix in
                                MixRibbonCard(mix: mix)
                                    .frame(width: shelfItemWidth(isRegular && !isFoldable && startShelfWidth >= 680 ? 3 : 2))
                            }
                        }
                    }

                    // Moments in time when there are some; if Rediscover only has
                    // the "recent" mix, it folds into Made for You above instead
                    // of taking a separate section.
                    if mixesEnabled && !mixes.moments.isEmpty && !foldMomentsIntoMadeForYou {
                        shelf(Localized.rediscover, seeAll: nil, wrapsText: true) {
                            ForEach(mixes.moments) { mix in
                                momentCard(mix)
                            }
                        }
                    } else if !foldMomentsIntoMadeForYou && !rediscover.isEmpty {
                        shelf(Localized.rediscover, seeAll: nil) {
                            ForEach(rediscover) { quickPlayAlbum($0) }
                        }
                    }

                    if !playlists.isEmpty {
                        shelf(Localized.playlists, seeAll: .playlists, wrapsText: true) {
                            ForEach(playlists) { playlistCard($0) }
                        }
                    }

                    if !topArtists.isEmpty {
                        shelf(Localized.yourArtists, seeAll: .artists) {
                            ForEach(topArtists) { artistTile($0) }
                        }
                    }

                    if !recentlyAdded.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            SectionTitle(title: Localized.recentlyAdded) {
                                NavigationLink(Localized.seeAll, value: LibraryRoute.albums)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.secondary)
                            }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 20), count: isRegular ? 2 : 1), spacing: 12) {
                                ForEach(recentlyAdded) { item in
                                    RecentAlbumCell(album: item.album, track: item.artworkTrack, artist: artist(for: item))
                                }
                            }
                        }
                        .pagePadding()
                    }
                }
                .padding(.top, Design.Spacing.s)
                .padding(.bottom, Design.Spacing.xl)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
            }
        }
        .debugScrollToBottom()
        .background(ScreenSpecificBackgroundView(screen: .home))
        .cosmosTabHeader(Localized.home)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Refresh, add, settings: the three things done from the top
                // of the app, within a thumb's reach of each other.
                if let onManualSync {
                    Button {
                        guard !isSyncing else { return }
                        isSyncing = true
                        Task {
                            _ = await onManualSync()
                            isSyncing = false
                        }
                    } label: {
                        if isSyncing {
                            ProgressView()
                        } else {
                            Label(Localized.syncLibrary, systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(isSyncing)
                }

                Button {
                    AppRouter.shared.requestImport()
                } label: {
                    Label(Localized.addSongs, systemImage: "plus")
                }

                Button {
                    showEqualizer = true
                } label: {
                    Label(Localized.equalizer, systemImage: "slider.horizontal.3")
                }

                Button {
                    showSettings = true
                } label: {
                    Label(Localized.settings, systemImage: "gearshape")
                }
            }
            .cosmosPlainBackground()
        }
        .refreshable {
            if let onManualSync {
                _ = await onManualSync()
            }
        }
        .task(id: TrackSearchIndex.identity(for: tracks)) {
            reload()
            let cloud = await Task.detached { StateManager.shared.getMusicFolderURL() }.value
            shortcutCounts[.folders] = FolderBrowser.sources(iCloudFolder: cloud).count
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "cosmosDebugSongMix"), let seed = tracks.first {
                try? await Task.sleep(for: .seconds(2))
                _ = await mixes.playSongMix(from: seed)
            }
            #endif
        }
        .onChange(of: history.recentPlayedItems) { _, _ in
            scheduleRecentRefresh()
        }
        .onChange(of: history.recentTrackIds) { _, _ in
            scheduleRecentRefresh()
        }
        .onAppear {
            isVisible = true
            if recentIsStale { reloadRecent() }
        }
        .onDisappear {
            isVisible = false
        }
        .onChange(of: mixesEnabled) { _, enabled in
            if enabled {
                mixes.rebuild(tracks: tracks)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FavoritesChanged"))) { _ in
            shortcutCounts[.liked] = (try? appCoordinator.getFavorites().count) ?? 0
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("LibraryNeedsRefresh"))) { _ in
            reload()
        }
        .playlistManagementAlerts(
            playlistToRename: $playlistToRename,
            playlistToDelete: $playlistToDelete
        )
    }


    // MARK: Sections

    private func artist(for item: ShelfAlbum) -> String? {
        item.album.albumArtist ?? (item.album.artistId ?? item.artworkTrack?.artistId).flatMap { albumArtists[$0] }
    }

    private func shelfItemWidth(_ count: Int) -> CGFloat {
        max(64, (startShelfWidth - CGFloat(count - 1) * Design.Spacing.l) / CGFloat(count))
    }

    private var shortcuts: some View {
        let items: [AirCollection] = isRegular ? [.liked, .albums, .playlists, .folders] : [.liked, .albums, .playlists]
        let clean = interfaceStyle == .clean
        return HStack(spacing: clean ? 0 : 8) {
            ForEach(items, id: \.self) { item in
                NavigationLink(value: item.route) {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).accessibilityHidden(true)
                        Text(item.title)
                            .font(isRegular ? .subheadline.bold() : .footnote.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .multilineTextAlignment(.center)
                        if isRegular {
                            Text(shortcutCounts[item, default: 0], format: .number)
                                .font(.caption.weight(.medium))
                        }
                    }
                    .foregroundStyle(clean ? Color.primary : .white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 66)
                    .background {
                        if !clean { AirRibbon(colors: item.colors) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
        .background(Color.primary.opacity(clean ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 16))
    }

    private var welcome: some View {
        CosmosEmptyState(
            systemImage: "music.note.house",
            title: Localized.welcomeTitle,
            message: Localized.welcomeMessage,
            actionTitle: Localized.addSongs
        ) {
            AppRouter.shared.requestImport()
        }
    }

    private func scheduleRecentRefresh() {
        recentRefresh?.cancel()
        guard isVisible else { recentIsStale = true; return }
        recentRefresh = Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled else { return }
            reloadRecent()
        }
    }

    private func quickPlayAlbum(_ item: ShelfAlbum) -> some View {
        Button { QuickPlay.album(item.id) } label: {
            AlbumTileView(album: item.album, artworkTrack: item.artworkTrack, subtitle: artist(for: item))
                .frame(width: shelfItemWidth(isRegular ? 4 : 3))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityHint(Localized.play)
        .contextMenu {
            Button(Localized.showAlbum, systemImage: "square.stack") {
                AppRouter.shared.open(.album(id: item.id))
            }
        }
    }

    @ViewBuilder
    private func recentPlayedTile(_ item: RecentPlayedItem) -> some View {
        switch item {
        case .album(let albumItem):
            quickPlayAlbum(albumItem)
        case .playlist(let playlistItem):
            Button { QuickPlay.playlist(playlistItem.id) } label: {
                VStack(alignment: .leading, spacing: Design.Spacing.xs + 2) {
                    PlaylistTileCover(playlist: playlistItem.playlist, tracks: playlistItem.tracks)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(playlistItem.playlist.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(Localized.songsCountOnly(playlistItem.tracks.count))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(width: shelfItemWidth(isRegular ? 4 : 3))
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityHint(Localized.play)
            .contextMenu {
                Button(Localized.playlists, systemImage: "music.note.list") {
                    AppRouter.shared.open(.playlist(id: playlistItem.id))
                }
                PlaylistContextMenuItems(
                    playlist: playlistItem.playlist,
                    hasSongs: !playlistItem.tracks.isEmpty,
                    mixesEnabled: mixesEnabled,
                    onEdit: { playlistToRename = playlistItem.playlist },
                    onDelete: { playlistToDelete = playlistItem.playlist }
                )
            }
        }
    }

    private func shelf<Content: View>(
        _ title: String, seeAll: LibraryRoute?, wrapsText: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Design.Spacing.m) {
            SectionTitle(title: title) {
                if let seeAll {
                    NavigationLink(value: seeAll) {
                        // Plain text and a chevron in a soft primary: the
                        // accent was hard to see on the halo, a pill too heavy.
                        // Color.primary, not .primary: inside a link the
                        // hierarchical style resolves to the tint.
                        HStack(spacing: 3) {
                            Text(Localized.seeAll)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.bold))
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary.opacity(0.7))
                        .frame(minHeight: Design.Size.minTouch)
                        .contentShape(Rectangle())
                    }
                }
            }
            .pagePadding()

            ShelfScrollView {
                if wrapsText {
                    // Measure the tallest card, even when its text wraps offscreen.
                    HStack(spacing: Design.Spacing.l, content: content)
                        .fixedSize(horizontal: false, vertical: true)
                        .scrollTargetLayout()
                } else {
                    LazyHStack(alignment: .top, spacing: Design.Spacing.l, content: content)
                        .scrollTargetLayout()
                }
            }
            .scrollTargetBehavior(.viewAligned)
            .shelfEdges()
        }
    }

    private func cardWidth(itemCount: Int) -> CGFloat {
        if isRegular && !isFoldable && shelfItemWidth(3) >= minimumCardWidth { return shelfItemWidth(3) }
        if shelfItemWidth(2) >= minimumCardWidth { return shelfItemWidth(2) }
        // Leave a glimpse of the next card when there is room on a phone.
        let width = shelfItemWidth(1)
        return itemCount > 1 ? min(width, max(minimumCardWidth, width - 36)) : width
    }

    private func shelfCard<Artwork: View>(
        title: String, subtitle: String, route: LibraryRoute,
        play: @escaping () -> Void,
        @ViewBuilder artwork: () -> Artwork = { EmptyView() }
    ) -> some View {
        HStack(spacing: 0) {
            NavigationLink(value: route) {
                HStack(spacing: Design.Spacing.m) {
                    artwork()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.subheadline.bold())
                        Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                    }
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.leading)
                }
                .padding(Design.Spacing.s)
                .frame(maxWidth: .infinity, minHeight: 72, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(title)
            .accessibilityValue(subtitle)

            Button(action: play) {
                Image(systemName: "play.fill")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: Design.Size.minTouch, minHeight: Design.Size.minTouch)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Localized.play + " " + title)
        }
        .padding(.trailing, Design.Spacing.xs)
        .buttonStyle(PressableButtonStyle())
    }

    private func momentCard(_ mix: Mix) -> some View {
        let why = mix.why?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return shelfCard(
            title: mix.title, subtitle: why.isEmpty ? mix.subtitle : why,
            route: .mix(id: mix.id), play: { mixes.play(mix) }
        )
        .padding(.leading, Design.Spacing.s)
        .frame(width: cardWidth(itemCount: mixes.moments.count))
        .foregroundStyle(.white, .white.opacity(0.9))
        .background(AirRibbon(colors: [
            Color(hue: mix.hue, saturation: 0.7, brightness: 0.38),
            Color(hue: (mix.hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.65, brightness: 0.67)
        ]))
    }

    private var playlistCardWidth: CGFloat {
        let available = shelfItemWidth(1)
        let target: CGFloat = dynamicTypeSize.isAccessibilitySize ? 280 : (isRegular ? 250 : 224)
        return min(available, target)
    }

    private func playlistCard(_ item: ShelfPlaylist) -> some View {
        shelfCard(
            title: item.playlist.title, subtitle: Localized.songsCountOnly(item.tracks.count),
            route: .playlist(id: item.id), play: { QuickPlay.playlist(item.id) }
        ) {
            PlaylistTileCover(playlist: item.playlist, tracks: item.tracks)
                .frame(width: 48, height: 48)
        }
        .frame(width: playlistCardWidth)
        .foregroundStyle(Color.primary, Color.secondary)
        .background {
            if interfaceStyle == .expressive {
                AirRibbon(colors: AirCollection.playlists.colors).opacity(0.14)
            } else {
                RoundedRectangle(cornerRadius: Design.Radius.artwork).fill(Color.primary.opacity(0.075))
            }
        }
        .contextMenu {
            Button(Localized.play, systemImage: "play.fill") { QuickPlay.playlist(item.id) }
            PlaylistContextMenuItems(
                playlist: item.playlist,
                hasSongs: !item.tracks.isEmpty,
                mixesEnabled: mixesEnabled,
                onEdit: { playlistToRename = item.playlist },
                onDelete: { playlistToDelete = item.playlist }
            )
        }
    }

    private func artistTile(_ item: ShelfArtist) -> some View {
        NavigationLink(value: LibraryRoute.artist(id: item.artist.id, name: item.artist.name)) {
            VStack(spacing: Design.Spacing.s) {
                ArtistAvatar(name: item.artist.name, artworkTrack: item.artworkTrack)
                    .frame(width: artistTileWidth, height: artistTileWidth)
                Text(item.artist.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: artistTileWidth)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(PressableButtonStyle())
    }

    // MARK: Data

    private func resolveRecentlyPlayed(
        recentTracks: [Track],
        albumsById: [Int64: Album],
        artworkByAlbum: [Int64: Track],
        playlistsById: [Int64: ShelfPlaylist]
    ) -> [RecentPlayedItem] {
        var resolved: [RecentPlayedItem] = []
        var seenAlbumIds = Set<Int64>()
        var seenPlaylistIds = Set<Int64>()

        if !history.recentPlayedItems.isEmpty {
            for route in history.recentPlayedItems where resolved.count < 12 {
                switch route {
                case .playlist(let id):
                    guard seenPlaylistIds.insert(id).inserted,
                          let item = playlistsById[id], !item.tracks.isEmpty else { continue }
                    resolved.append(.playlist(item))
                case .album(let id):
                    guard seenAlbumIds.insert(id).inserted,
                          let album = albumsById[id] else { continue }
                    let art = artworkByAlbum[id] ?? tracks.first { $0.albumId == id && $0.hasArtwork } ?? tracks.first { $0.albumId == id }
                    resolved.append(.album(ShelfAlbum(album: album, artworkTrack: art)))
                default:
                    continue
                }
            }
        }

        // Backfill from played track albums if the new played-items log has
        // little history yet (e.g. first launch after upgrade).
        if resolved.isEmpty {
            for track in recentTracks where resolved.count < 12 {
                guard let albumId = track.albumId,
                      seenAlbumIds.insert(albumId).inserted,
                      let album = albumsById[albumId] else { continue }
                resolved.append(.album(ShelfAlbum(album: album, artworkTrack: artworkByAlbum[albumId] ?? track)))
            }
        }
        return resolved
    }

    /// Refreshes only what a playback change affects: Recently Played.
    private func reloadRecent() {
        let signpost = Perf.begin("Home reloadRecent")
        defer { Perf.end("Home reloadRecent", signpost) }
        recentIsStale = false
        let byId = Dictionary(tracks.map { ($0.stableId, $0) }, uniquingKeysWith: { first, _ in first })
        let recentTracks = history.recentTrackIds.compactMap { byId[$0] }
        var albumIds = Set<Int64>()
        var artworkTrack: [Int64: Track] = [:]
        for track in recentTracks {
            guard let albumId = track.albumId else { continue }
            if artworkTrack[albumId] == nil { artworkTrack[albumId] = track }
            albumIds.insert(albumId)
        }
        var playlistIds: [Int64] = []
        for route in history.recentPlayedItems {
            switch route {
            case .album(let id): albumIds.insert(id)
            case .playlist(let id): playlistIds.append(id)
            default: break
            }
        }
        let fetchedAlbums = (try? DatabaseManager.shared.read { db in try Album.fetchAll(db, keys: Array(albumIds)) }) ?? []
        let albumsById = Dictionary(fetchedAlbums.compactMap { album in album.id.map { ($0, album) } }, uniquingKeysWith: { first, _ in first })

        var playlistsById = Dictionary(playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let missingPlaylistIds = playlistIds.filter { playlistsById[$0] == nil }
        if !missingPlaylistIds.isEmpty {
            let allPlaylists = (try? appCoordinator.databaseManager.getAllPlaylists()) ?? []
            let fetchedTracks = (try? appCoordinator.databaseManager.getTracksForPlaylists(missingPlaylistIds)) ?? [:]
            for playlist in allPlaylists {
                guard let id = playlist.id, let items = fetchedTracks[id], !items.isEmpty else { continue }
                playlistsById[id] = ShelfPlaylist(playlist: playlist, tracks: items)
            }
        }

        recentlyPlayed = resolveRecentlyPlayed(
            recentTracks: recentTracks,
            albumsById: albumsById,
            artworkByAlbum: artworkTrack,
            playlistsById: playlistsById
        )
    }

    private func reload() {
        recentIsStale = false
        let signpost = Perf.begin("Home reload")
        defer {
            Perf.end("Home reload", signpost)
            if !tracks.isEmpty { Perf.endLaunchIfNeeded() }
        }
        Perf.measure("Mix rebuild (Home)") {
            mixes.rebuild(tracks: tracks)
        }
        let newestFirst = self.newestFirst
        let byId = Dictionary(tracks.map { ($0.stableId, $0) }, uniquingKeysWith: { first, _ in first })
        let recentTracks = history.recentTrackIds.compactMap { byId[$0] }

        // Recently played albums, newest first.
        var playedOrder: [Int64] = []
        var artworkTrack: [Int64: Track] = [:]
        for track in recentTracks {
            guard let albumId = track.albumId, !playedOrder.contains(albumId) else { continue }
            artworkTrack[albumId] = track
            playedOrder.append(albumId)
        }
        for route in history.recentPlayedItems {
            if case .album(let id) = route, !playedOrder.contains(id) {
                playedOrder.append(id)
            }
        }

        // Recently added albums: track ids grow with every insert.
        var addedOrder: [Int64] = []
        var albumFirstTrack: [Int64: Track] = [:]
        for track in newestFirst {
            guard let albumId = track.albumId else { continue }
            if albumFirstTrack[albumId] == nil {
                albumFirstTrack[albumId] = track
                addedOrder.append(albumId)
            }
        }

        let allAlbumIds = Array(Set(playedOrder + addedOrder))
        let albumsById: [Int64: Album] = {
            let fetched: [Album] = (try? DatabaseManager.shared.read { db in
                var results: [Album] = []
                let chunkSize = 400
                for start in stride(from: 0, to: allAlbumIds.count, by: chunkSize) {
                    let chunk = Array(allAlbumIds[start..<min(start + chunkSize, allAlbumIds.count)])
                    results.append(contentsOf: try Album.fetchAll(db, keys: chunk))
                }
                return results
            }) ?? []
            return Dictionary(fetched.compactMap { album in album.id.map { ($0, album) } }, uniquingKeysWith: { first, _ in first })
        }()
        func shelfAlbums(_ ids: [Int64]) -> [ShelfAlbum] {
            ids.compactMap { id in
                albumsById[id].map { ShelfAlbum(album: $0, artworkTrack: artworkTrack[id] ?? albumFirstTrack[id]) }
            }
        }

        shortcutCounts[.liked] = (try? appCoordinator.getFavorites().count) ?? 0
        shortcutCounts[.albums] = addedOrder.count
        recentlyAdded = shelfAlbums(Array(addedOrder.prefix(12)))

        // Rediscover: albums not played lately, a different handful each day.
        let played = Set(playedOrder)
        var generator = SeededGenerator(seed: UInt64(max(0, Date().timeIntervalSince1970) / 86_400))
        rediscover = shelfAlbums(Array(addedOrder.filter { !played.contains($0) }.shuffled(using: &generator).prefix(12)))

        // Playlists, most recently played first.
        let allPlaylists = (try? appCoordinator.databaseManager.getAllPlaylists()) ?? []
        shortcutCounts[.playlists] = allPlaylists.count
        let recentPlaylists = Array(allPlaylists.prefix(12))
        let neededPlaylistIds = Array(Set(
            recentPlaylists.compactMap(\.id) + history.recentPlayedItems.compactMap { route in
                if case .playlist(let id) = route { return id }
                return nil
            }
        ))
        let tracksByPlaylist = (try? appCoordinator.databaseManager.getTracksForPlaylists(neededPlaylistIds)) ?? [:]
        playlists = recentPlaylists.compactMap { playlist in
            guard let playlistId = playlist.id, let tracks = tracksByPlaylist[playlistId] else { return nil }
            return tracks.isEmpty ? nil : ShelfPlaylist(playlist: playlist, tracks: tracks)
        }
        var playlistsById: [Int64: ShelfPlaylist] = [:]
        for playlist in allPlaylists {
            guard let id = playlist.id, let items = tracksByPlaylist[id], !items.isEmpty else { continue }
            playlistsById[id] = ShelfPlaylist(playlist: playlist, tracks: items)
        }

        recentlyPlayed = resolveRecentlyPlayed(
            recentTracks: recentTracks,
            albumsById: albumsById,
            artworkByAlbum: artworkTrack,
            playlistsById: playlistsById
        )

        // Top artists by number of songs (resolving album covers across
        // album.artist_id, album_artist_link, track.artist_id, and track_artist).
        let resolvedArtists = try? DatabaseManager.shared.getRepresentativeArtworkTracksByArtist(from: tracks)
        let counts = resolvedArtists?.trackCountByArtist ?? [:]
        let artistArtwork = resolvedArtists?.artworkTrackByArtist ?? [:]
        let names = (try? DatabaseManager.shared.getAllArtistNamesById()) ?? [:]
        albumArtists = names
        topArtists = counts.sorted { $0.value > $1.value }.prefix(12).compactMap { entry in
            names[entry.key].map { ShelfArtist(artist: Artist(id: entry.key, name: $0), artworkTrack: artistArtwork[entry.key]) }
        }
    }

    /// The library newest first (track ids grow with every insert).
    ///
    /// The list arrives from the database in that order already, so this is
    /// usually one pass to confirm it rather than a sort: sorting 20,000
    /// songs - twice per reload - was most of Home's main-thread time on a
    /// big library. The sort is stable, so an already-ordered list is
    /// exactly what it would return.
    private var newestFirst: [Track] {
        let ordered = zip(tracks, tracks.dropFirst()).allSatisfy { ($0.id ?? 0) >= ($1.id ?? 0) }
        return ordered ? tracks : tracks.sorted { ($0.id ?? 0) > ($1.id ?? 0) }
    }
}
