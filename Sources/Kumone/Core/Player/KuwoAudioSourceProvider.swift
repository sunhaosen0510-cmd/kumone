import Foundation

struct KuwoAudioSourceProvider: AudioSourceProvider {
    let id: AudioSourceID = .kuwo
    let displayName = AudioSourceID.kuwo.displayName

    private let httpClient: AudioSourceClient

    init(httpClient: AudioSourceClient = .shared) {
        self.httpClient = httpClient
    }

    func resolve(track: Track, context: AudioSourceResolveContext) async throws -> ResolvedAudioSource? {
        let query = AudioSourceTrackMatcher.keyword(for: track)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let searchURL = "https://search.kuwo.cn/r.s?&correct=1&vipver=1&stype=comprehensive&encoding=utf8"
            + "&rformat=json&mobi=1&show_copyright_off=1&searchapi=6&all=\(query)"
        let data = try await httpClient.data(
            from: searchURL,
            source: id,
            operation: "search",
            timeoutInterval: 3.5
        )
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = object["content"] as? [[String: Any]],
              content.count >= 2,
              let musicPage = content[1]["musicpage"] as? [String: Any],
              let songs = musicPage["abslist"] as? [[String: Any]]
        else { throw AudioSourceProviderError.invalidResponse }

        let candidates = songs.compactMap { item -> Candidate? in
            guard let musicRID = item["MUSICRID"] as? String,
                  let rid = musicRID.components(separatedBy: "_").last,
                  !rid.isEmpty,
                  let rawTitle = item["SONGNAME"] as? String,
                  let rawArtist = item["ARTIST"] as? String
            else { return nil }

            let title = Self.decodeHTMLEntities(rawTitle)
            let artist = Self.decodeHTMLEntities(rawArtist)
            let durationSeconds = Int((item["DURATION"] as? String) ?? "") ?? (item["DURATION"] as? Int ?? 0)
            guard let score = AudioSourceTrackMatcher.score(
                track: track,
                title: title,
                artist: artist,
                durationMS: durationSeconds * 1_000,
                maxDurationDeltaMS: 8_000
            ) else { return nil }

            return Candidate(rid: rid, durationMS: durationSeconds * 1_000, score: score)
        }
        .sorted { $0.score > $1.score }

        let topCandidates = Array(candidates.prefix(4))
        guard !topCandidates.isEmpty else { return nil }

        // Probe top candidates concurrently and reject both 11s voice placeholders
        // (`/nf/resource/`) and disguised 60s VIP trial clips (~960 KB for 4m songs).
        return await withTaskGroup(of: (Int, ResolvedAudioSource?).self) { group in
            for (index, candidate) in topCandidates.enumerated() {
                group.addTask {
                    let resolved = await self.resolveFullStream(for: candidate, track: track)
                    return (index, resolved)
                }
            }

            var matches: [(Int, ResolvedAudioSource)] = []
            for await (index, resolved) in group {
                if let resolved {
                    matches.append((index, resolved))
                    if index == 0 {
                        group.cancelAll()
                        return resolved
                    }
                }
            }
            return matches.min(by: { $0.0 < $1.0 })?.1
        }
    }

    private func resolveFullStream(for candidate: Candidate, track: Track) async -> ResolvedAudioSource? {
        let convertURL = "https://antiserver.kuwo.cn/anti.s?type=convert_url&format=mp3&response=url&rid=MUSIC_\(candidate.rid)"
        guard let body = try? await httpClient.data(
            from: convertURL,
            source: id,
            operation: "resolve-stream",
            userAgent: "okhttp/3.10.0",
            timeoutInterval: 3.0
        ) else { return nil }

        guard let text = String(data: body, encoding: .utf8),
              let range = text.range(of: #"http[^\s$"]+"#, options: .regularExpression),
              let url = URL(string: String(text[range])),
              !Self.isPlaceholder(url)
        else { return nil }

        // Verify actual Content-Length via fast HEAD so Kuwo's 60-second VIP
        // previews (e.g. ~961 KB for a 4-minute song) are rejected before playback.
        let byteCount = await httpClient.headContentLength(
            for: url,
            source: id,
            operation: "verify-size",
            timeoutInterval: 2.5
        )
        if let byteCount {
            guard byteCount != Self.placeholderByteCount,
                  AudioSourceTrackMatcher.isAcceptableFileSize(
                    trackDurationMS: track.durationMS,
                    byteCount: byteCount
                  )
            else { return nil }
        }

        return ResolvedAudioSource(
            id: id,
            displayName: displayName,
            url: url,
            qualityLevel: AudioQuality.standard.rawValue,
            bitrateKbps: 128,
            fileExtension: url.pathExtension.isEmpty ? "mp3" : url.pathExtension.lowercased(),
            byteCount: byteCount,
            durationMS: candidate.durationMS
        )
    }

    /// The clip lives under `/nf/resource/`; real songs are served from
    /// `/resource/` without the prefix.
    static func isPlaceholder(_ url: URL) -> Bool {
        url.path.contains("/nf/resource/")
    }

    /// The size of that clip, `nf/resource/n1/69/32/588957081.mp3`, to
    /// recognise copies cached before it was turned away.
    static let placeholderByteCount: Int64 = 181_521

    static func decodeHTMLEntities(_ value: String) -> String {
        AudioSourceTrackMatcher.decodeHTMLEntities(value)
    }

    private struct Candidate {
        let rid: String
        let durationMS: Int
        let score: Int
    }
}
