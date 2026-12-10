import Foundation

actor BilibiliSessionStore {
    static let shared = BilibiliSessionStore()

    private var cachedBuvid3: String?
    private var fetchedAt: Date?
    private let ttl: TimeInterval = 6 * 3_600

    func buvid3(using httpClient: AudioSourceClient) async throws -> String {
        if let cachedBuvid3, let fetchedAt, Date().timeIntervalSince(fetchedAt) < ttl {
            return cachedBuvid3
        }
        let data = try await httpClient.data(
            from: "https://api.bilibili.com/x/frontend/finger/spi",
            source: .bilibili,
            operation: "buvid",
            userAgent: BilibiliAudioSourceProvider.userAgent,
            headers: ["Referer": BilibiliAudioSourceProvider.referer],
            timeoutInterval: 3.5
        )
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObject = object["data"] as? [String: Any],
              let b3 = dataObject["b_3"] as? String,
              !b3.isEmpty
        else { throw AudioSourceProviderError.invalidResponse }

        cachedBuvid3 = b3
        fetchedAt = Date()
        return b3
    }

    func reset() {
        cachedBuvid3 = nil
        fetchedAt = nil
    }
}

struct BilibiliAudioSourceProvider: AudioSourceProvider {
    let id: AudioSourceID = .bilibili
    let displayName = AudioSourceID.bilibili.displayName

    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    static let referer = "https://www.bilibili.com/"

    private let httpClient: AudioSourceClient
    private let sessionStore: BilibiliSessionStore

    init(
        httpClient: AudioSourceClient = .shared,
        sessionStore: BilibiliSessionStore = .shared
    ) {
        self.httpClient = httpClient
        self.sessionStore = sessionStore
    }

    func resolve(track: Track, context: AudioSourceResolveContext) async throws -> ResolvedAudioSource? {
        let buvid3 = try await sessionStore.buvid3(using: httpClient)
        let requestHeaders = [
            "Referer": Self.referer,
            "Cookie": "buvid3=\(buvid3)"
        ]

        let query = AudioSourceTrackMatcher.keyword(for: track)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let searchURL = "https://api.bilibili.com/x/web-interface/search/type"
            + "?search_type=video&keyword=\(query)&page=1&page_size=12"

        let searchData = try await httpClient.data(
            from: searchURL,
            source: id,
            operation: "search",
            userAgent: Self.userAgent,
            headers: requestHeaders,
            timeoutInterval: 3.5
        )

        guard let searchObj = try JSONSerialization.jsonObject(with: searchData) as? [String: Any],
              let code = searchObj["code"] as? Int, code == 0,
              let dataObj = searchObj["data"] as? [String: Any],
              let results = dataObj["result"] as? [[String: Any]]
        else { return nil }

        let candidates = results.compactMap { item -> Candidate? in
            guard let bvid = item["bvid"] as? String, !bvid.isEmpty,
                  let title = item["title"] as? String,
                  let durationMS = Self.parseDurationMS(item["duration"])
            else { return nil }
            let author = item["author"] as? String ?? ""
            guard let score = AudioSourceTrackMatcher.scoreVideo(
                track: track,
                videoTitle: title,
                author: author,
                durationMS: durationMS,
                maxDurationDeltaMS: 10_000
            ) else { return nil }

            return Candidate(bvid: bvid, durationMS: durationMS, score: score)
        }
        .sorted { $0.score > $1.score }

        for candidate in candidates.prefix(2) {
            guard !Task.isCancelled else { return nil }
            if let resolved = await resolveDashAudio(
                bvid: candidate.bvid,
                expectedTrackDurationMS: track.durationMS,
                preferredQuality: context.preferredQuality,
                headers: requestHeaders
            ) {
                return resolved
            }
        }
        return nil
    }

    private func resolveDashAudio(
        bvid: String,
        expectedTrackDurationMS: Int,
        preferredQuality: AudioQuality,
        headers: [String: String]
    ) async -> ResolvedAudioSource? {
        let viewURL = "https://api.bilibili.com/x/web-interface/view?bvid=\(bvid)"
        guard let viewData = try? await httpClient.data(
            from: viewURL,
            source: id,
            operation: "view",
            userAgent: Self.userAgent,
            headers: headers,
            timeoutInterval: 3.0
        ) else { return nil }

        guard let viewObj = try? JSONSerialization.jsonObject(with: viewData) as? [String: Any],
              let viewCode = viewObj["code"] as? Int, viewCode == 0,
              let viewInfo = viewObj["data"] as? [String: Any]
        else { return nil }

        let cid: Int? = (viewInfo["cid"] as? Int)
            ?? ((viewInfo["pages"] as? [[String: Any]])?.first?["cid"] as? Int)
        guard let cid, cid > 0 else { return nil }

        let actualDurationSeconds = viewInfo["duration"] as? Int
        let resolvedDurationMS = actualDurationSeconds.map { $0 * 1_000 }
        guard AudioSourceTrackMatcher.isAcceptableResolvedDuration(
            trackDurationMS: expectedTrackDurationMS,
            resolvedDurationMS: resolvedDurationMS
        ) else { return nil }

        let playURL = "https://api.bilibili.com/x/player/playurl"
            + "?bvid=\(bvid)&cid=\(cid)&qn=80&fnval=16&fnver=0&fourk=1"
        guard let playData = try? await httpClient.data(
            from: playURL,
            source: id,
            operation: "playurl",
            userAgent: Self.userAgent,
            headers: headers,
            timeoutInterval: 3.0
        ) else { return nil }

        guard let playObj = try? JSONSerialization.jsonObject(with: playData) as? [String: Any],
              let playCode = playObj["code"] as? Int, playCode == 0,
              let dataObj = playObj["data"] as? [String: Any],
              let dash = dataObj["dash"] as? [String: Any]
        else { return nil }

        guard let selected = Self.selectBestDashAudio(from: dash, preferredQuality: preferredQuality) else {
            return nil
        }

        let playbackHeaders = [
            "Referer": Self.referer,
            "User-Agent": Self.userAgent
        ]

        return ResolvedAudioSource(
            id: id,
            displayName: displayName,
            url: selected.url,
            headers: playbackHeaders,
            qualityLevel: selected.qualityLevel,
            bitrateKbps: selected.bitrateKbps,
            // Bilibili DASH audio (.m4s) is fragmented MP4 (`ftyp+moov+sidx+moof+mdat`);
            // declaring `.mp4` (`public.mpeg-4`) prevents AVPlayer from stopping at the
            // first fragment boundary as happens when labeled `com.apple.m4a-audio`.
            fileExtension: "mp4",
            durationMS: resolvedDurationMS
        )
    }

    static func selectBestDashAudio(
        from dash: [String: Any],
        preferredQuality: AudioQuality
    ) -> DashAudioSelection? {
        var tracks: [DashAudioSelection] = []

        if preferredQuality.qualityRank >= AudioQuality.lossless.qualityRank,
           let flacObj = dash["flac"] as? [String: Any],
           let audioObj = flacObj["audio"] as? [String: Any],
           let parsed = parseDashStream(audioObj, isFlac: true) {
            tracks.append(parsed)
        }

        if let audioList = dash["audio"] as? [[String: Any]] {
            for item in audioList {
                if let parsed = parseDashStream(item, isFlac: false) {
                    tracks.append(parsed)
                }
            }
        }

        guard !tracks.isEmpty else { return nil }
        return tracks.max { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return (lhs.bitrateKbps ?? 0) < (rhs.bitrateKbps ?? 0)
        }
    }

    /// Prefers official standard-port (:443) `upos-*.bilivideo.com` CDN mirrors
    /// over P2P / non-standard port (:8082) `mcdn.bilivideo.cn` / `szbdyd.com`
    /// edge nodes that frequently stall or get dropped by routers and proxies.
    static func preferredCDNURL(from item: [String: Any]) -> URL? {
        var rawCandidates: [String] = []
        if let backups = item["backupUrl"] as? [String] {
            rawCandidates.append(contentsOf: backups)
        }
        if let backups = item["backup_url"] as? [String] {
            rawCandidates.append(contentsOf: backups)
        }
        if let base = item["baseUrl"] as? String {
            rawCandidates.append(base)
        }
        if let base = item["base_url"] as? String {
            rawCandidates.append(base)
        }

        let urls = rawCandidates.compactMap { raw -> URL? in
            let upgraded = raw.replacingOccurrences(of: "http://", with: "https://")
            return URL(string: upgraded)
        }
        guard !urls.isEmpty else { return nil }

        return urls.max { lhs, rhs in
            cdnPreferenceScore(lhs) < cdnPreferenceScore(rhs)
        }
    }

    private static func cdnPreferenceScore(_ url: URL) -> Int {
        let host = (url.host ?? "").lowercased()
        let isNonStandardPort = (url.port != nil && url.port != 443 && url.port != 80)
        let isP2PNode = host.contains("mcdn.bilivideo") || host.contains("szbdyd.com") || host.hasPrefix("xy")
        if !isP2PNode && !isNonStandardPort && host.contains("upos-") {
            // Tencent COS, Alibaba, and HWB edge mirrors consistently show lower
            // first-byte latency than generic Huawei (`mirrorhw`) nodes.
            if host.contains("mirrorcos")
                || host.contains("mirrorali")
                || host.contains("mirrorhwb")
                || host.contains("mirrorbs") {
                return 120
            }
            return 95
        }
        if !isP2PNode && !isNonStandardPort {
            return 70
        }
        if !isNonStandardPort {
            return 30
        }
        return 10
    }

    private static func parseDashStream(_ item: [String: Any], isFlac: Bool) -> DashAudioSelection? {
        guard let url = preferredCDNURL(from: item) else { return nil }

        let streamID = item["id"] as? Int ?? 0
        let bandwidth = item["bandwidth"] as? Int ?? 0
        let bitrateKbps: Int? = {
            if bandwidth > 0 { return max(32, bandwidth / 1_000) }
            switch streamID {
            case 30251: return 1_000
            case 30280: return 192
            case 30232: return 132
            case 30216: return 64
            default: return nil
            }
        }()

        let qualityLevel: String
        let priority: Int
        if isFlac || streamID == 30251 {
            qualityLevel = AudioQuality.lossless.rawValue
            priority = 400
        } else {
            qualityLevel = ResolvedAudioSource.inferredQualityLevel(
                bitrateKbps: bitrateKbps,
                fileExtension: "mp4"
            ) ?? AudioQuality.higher.rawValue
            switch streamID {
            case 30280: priority = 300
            case 30232: priority = 200
            case 30216: priority = 100
            default: priority = 150
            }
        }

        return DashAudioSelection(
            url: url,
            bitrateKbps: bitrateKbps,
            qualityLevel: qualityLevel,
            priority: priority
        )
    }

    static func parseDurationMS(_ value: Any?) -> Int? {
        if let seconds = value as? Int, seconds > 0 {
            return seconds * 1_000
        }
        guard let text = value as? String else { return nil }
        let parts = text.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2:
            let total = parts[0] * 60 + parts[1]
            return total > 0 ? total * 1_000 : nil
        case 3:
            let total = parts[0] * 3_600 + parts[1] * 60 + parts[2]
            return total > 0 ? total * 1_000 : nil
        default:
            return nil
        }
    }

    struct DashAudioSelection: Sendable {
        let url: URL
        let bitrateKbps: Int?
        let qualityLevel: String
        let priority: Int
    }

    private struct Candidate {
        let bvid: String
        let durationMS: Int
        let score: Int
    }
}
