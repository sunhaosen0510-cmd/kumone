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
            timeoutInterval: 6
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

        let wantsHigh = context.preferredQuality.qualityRank >= AudioQuality.higher.qualityRank

        for candidate in candidates.prefix(8) {
            guard !Task.isCancelled else { return nil }
            if wantsHigh,
               let high = await resolveHighBitrate(rid: candidate.rid, durationMS: candidate.durationMS) {
                return high
            }
            if let standard = await resolveStandard(rid: candidate.rid, durationMS: candidate.durationMS) {
                return standard
            }
        }
        return nil
    }

    private func resolveHighBitrate(rid: String, durationMS: Int) async -> ResolvedAudioSource? {
        let convertURL = "https://antiserver.kuwo.cn/anti.s?type=convert_url3&rid=\(rid)&br=320kmp3"
        guard let body = try? await httpClient.data(
            from: convertURL,
            source: id,
            operation: "resolve-stream-320",
            userAgent: "okhttp/3.10.0",
            timeoutInterval: 3.5
        ) else { return nil }

        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let code = object["code"] as? Int, code == 200,
              let urlString = object["url"] as? String,
              let url = URL(string: urlString),
              !Self.isPlaceholder(url)
        else { return nil }

        return ResolvedAudioSource(
            id: id,
            displayName: displayName,
            url: url,
            qualityLevel: AudioQuality.exhigh.rawValue,
            bitrateKbps: 320,
            fileExtension: url.pathExtension.isEmpty ? "mp3" : url.pathExtension.lowercased(),
            durationMS: durationMS
        )
    }

    private func resolveStandard(rid: String, durationMS: Int) async -> ResolvedAudioSource? {
        let convertURL = "https://antiserver.kuwo.cn/anti.s?type=convert_url&format=mp3&response=url&rid=MUSIC_\(rid)"
        guard let body = try? await httpClient.data(
            from: convertURL,
            source: id,
            operation: "resolve-stream",
            userAgent: "okhttp/3.10.0",
            timeoutInterval: 4.5
        ) else { return nil }

        guard let text = String(data: body, encoding: .utf8),
              let range = text.range(of: #"http[^\s$"]+"#, options: .regularExpression),
              let url = URL(string: String(text[range])),
              !Self.isPlaceholder(url)
        else { return nil }

        return ResolvedAudioSource(
            id: id,
            displayName: displayName,
            url: url,
            qualityLevel: AudioQuality.standard.rawValue,
            bitrateKbps: 128,
            fileExtension: url.pathExtension.isEmpty ? "mp3" : url.pathExtension.lowercased(),
            durationMS: durationMS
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
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    private struct Candidate {
        let rid: String
        let durationMS: Int
        let score: Int
    }
}
