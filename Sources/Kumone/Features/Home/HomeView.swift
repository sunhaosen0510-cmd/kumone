import SwiftUI

@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()

    enum State: Equatable {
        case idle, loading, loaded
        case error(String)
    }

    /// The personalized radar family — global playlist IDs whose content is
    /// generated per logged-in account (same list YesPlayMusic special-cases).
    static let radarPlaylistIDs = [
        3_136_952_023, // 私人雷达
        2_829_883_282, // 华语私人雷达
        2_829_816_518, // 欧美私人雷达
        2_829_896_389, // 日系私人雷达
    ]

    struct RadarPlaylist: Identifiable, Hashable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }

    @Published var state: State = .idle
    @Published var recommendPlaylists: [PlaylistSummary] = []
    @Published var tasteSongs: [Track] = []
    @Published var tastePlaylists: [PlaylistSummary] = []
    @Published var tastePlaylistSeedTitle: String?
    @Published var radarPlaylists: [RadarPlaylist] = []
    @Published var toplists: [ToplistItem] = []
    @Published var newAlbums: [AlbumSummary] = []
    @Published var topArtists: [ArtistSummary] = []
    @Published var dailyFirstCover: String?
    @Published var isRefreshingTasteSongs = false
    @Published var isRefreshingTastePlaylists = false
    @Published var isReloading = false

    private var lastLoadedAt: Date?
    private var lastLoadedDay: Date?
    private var lastLikedCount = 0
    private var recommendPool: [PlaylistSummary] = []
    private var recommendCursor = 0
    private var allArtistsPool: [ArtistSummary] = []
    private var usedSeedTrackIDs: Set<Int> = []
    private var cachedRecentTracks: [Track] = []

    /// Determines whether cached Home content should silently refresh: after 30
    /// minutes, across a new calendar day (past daily 6:00 AM generation), or
    /// once the listener likes/unlikes at least 3 more songs.
    nonisolated static func shouldAutoRefresh(
        lastLoadedAt: Date?,
        lastLoadedDay: Date?,
        lastLikedCount: Int,
        currentLikedCount: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard let lastLoadedAt, let lastLoadedDay else { return true }
        if now.timeIntervalSince(lastLoadedAt) >= 30 * 60 { return true }
        if !calendar.isDate(lastLoadedDay, inSameDayAs: now) { return true }
        if abs(currentLikedCount - lastLikedCount) >= 3 { return true }
        return false
    }

    func load(loggedIn: Bool, likedCount: Int = 0) async {
        if case .loaded = state {
            if Self.shouldAutoRefresh(
                lastLoadedAt: lastLoadedAt,
                lastLoadedDay: lastLoadedDay,
                lastLikedCount: lastLikedCount,
                currentLikedCount: likedCount
            ) {
                await reload(loggedIn: loggedIn, likedCount: likedCount, silent: true)
            }
            return
        }
        await performLoad(loggedIn: loggedIn, likedCount: likedCount, showSkeleton: true)
    }

    func reload(loggedIn: Bool, likedCount: Int = 0, silent: Bool = false) async {
        guard !isReloading else { return }
        await performLoad(loggedIn: loggedIn, likedCount: likedCount, showSkeleton: !silent && state != .loaded)
    }

    private func performLoad(loggedIn: Bool, likedCount: Int, showSkeleton: Bool) async {
        isReloading = true
        defer { isReloading = false }
        cachedRecentTracks = []
        if showSkeleton {
            state = .loading
        }

        async let playlistsTask = fetchRecommendPlaylists(loggedIn: loggedIn)
        async let toplistsTask = try? MusicAPI.toplists()
        async let albumsTask = try? MusicAPI.newAlbums(limit: 20)
        async let artistsTask = try? MusicAPI.topArtists()

        let pool = await playlistsTask
        if !pool.isEmpty {
            recommendPool = pool
            recommendCursor = 0
            recommendPlaylists = Array(pool.prefix(12))
            recommendCursor = min(12, pool.count)
        }
        let fetchedToplists = (await toplistsTask ?? []).filter {
            [19_723_756, 3_779_629, 2_884_035, 3_778_678, 60198].contains($0.id)
        }
        if !fetchedToplists.isEmpty {
            toplists = fetchedToplists
        }
        let fetchedAlbums = await albumsTask ?? []
        if !fetchedAlbums.isEmpty {
            newAlbums = fetchedAlbums
        }
        let artists = await artistsTask ?? []
        if !artists.isEmpty {
            allArtistsPool = artists
            topArtists = Array(artists.shuffled().prefix(6))
        }

        if loggedIn {
            async let dailyTask = try? MusicAPI.dailyRecommendSongs()
            async let radarTask: Void = loadRadarPlaylists()
            async let tasteTask: Void = loadTasteRecommendations()
            if let daily = await dailyTask {
                dailyFirstCover = daily.first?.album.picUrl
            }
            _ = await (radarTask, tasteTask)
        } else {
            tasteSongs = []
            tastePlaylists = []
            tastePlaylistSeedTitle = nil
            radarPlaylists = []
        }

        let now = Date()
        lastLoadedAt = now
        lastLoadedDay = now
        lastLikedCount = likedCount

        if recommendPlaylists.isEmpty && newAlbums.isEmpty {
            state = .error(String(localized: "网络连接失败"))
        } else {
            state = .loaded
        }
    }

    func rotateRecommendPlaylists() {
        guard !recommendPool.isEmpty else { return }
        if recommendPool.count <= 12 {
            recommendPlaylists = recommendPool.shuffled()
            Task {
                if let extra = try? await MusicAPI.highQualityPlaylists(limit: 30).playlists, !extra.isEmpty {
                    var seen = Set(recommendPool.map(\.id))
                    let merged = extra.filter { seen.insert($0.id).inserted }
                    recommendPool.append(contentsOf: merged)
                }
            }
            return
        }
        if recommendCursor >= recommendPool.count {
            recommendPool.shuffle()
            recommendCursor = 0
        }
        let end = min(recommendCursor + 12, recommendPool.count)
        var slice = Array(recommendPool[recommendCursor..<end])
        recommendCursor = end
        if slice.count < 12 {
            let need = 12 - slice.count
            let seen = Set(slice.map(\.id))
            slice.append(contentsOf: recommendPool.filter { !seen.contains($0.id) }.prefix(need))
        }
        recommendPlaylists = slice
    }

    func rotateTopArtists() {
        guard !allArtistsPool.isEmpty else { return }
        topArtists = Array(allArtistsPool.shuffled().prefix(6))
    }

    func refreshTasteSongs() async {
        guard !isRefreshingTasteSongs else { return }
        isRefreshingTasteSongs = true
        defer { isRefreshingTasteSongs = false }
        let seeds = await pickTasteSeedTracks(count: 3)
        let songs = await fetchSimilarSongMix(seeds: seeds)
        if !songs.isEmpty {
            tasteSongs = songs
        }
    }

    func refreshTastePlaylists() async {
        guard !isRefreshingTastePlaylists else { return }
        isRefreshingTastePlaylists = true
        defer { isRefreshingTastePlaylists = false }
        let seeds = await pickTasteSeedTracks(count: 3)
        await fetchSimilarPlaylistShelf(seeds: seeds)
    }

    private func loadTasteRecommendations() async {
        let seeds = await pickTasteSeedTracks(count: 3)
        async let songsTask = fetchSimilarSongMix(seeds: seeds)
        async let playlistsTask: Void = fetchSimilarPlaylistShelf(seeds: seeds)
        let songs = await songsTask
        if !songs.isEmpty {
            tasteSongs = songs
        }
        await playlistsTask
    }

    /// Samples up to `count` seed tracks from the user's liked songs and recent
    /// plays, rotating away from seeds already shown in the current session.
    private func pickTasteSeedTracks(count: Int) async -> [(id: Int, name: String?)] {
        if cachedRecentTracks.isEmpty {
            cachedRecentTracks = (try? await MusicAPI.recentSongs(limit: 40).map(\.song)) ?? []
        }
        let recentByID = Dictionary(
            cachedRecentTracks.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let likedIDs = Array(AccountStore.shared.likedTrackIDs)

        var candidateIDs: [Int] = []
        var seen = Set<Int>()
        for id in likedIDs.shuffled() where seen.insert(id).inserted {
            candidateIDs.append(id)
        }
        for track in cachedRecentTracks.shuffled() where seen.insert(track.id).inserted {
            candidateIDs.append(track.id)
        }
        guard !candidateIDs.isEmpty else { return [] }

        var freshPool = candidateIDs.filter { !usedSeedTrackIDs.contains($0) }
        if freshPool.count < count {
            usedSeedTrackIDs.removeAll()
            freshPool = candidateIDs
        }

        let picked = Array(freshPool.prefix(count))
        usedSeedTrackIDs.formUnion(picked)

        let missingNameIDs = picked.filter { recentByID[$0] == nil }
        var resolvedNames = recentByID
        if !missingNameIDs.isEmpty,
           let details = try? await MusicAPI.songDetails(ids: missingNameIDs) {
            for song in details.songs {
                resolvedNames[song.id] = song.name
            }
        }
        return picked.map { ($0, resolvedNames[$0]) }
    }

    private func fetchSimilarSongMix(seeds: [(id: Int, name: String?)]) async -> [Track] {
        let seedIDs = Set(seeds.map(\.id))
        let collected = await withTaskGroup(of: [Track].self) { group in
            for seed in seeds.prefix(3) {
                group.addTask {
                    (try? await MusicAPI.similarSongs(id: seed.id, limit: 15)) ?? []
                }
            }
            group.addTask {
                (try? await MusicAPI.personalFM()) ?? []
            }
            var all: [Track] = []
            for await batch in group {
                all.append(contentsOf: batch)
            }
            return all
        }
        var seen = seedIDs
        let deduped = collected.filter { $0.id > 0 && seen.insert($0.id).inserted }
        return Array(deduped.shuffled().prefix(12))
    }

    private func fetchSimilarPlaylistShelf(seeds: [(id: Int, name: String?)]) async {
        for seed in seeds {
            guard let lists = try? await MusicAPI.similarPlaylists(songID: seed.id, limit: 12),
                  !lists.isEmpty else { continue }
            tastePlaylists = lists
            tastePlaylistSeedTitle = seed.name
            return
        }
    }

    private func loadRadarPlaylists() async {
        let briefs = await withTaskGroup(of: (Int, MusicAPI.PlaylistBrief.Body?).self) { group in
            for id in Self.radarPlaylistIDs {
                group.addTask {
                    (id, try? await MusicAPI.playlistBrief(id: id))
                }
            }
            var byID: [Int: MusicAPI.PlaylistBrief.Body] = [:]
            for await (id, brief) in group {
                if let brief { byID[id] = brief }
            }
            return byID
        }
        radarPlaylists = Self.radarPlaylistIDs.compactMap { id in
            guard let brief = briefs[id] else { return nil }
            // Names arrive as "今天从《…》听起|私人雷达" — split into title/subtitle.
            let parts = (brief.name ?? "").components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : (brief.name ?? String(localized: "雷达歌单"))
            let subtitle = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return RadarPlaylist(id: id, title: title, subtitle: subtitle, coverURL: brief.coverImgUrl)
        }
    }

    private func fetchRecommendPlaylists(loggedIn: Bool) async -> [PlaylistSummary] {
        if loggedIn {
            async let recommend = try? MusicAPI.recommendResource()
            async let personalized = try? MusicAPI.personalizedPlaylists(limit: 40)
            let head = await recommend ?? []
            let tail = (await personalized ?? []).shuffled()
            var seen = Set<Int>()
            return (head + tail).filter { seen.insert($0.id).inserted }
        }
        return ((try? await MusicAPI.personalizedPlaylists(limit: 40)) ?? []).shuffled()
    }
}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @StateObject private var model = HomeViewModel.shared

    var body: some View {
        ScrollView {
            switch model.state {
            case .idle, .loading:
                loadingBody
            case .error(let message):
                ErrorStateView(message: message) {
                    Task {
                        await model.reload(
                            loggedIn: account.isLoggedIn,
                            likedCount: account.likedTrackIDs.count
                        )
                    }
                }
                .frame(minHeight: 400)
            case .loaded:
                loadedBody
            }
        }
        .navigationTitle("推荐")
        .refreshable {
            await model.reload(
                loggedIn: account.isLoggedIn,
                likedCount: account.likedTrackIDs.count,
                silent: true
            )
        }
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task {
                        await model.reload(
                            loggedIn: account.isLoggedIn,
                            likedCount: account.likedTrackIDs.count,
                            silent: true
                        )
                    }
                } label: {
                    if model.isReloading {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(model.isReloading)
                .accessibilityLabel("刷新推荐")
            }
        }
        #endif
        .task(id: account.isLoggedIn) {
            await model.load(
                loggedIn: account.isLoggedIn,
                likedCount: account.likedTrackIDs.count
            )
        }
        .onAppear {
            Task {
                await model.load(
                    loggedIn: account.isLoggedIn,
                    likedCount: account.likedTrackIDs.count
                )
            }
        }
    }

    private var loadingBody: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(0..<3, id: \.self) { _ in
                        SkeletonView(cornerRadius: Theme.Radius.large)
                            .frame(width: 230, height: 132)
                    }
                }
            }
            SkeletonShelf()
            SkeletonShelf()
        }
        .padding(Theme.Layout.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var loadedBody: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            // Anonymous users go straight to recommended playlists;
            // the login entry lives in the sidebar / 我的 tab only.
            if account.isLoggedIn {
                featureCards
                    .padding(.top, 8)
            }

            if account.isLoggedIn, !model.tasteSongs.isEmpty {
                tasteSongsSection
            }

            if account.isLoggedIn, !model.tastePlaylists.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    homeActionHeader(
                        title: model.tastePlaylistSeedTitle.map { "因为你喜欢《\($0)》" } ?? "相似品味歌单",
                        isRefreshing: model.isRefreshingTastePlaylists
                    ) {
                        Task { await model.refreshTastePlaylists() }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(model.tastePlaylists) { playlist in
                                playlistCard(playlist)
                            }
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .frame(height: Theme.Layout.coverShelfHeight)
                    }
                    .shelfEdgeClip()
                }
            }

            if !model.recommendPlaylists.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    homeActionHeader(title: "推荐歌单", isRefreshing: false) {
                        model.rotateRecommendPlaylists()
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(Array(model.recommendPlaylists.prefix(12).enumerated()), id: \.element.id) { index, playlist in
                                playlistCard(playlist)
                                    .staggeredAppearance(index: index, id: "home-rec-\(playlist.id)")
                            }
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .frame(height: Theme.Layout.coverShelfHeight)
                    }
                    .shelfEdgeClip()
                }
            }

            if !model.radarPlaylists.isEmpty {
                Shelf(title: "雷达歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(model.radarPlaylists) { radar in
                        NavigationLink(value: Destination.radarPlaylist(radar.id)) {
                            CoverCardBody(
                                coverURL: radar.coverURL?.resizedImageURL(384),
                                title: radar.title,
                                subtitle: radar.subtitle,
                                titleLineLimit: Theme.Layout.shelfTitleLineLimit
                            ) {
                                playPlaylist(radar.id)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !model.toplists.isEmpty {
                Shelf(title: "排行榜", seeAll: nil, rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(model.toplists) { toplist in
                        NavigationLink(value: Destination.playlist(toplist.id)) {
                            toplistCard(toplist)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !model.newAlbums.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: "新碟上架")
                        .padding(.horizontal, Theme.Layout.contentInset)
                    GeometryReader { geometry in
                        let size = Theme.Layout.fittedShelfCardSize(availableWidth: geometry.size.width, leadingInset: Theme.Layout.contentInset)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 16) {
                                ForEach(model.newAlbums) { album in
                                    albumCard(album, size: size)
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                            .frame(height: Theme.Layout.coverShelfHeight)
                        }
                        .shelfEdgeClip()
                    }
                    .frame(height: Theme.Layout.coverShelfHeight)
                }
            }

            if !model.topArtists.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    homeActionHeader(title: "推荐歌手", isRefreshing: false) {
                        model.rotateTopArtists()
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(model.topArtists) { artist in
                                artistCard(artist)
                            }
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        .frame(height: Theme.Layout.artistShelfHeight)
                    }
                    .shelfEdgeClip()
                }
            }

            PlayerClearanceSpacer()
        }
        .padding(.top, Theme.Layout.pageTopPadding)
        .padding(.bottom, Theme.Layout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Dynamic taste recommendations

    private var tasteSongsSection: some View {
        let columns: [[Track]] = stride(from: 0, to: model.tasteSongs.count, by: 3).map { start in
            Array(model.tasteSongs[start..<min(start + 3, model.tasteSongs.count)])
        }

        return VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("猜你喜欢")
                        .font(.title2.weight(.semibold))
                    Text("根据你的红心与常听动态生成")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    player.play(tracks: model.tasteSongs, source: .none)
                } label: {
                    Label("播放", systemImage: "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Task { await model.refreshTasteSongs() }
                } label: {
                    HStack(spacing: 4) {
                        if model.isRefreshingTasteSongs {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text("换一批")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.isRefreshingTasteSongs)
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(group) { track in
                                tasteSongRow(track)
                            }
                        }
                        .frame(width: 286, alignment: .leading)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
            .shelfEdgeClip()
        }
    }

    private func tasteSongRow(_ track: Track) -> some View {
        Button {
            player.play(tracks: model.tasteSongs, source: .none, startAt: track)
        } label: {
            HStack(spacing: 11) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128))
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    )
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(track.name)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(player.currentTrack?.id == track.id ? Theme.accent : .primary)
                            .lineLimit(1)
                        if track.fee == 1 {
                            VIPBadge()
                        }
                    }
                    Text(track.artistNames)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "play.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func homeActionHeader(
        title: String,
        isRefreshing: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.title2.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(action: action) {
                HStack(spacing: 4) {
                    if isRefreshing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text("换一批")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isRefreshing)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - Feature cards

    private var featureCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
                if account.isLoggedIn {
                    NavigationLink(value: Destination.daily) {
                        FeatureCard(
                            title: "每日推荐",
                            subtitle: "根据你的口味生成",
                            icon: "calendar",
                            coverURL: model.dailyFirstCover?.resizedImageURL(512),
                            showsDate: true
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        player.startFM()
                    } label: {
                        FeatureCard(
                            title: "私人漫游",
                            subtitle: "从喜欢的歌开始漫游",
                            icon: "wave.3.right.circle.fill",
                            gradient: [Color(red: 0.16, green: 0.20, blue: 0.42),
                                       Color(red: 0.36, green: 0.24, blue: 0.62)]
                        )
                    }
                    .buttonStyle(.interactiveCard)

                    Button {
                        startHeartbeatMode()
                    } label: {
                        FeatureCard(
                            title: "心动模式",
                            subtitle: "你的红心歌曲和相似推荐",
                            icon: "heart.circle.fill",
                            gradient: [Color(red: 0.85, green: 0.19, blue: 0.41),
                                       Color(red: 0.98, green: 0.42, blue: 0.34)]
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
            }
            .padding(.vertical, 6)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
    }

    private func startHeartbeatMode() {
        guard let likedList = account.likedSongsPlaylist else { return }
        Task {
            guard let seed = account.likedTrackIDs.randomElement() else {
                ToastCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"))
                return
            }
            do {
                let tracks = try await MusicAPI.intelligenceList(songID: seed, playlistID: likedList.id)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(likedList.id),
                            context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Cards

    private func playlistCard(_ playlist: PlaylistSummary) -> some View {
        NavigationLink(value: Destination.playlist(playlist.id)) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.copywriter,
                playCount: playlist.playCount,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit
            ) {
                playPlaylist(playlist.id)
            }
        }
        .buttonStyle(.plain)
    }

    private func albumCard(_ album: AlbumSummary, size: CGFloat) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName,
                size: size,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit
            ) {
                Task {
                    if let detail = try? await MusicAPI.album(id: album.id) {
                        player.play(tracks: detail.songs, source: .album(album.id),
                                    context: .album(id: album.id, name: album.name))
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func artistCard(_ artist: ArtistSummary) -> some View {
        NavigationLink(value: Destination.artist(artist.id)) {
            VStack(spacing: 10) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                    .frame(width: 128, height: 128)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: 140)
        }
        .buttonStyle(.plain)
    }

    private func toplistCard(_ toplist: ToplistItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(384))
                    .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                Text(toplist.updateFrequency ?? "")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(8)
            }
            .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
            Text(toplist.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: Theme.Layout.cardSize, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await MusicAPI.playlistDetail(id: id) else { return }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
            }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}

// MARK: - Feature card

struct FeatureCard: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let icon: String
    var coverURL: URL?
    var gradient: [Color] = [Color(red: 0.75, green: 0.16, blue: 0.22),
                             Color(red: 0.95, green: 0.35, blue: 0.28)]
    var showsDate = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let coverURL {
                CachedAsyncImage(url: coverURL)
                    .frame(width: 230, height: 132)
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.68)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [.white.opacity(0.18), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 220)
            }

            VStack(alignment: .leading, spacing: 3) {
                ZStack {
                    Image(systemName: icon)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white)
                    if showsDate {
                        Text("\(Calendar.current.component(.day, from: .now))")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(y: 3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(14)
            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        }
        .frame(width: 230, height: 132)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
    }
}

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var titleLineLimit = 2
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(8)
                    }
                }

            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(titleLineLimit)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            }
        }
        .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if flexibleWidth {
            CachedAsyncImage(url: coverURL)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
        } else {
            CachedAsyncImage(url: coverURL)
                .frame(width: size, height: size)
        }
    }
}
