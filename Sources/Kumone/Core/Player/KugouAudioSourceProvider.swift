import CryptoKit
import Foundation

struct KugouAudioSourceProvider: AudioSourceProvider {
    let id: AudioSourceID = .kugou
    let displayName = AudioSourceID.kugou.displayName

    private let httpClient: AudioSourceClient

    init(httpClient: AudioSourceClient = .shared) {
        self.httpClient = httpClient
    }

    func resolve(track: Track, context: AudioSourceResolveContext) async throws -> ResolvedAudioSource? {
        let query = AudioSourceTrackMatcher.keyword(for: track)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let searchURL = "http://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=\(query)&page=1&pagesize=12"
        let data = try await httpClient.data(
            from: searchURL,
            source: id,
            operation: "search",
            timeoutInterval: 3.5
        )
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObject = object["data"] as? [String: Any],
              let info = dataObject["info"] as? [[String: Any]]
        else { throw AudioSourceProviderError.invalidResponse }

        let wantsLossless = context.preferredQuality.qualityRank >= AudioQuality.lossless.qualityRank
        let wantsHigh = context.preferredQuality.qualityRank >= AudioQuality.higher.qualityRank

        let candidates = info.compactMap { item -> Candidate? in
            guard let title = item["songname"] as? String,
                  let artist = item["singername"] as? String,
                  let duration = item["duration"] as? Int,
                  let baseScore = AudioSourceTrackMatcher.score(
                    track: track,
                    title: title,
                    artist: artist,
                    durationMS: duration * 1_000,
                    maxDurationDeltaMS: 8_000
                  )
            else { return nil }

            let sqHash = Self.nonEmptyHash(item["sqhash"] as? String)
            let highHash = Self.nonEmptyHash(item["320hash"] as? String)
            let stdHash = Self.nonEmptyHash(item["hash"] as? String)
            let hashes = Self.orderedHashes(
                sqHash: sqHash,
                highHash: highHash,
                standardHash: stdHash,
                preferredQuality: context.preferredQuality
            )
            guard !hashes.isEmpty else { return nil }

            let albumID = (item["album_id"] as? String) ?? String(item["album_id"] as? Int ?? 0)
            var totalScore = baseScore
            if wantsLossless, sqHash != nil { totalScore += 15 }
            if wantsHigh, highHash != nil { totalScore += 8 }

            return Candidate(
                hashes: hashes,
                albumID: albumID,
                durationMS: duration * 1_000,
                score: totalScore
            )
        }
        .sorted { $0.score > $1.score }

        let topCandidates = Array(candidates.prefix(3))
        guard !topCandidates.isEmpty else { return nil }

        // Probe top 3 candidates concurrently (instead of serial loop) so locked
        // primary entries never delay alternate free FLAC/320k copies.
        return await withTaskGroup(of: (Int, ResolvedAudioSource?).self) { group in
            for (rankIndex, candidate) in topCandidates.enumerated() {
                group.addTask {
                    let resolved = await self.resolveBestHash(for: candidate, track: track)
                    return (rankIndex, resolved)
                }
            }

            var best: (rankIndex: Int, source: ResolvedAudioSource)?
            for await (rankIndex, resolved) in group {
                guard let resolved else { continue }
                if let current = best {
                    if resolved.qualityRank > current.source.qualityRank
                        || (resolved.qualityRank == current.source.qualityRank && rankIndex < current.rankIndex) {
                        best = (rankIndex, resolved)
                    }
                } else {
                    best = (rankIndex, resolved)
                }
                if resolved.qualityRank >= min(context.preferredQuality.qualityRank, AudioQuality.lossless.qualityRank) {
                    group.cancelAll()
                    return resolved
                }
            }
            return best?.source
        }
    }

    private func resolveBestHash(for candidate: Candidate, track: Track) async -> ResolvedAudioSource? {
        if candidate.hashes.count == 1, let only = candidate.hashes.first {
            return await resolveStream(hashSpec: only, albumID: candidate.albumID, track: track)
        }

        return await withTaskGroup(of: (Int, ResolvedAudioSource?).self) { group in
            for (index, hashSpec) in candidate.hashes.enumerated() {
                group.addTask {
                    let result = await self.resolveStream(
                        hashSpec: hashSpec,
                        albumID: candidate.albumID,
                        track: track
                    )
                    return (index, result)
                }
            }

            var results: [(Int, ResolvedAudioSource)] = []
            for await (index, resolved) in group {
                if let resolved {
                    results.append((index, resolved))
                    if index == 0 {
                        group.cancelAll()
                        return resolved
                    }
                }
            }
            return results.min(by: { $0.0 < $1.0 })?.1
        }
    }

    private func resolveStream(
        hashSpec: HashSpec,
        albumID: String,
        track: Track
    ) async -> ResolvedAudioSource? {
        let key = Insecure.MD5.hash(data: Data("\(hashSpec.hash)kgcloudv2".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let streamURL = "https://trackercdn.kugou.com/i/v2/?key=\(key)&hash=\(hashSpec.hash)"
            + "&appid=1005&pid=2&cmd=25&behavior=play&album_id=\(albumID)"
        guard let streamData = try? await httpClient.data(
            from: streamURL,
            source: id,
            operation: "resolve-stream",
            timeoutInterval: 3.0
        ) else { return nil }

        guard let object = try? JSONSerialization.jsonObject(with: streamData) as? [String: Any] else {
            return nil
        }
        if let status = object["status"] as? Int, status != 1 {
            return nil
        }
        if let freePart = object["free_part"] as? Int, freePart == 1 {
            return nil
        }
        guard let urlStrings = object["url"] as? [String],
              let url = urlStrings.compactMap(URL.init(string:)).first
        else { return nil }

        let timeLengthSeconds = (object["timeLength"] as? Int)
            ?? Int((object["timeLength"] as? String) ?? "")
        let resolvedDurationMS = timeLengthSeconds.map { $0 * 1_000 }
        guard AudioSourceTrackMatcher.isAcceptableResolvedDuration(
            trackDurationMS: track.durationMS,
            resolvedDurationMS: resolvedDurationMS
        ) else {
            return nil
        }

        let fileSize = (object["fileSize"] as? Int64)
            ?? (object["fileSize"] as? Int).map(Int64.init)
            ?? Int64((object["fileSize"] as? String) ?? "")
        guard AudioSourceTrackMatcher.isAcceptableFileSize(
            trackDurationMS: track.durationMS,
            byteCount: fileSize
        ) else {
            return nil
        }

        let rawBitrate = (object["bitRate"] as? Int)
            ?? Int((object["bitRate"] as? String) ?? "")
        let bitrateKbps: Int? = rawBitrate.map { $0 > 10_000 ? $0 / 1_000 : $0 } ?? hashSpec.fallbackBitrateKbps
        let extName = (object["extName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fileExtension = (extName?.isEmpty == false ? extName : nil)
            ?? (url.pathExtension.isEmpty ? hashSpec.fallbackExtension : url.pathExtension.lowercased())

        let qualityLevel = ResolvedAudioSource.inferredQualityLevel(
            bitrateKbps: bitrateKbps,
            fileExtension: fileExtension
        ) ?? hashSpec.qualityLevel.rawValue

        return ResolvedAudioSource(
            id: id,
            displayName: displayName,
            url: url,
            qualityLevel: qualityLevel,
            bitrateKbps: bitrateKbps,
            fileExtension: fileExtension,
            byteCount: fileSize,
            durationMS: resolvedDurationMS
        )
    }

    static func orderedHashes(
        sqHash: String?,
        highHash: String?,
        standardHash: String?,
        preferredQuality: AudioQuality
    ) -> [HashSpec] {
        var specs: [HashSpec] = []
        var seen = Set<String>()

        func appendIfNew(_ hash: String?, quality: AudioQuality, bitrate: Int, ext: String) {
            guard let hash = nonEmptyHash(hash), seen.insert(hash.lowercased()).inserted else { return }
            specs.append(HashSpec(hash: hash, qualityLevel: quality, fallbackBitrateKbps: bitrate, fallbackExtension: ext))
        }

        if preferredQuality.qualityRank >= AudioQuality.lossless.qualityRank {
            appendIfNew(sqHash, quality: .lossless, bitrate: 900, ext: "flac")
            appendIfNew(highHash, quality: .exhigh, bitrate: 320, ext: "mp3")
            appendIfNew(standardHash, quality: .standard, bitrate: 128, ext: "mp3")
        } else if preferredQuality.qualityRank >= AudioQuality.higher.qualityRank {
            appendIfNew(highHash, quality: .exhigh, bitrate: 320, ext: "mp3")
            appendIfNew(standardHash, quality: .standard, bitrate: 128, ext: "mp3")
        } else {
            appendIfNew(standardHash, quality: .standard, bitrate: 128, ext: "mp3")
            appendIfNew(highHash, quality: .exhigh, bitrate: 320, ext: "mp3")
        }
        return specs
    }

    private static func nonEmptyHash(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "00000000000000000000000000000000"
        else { return nil }
        return trimmed
    }

    struct HashSpec: Sendable, Equatable {
        let hash: String
        let qualityLevel: AudioQuality
        let fallbackBitrateKbps: Int
        let fallbackExtension: String
    }

    private struct Candidate {
        let hashes: [HashSpec]
        let albumID: String
        let durationMS: Int
        let score: Int
    }
}
