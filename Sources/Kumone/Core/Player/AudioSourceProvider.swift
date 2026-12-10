import Foundation

enum AudioSourceID: String, CaseIterable, Hashable, Sendable {
    case kugou
    case kuwo
    case bilibili
    case custom

    var displayName: String {
        switch self {
        case .kugou: return String(localized: "酷狗音乐")
        case .kuwo: return String(localized: "酷我音乐")
        case .bilibili: return String(localized: "哔哩哔哩")
        case .custom: return String(localized: "自定义接口")
        }
    }

    var shortBadgeName: String {
        switch self {
        case .kugou: return String(localized: "酷狗")
        case .kuwo: return String(localized: "酷我")
        case .bilibili: return String(localized: "B站")
        case .custom: return String(localized: "自定义")
        }
    }

    /// Maps a stored display name or raw ID back to a concise source badge label.
    static func shortLabel(for storedName: String) -> String {
        if let id = AudioSourceID(rawValue: storedName) {
            return id.shortBadgeName
        }
        for id in Self.allCases where id.displayName == storedName || id.shortBadgeName == storedName {
            return id.shortBadgeName
        }
        return storedName
    }
}

struct AudioSourceResolveContext: Sendable {
    let preferredQuality: AudioQuality
    let customEndpointURL: String
    let customEndpointHeaders: [String: String]

    init(
        preferredQuality: AudioQuality = .exhigh,
        customEndpointURL: String = "",
        customEndpointHeaders: [String: String] = [:]
    ) {
        self.preferredQuality = preferredQuality
        self.customEndpointURL = customEndpointURL
        self.customEndpointHeaders = customEndpointHeaders
    }
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    let displayName: String
    let url: URL
    let headers: [String: String]
    let qualityLevel: String?
    let bitrateKbps: Int?
    let fileExtension: String?
    let byteCount: Int64?
    let durationMS: Int?

    init(
        id: AudioSourceID,
        displayName: String,
        url: URL,
        headers: [String: String] = [:],
        qualityLevel: String? = nil,
        bitrateKbps: Int? = nil,
        fileExtension: String? = nil,
        byteCount: Int64? = nil,
        durationMS: Int? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.url = url
        self.headers = headers
        self.qualityLevel = qualityLevel ?? Self.inferredQualityLevel(
            bitrateKbps: bitrateKbps,
            fileExtension: fileExtension
        )
        self.bitrateKbps = bitrateKbps
        self.fileExtension = fileExtension
        self.byteCount = byteCount
        self.durationMS = durationMS
    }

    var qualityRank: Int {
        if let qualityLevel, let quality = AudioQuality(rawValue: qualityLevel) {
            return quality.qualityRank
        }
        if let bitrateKbps {
            if bitrateKbps >= 1_500 { return AudioQuality.hires.qualityRank }
            if bitrateKbps >= 500 { return AudioQuality.lossless.qualityRank }
            if bitrateKbps >= 256 { return AudioQuality.exhigh.qualityRank }
            if bitrateKbps >= 160 { return AudioQuality.higher.qualityRank }
            return AudioQuality.standard.qualityRank
        }
        return AudioQuality.standard.qualityRank
    }

    var badgeText: String {
        Self.badgeText(servedQuality: qualityLevel, unblockSource: displayName, bitrateKbps: bitrateKbps)
    }

    static func inferredQualityLevel(bitrateKbps: Int?, fileExtension: String?) -> String? {
        if fileExtension?.lowercased() == "flac" {
            if let bitrateKbps, bitrateKbps >= 1_500 {
                return AudioQuality.hires.rawValue
            }
            return AudioQuality.lossless.rawValue
        }
        guard let bitrateKbps, bitrateKbps > 0 else { return nil }
        if bitrateKbps >= 1_500 { return AudioQuality.hires.rawValue }
        if bitrateKbps >= 500 { return AudioQuality.lossless.rawValue }
        if bitrateKbps >= 256 { return AudioQuality.exhigh.rawValue }
        if bitrateKbps >= 160 { return AudioQuality.higher.rawValue }
        return AudioQuality.standard.rawValue
    }

    static func badgeText(
        servedQuality: String?,
        unblockSource: String?,
        bitrateKbps: Int? = nil
    ) -> String {
        let qualityText: String? = {
            if let servedQuality, let quality = AudioQuality(rawValue: servedQuality) {
                if let bitrateKbps, bitrateKbps > 0 {
                    switch quality {
                    case .hires: return "Hi-Res"
                    case .lossless: return "FLAC \(bitrateKbps)k"
                    case .exhigh, .higher, .standard: return "\(quality.badge) \(bitrateKbps)k"
                    }
                }
                return quality.badge
            }
            if let bitrateKbps, bitrateKbps > 0 {
                return "\(bitrateKbps)k"
            }
            return nil
        }()

        let sourceShort = unblockSource.map(AudioSourceID.shortLabel(for:))
        switch (qualityText, sourceShort) {
        case let (q?, s?):
            return "\(q) · \(s)"
        case let (q?, nil):
            return q
        case let (nil, s?):
            return s
        case (nil, nil):
            return String(localized: "音源")
        }
    }
}

protocol AudioSourceProvider: Sendable {
    var id: AudioSourceID { get }
    var displayName: String { get }

    func resolve(track: Track, context: AudioSourceResolveContext) async throws -> ResolvedAudioSource?
}

extension AudioSourceProvider {
    func resolve(track: Track) async throws -> ResolvedAudioSource? {
        try await resolve(track: track, context: AudioSourceResolveContext())
    }
}

enum AudioSourceProviderError: LocalizedError, Sendable {
    case invalidResponse
    case invalidURL
    case missingBitrate
    case missingStreamURL

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid audio-source response"
        case .invalidURL: return "Invalid audio-source URL"
        case .missingBitrate: return "Audio-source response has no bitrate"
        case .missingStreamURL: return "Audio-source response has no stream URL"
        }
    }
}

enum AudioSourceTrackMatcher {
    static func keyword(for track: Track) -> String {
        let primaryArtist = primaryArtistToken(for: track.artists.first?.name ?? "")
        return "\(track.name) \(primaryArtist)"
            .trimmingCharacters(in: .whitespaces)
    }

    static func matches(
        track: Track,
        title: String,
        artist: String,
        durationMS: Int,
        maxDurationDeltaMS: Int = 5_000
    ) -> Bool {
        score(
            track: track,
            title: title,
            artist: artist,
            durationMS: durationMS,
            maxDurationDeltaMS: maxDurationDeltaMS
        ) != nil
    }

    /// Scores a standard music-platform search candidate (Kugou / Kuwo).
    /// Returns `nil` when rejected for wrong artist, version conflict, or duration mismatch.
    static func score(
        track: Track,
        title: String,
        artist: String,
        durationMS: Int,
        maxDurationDeltaMS: Int = 8_000
    ) -> Int? {
        guard track.durationMS > 0,
              durationMS > 0,
              abs(durationMS - track.durationMS) <= maxDurationDeltaMS,
              !hasVersionConflict(original: track.name, candidate: title)
        else { return nil }

        guard let titleScore = titleMatchScore(expected: track.name, candidate: title),
              let artistScore = artistMatchScore(expectedArtists: track.artists.map(\.name), candidateArtist: artist)
        else { return nil }

        let deltaMS = abs(durationMS - track.durationMS)
        let durationScore = max(0, 30 - deltaMS / 300)
        return 100 + titleScore + artistScore + durationScore
    }

    /// Scores a video-platform candidate (Bilibili) using strict duration bounds,
    /// version/noise rejection, title containment, and artist verification.
    static func scoreVideo(
        track: Track,
        videoTitle: String,
        author: String,
        durationMS: Int,
        maxDurationDeltaMS: Int = 10_000
    ) -> Int? {
        guard track.durationMS > 0,
              durationMS > 0,
              abs(durationMS - track.durationMS) <= maxDurationDeltaMS
        else { return nil }

        let cleanedTitle = decodeHTMLEntities(strippingHTMLTags(videoTitle))
        guard !hasVersionConflict(original: track.name, candidate: cleanedTitle),
              !hasVideoNoiseConflict(original: track.name, candidate: cleanedTitle)
        else { return nil }

        let expectedCore = normalizedForVideoMatch(strippingParentheticalDecorations(track.name))
        let expectedRaw = normalizedForVideoMatch(track.name)
        let candidateNormalized = normalizedForVideoMatch(cleanedTitle)
        guard !expectedCore.isEmpty,
              candidateNormalized.contains(expectedCore) || candidateNormalized.contains(expectedRaw)
        else { return nil }

        let expectedArtistTokens = track.artists.flatMap { artistMatchTokens(for: $0.name) }
        guard !expectedArtistTokens.isEmpty else { return nil }

        let authorNormalized = normalized(decodeHTMLEntities(author))
        let combinedNormalized = candidateNormalized + " " + authorNormalized
        let artistMatched = expectedArtistTokens.contains { token in
            !token.isEmpty && combinedNormalized.contains(token)
        }
        guard artistMatched else { return nil }

        var total = 100
        if candidateNormalized.contains(expectedRaw) { total += 25 } else { total += 15 }
        if expectedArtistTokens.contains(where: { candidateNormalized.contains($0) }) {
            total += 25
        } else {
            total += 15
        }

        let deltaMS = abs(durationMS - track.durationMS)
        total += max(0, 35 - deltaMS / 300)

        let lowered = foldedLowercased(cleanedTitle)
        if lowered.contains("hi-res") || lowered.contains("hires") || lowered.contains("flac") || lowered.contains("无损") {
            total += 12
        }
        if lowered.contains("official") || lowered.contains("官方") || lowered.contains("audio") || lowered.contains("纯享") {
            total += 8
        }
        return total
    }

    /// Rejects trial / preview streams (e.g., 30s or 60s clips) whose actual duration
    /// is significantly shorter than the target track.
    static func isAcceptableResolvedDuration(trackDurationMS: Int, resolvedDurationMS: Int?) -> Bool {
        guard trackDurationMS > 0, let resolvedDurationMS, resolvedDurationMS > 0 else {
            return true
        }
        if trackDurationMS >= 90_000, resolvedDurationMS <= 65_000 {
            return false
        }
        if resolvedDurationMS < trackDurationMS - 15_000 {
            return false
        }
        if resolvedDurationMS > trackDurationMS + 30_000 {
            return false
        }
        return true
    }

    /// Rejects disguised 30s / 60s VIP trial files (such as Kuwo's ~960 KB MP3
    /// previews for 4-minute songs) by verifying a realistic minimum byte rate
    /// (~80 kbps = 10,000 bytes/sec) relative to the track's full duration.
    static func isAcceptableFileSize(trackDurationMS: Int, byteCount: Int64?) -> Bool {
        guard trackDurationMS >= 90_000, let byteCount, byteCount > 0 else {
            return true
        }
        let durationSeconds = Double(trackDurationMS) / 1_000.0
        let minimumExpectedBytes = Int64(durationSeconds * 9_500.0)
        return byteCount >= minimumExpectedBytes
    }

    static func decodeHTMLEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    // MARK: - Title & Artist Helpers

    private static let asciiVersionMarkers: Set<String> = [
        "live", "remix", "dj", "cover", "instrumental", "karaoke", "acoustic", "demo", "spedup", "slowed", "acappella"
    ]

    private static let cjkVersionMarkers: [String] = [
        "伴奏", "翻唱", "纯音乐", "变速", "降调", "升调", "现场版"
    ]

    private static let asciiVideoNoiseMarkers: Set<String> = [
        "reaction", "tutorial", "piano", "guitar", "drum", "violin", "mashup", "medley", "amv", "mad", "vlog", "bgm"
    ]

    private static let cjkVideoNoiseMarkers: [String] = [
        "翻奏", "教学", "扒谱", "钢琴", "吉他", "架子鼓", "二胡", "古筝", "笛子",
        "鬼畜", "合集", "串烧", "歌单", "混剪", "剪辑", "演唱会", "现场", "ai翻唱", "翻唱"
    ]

    private static func hasVersionConflict(original: String, candidate: String) -> Bool {
        versionMarkerSet(in: original) != versionMarkerSet(in: candidate)
    }

    private static func hasVideoNoiseConflict(original: String, candidate: String) -> Bool {
        let originalMarkers = videoNoiseMarkerSet(in: original)
        let candidateMarkers = videoNoiseMarkerSet(in: candidate)
        return !candidateMarkers.subtracting(originalMarkers).isEmpty
    }

    private static func versionMarkerSet(in value: String) -> Set<String> {
        var found = Set<String>()
        let words = asciiWordTokens(in: value)
        for marker in asciiVersionMarkers where words.contains(marker) {
            found.insert(marker)
        }
        let compact = normalized(value)
        for marker in cjkVersionMarkers where compact.contains(marker) {
            found.insert(marker)
        }
        return found
    }

    private static func videoNoiseMarkerSet(in value: String) -> Set<String> {
        var found = Set<String>()
        let words = asciiWordTokens(in: value)
        for marker in asciiVideoNoiseMarkers where words.contains(marker) {
            found.insert(marker)
        }
        let compact = normalized(value)
        for marker in cjkVideoNoiseMarkers where compact.contains(marker) {
            found.insert(marker)
        }
        return found
    }

    private static func titleMatchScore(expected: String, candidate: String) -> Int? {
        let rawExpected = normalized(expected)
        let rawCandidate = normalized(candidate)
        guard !rawExpected.isEmpty, !rawCandidate.isEmpty else { return nil }
        if rawExpected == rawCandidate {
            return 40
        }

        let coreExpected = normalized(strippingParentheticalDecorations(expected))
        let coreCandidate = normalized(strippingParentheticalDecorations(candidate))
        guard !coreExpected.isEmpty, !coreCandidate.isEmpty else { return nil }
        if coreExpected == coreCandidate {
            return 28
        }
        return nil
    }

    private static func artistMatchScore(expectedArtists: [String], candidateArtist: String) -> Int? {
        let candidateParts = splitArtistNames(in: candidateArtist)
        guard !candidateParts.isEmpty else { return nil }

        let candidateTokenSets = candidateParts.map { Set(artistMatchTokens(for: $0)) }
        let allCandidateTokens = candidateTokenSets.reduce(into: Set<String>()) { $0.formUnion($1) }

        for expected in expectedArtists {
            let fullExpected = normalized(expected)
            guard !fullExpected.isEmpty else { continue }
            if candidateParts.map(normalized).contains(fullExpected) {
                return 30
            }
            let expectedTokens = artistMatchTokens(for: expected)
            if expectedTokens.contains(where: { allCandidateTokens.contains($0) }) {
                return 22
            }
        }
        return nil
    }

    /// Produces normalized artist identity tokens, handling bilingual names such as
    /// `"朱婧汐 Akini Jing"` -> `["朱婧汐akinijing", "朱婧汐", "akinijing"]`
    /// without splitting plain multi-word Western names like `"Example Artist"`.
    static func artistMatchTokens(for rawArtist: String) -> [String] {
        var tokens: [String] = []
        let full = normalized(rawArtist)
        if !full.isEmpty { tokens.append(full) }

        let stripped = normalized(strippingParentheticalDecorations(rawArtist))
        if !stripped.isEmpty, !tokens.contains(stripped) {
            tokens.append(stripped)
        }

        let cjkScalars = rawArtist.unicodeScalars.filter(isCJKScalar)
        let latinAlnum = rawArtist
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .unicodeScalars
            .filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }

        // Only split script segments when both CJK and Latin scripts are present
        // (e.g., "朱婧汐 Akini Jing", "周杰伦 Jay Chou").
        if !cjkScalars.isEmpty, !latinAlnum.isEmpty {
            let cjkPart = String(String.UnicodeScalarView(cjkScalars))
            let latinPart = String(String.UnicodeScalarView(latinAlnum))
            if cjkPart.count >= 2, !tokens.contains(cjkPart) { tokens.append(cjkPart) }
            if latinPart.count >= 3, !tokens.contains(latinPart) { tokens.append(latinPart) }
        }
        return tokens
    }

    private static func primaryArtistToken(for rawArtist: String) -> String {
        let trimmed = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let cjkScalars = trimmed.unicodeScalars.filter(isCJKScalar)
        let asciiLetters = trimmed.unicodeScalars.filter { $0.isASCII && CharacterSet.letters.contains($0) }
        if cjkScalars.count >= 2, !asciiLetters.isEmpty {
            return String(String.UnicodeScalarView(cjkScalars))
        }
        return trimmed
    }

    private static func splitArtistNames(in value: String) -> [String] {
        var working = value
        for sep in [" feat. ", " ft. ", " Feat. ", " Ft. ", " FEAT. ", " FT. ", " featuring "] {
            working = working.replacingOccurrences(of: sep, with: "/")
        }
        return working
            .split(whereSeparator: { "/&、,，;；+".contains($0) })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func strippingParentheticalDecorations(_ value: String) -> String {
        var result = value
        let patterns = [
            #"\([^)]*\)"#,
            #"（[^）]*）"#,
            #"\[[^\]]*\]"#,
            #"【[^】]*】"#
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        let suffixPatterns = [
            #"\s*[-–—]\s*(?:remaster(?:ed)?|single version|radio edit|album version|explicit|clean|complete version).*$"#,
            #"\s+(?:feat\.?|ft\.?)\s+.*$"#
        ]
        for pattern in suffixPatterns {
            result = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func strippingHTMLTags(_ value: String) -> String {
        value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    private static func asciiWordTokens(in value: String) -> Set<String> {
        let folded = foldedLowercased(value)
        var words = Set<String>()
        var current = ""
        for scalar in folded.unicodeScalars {
            if scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.insert(current)
                current = ""
            }
        }
        if !current.isEmpty {
            words.insert(current)
        }
        return words
    }

    private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3040...0x30FF, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private static func foldedLowercased(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
    }

    private static func normalizedForVideoMatch(_ value: String) -> String {
        let canonical = foldedLowercased(value)
            .replacingOccurrences(of: "going to", with: "gonna")
            .replacingOccurrences(of: "want to", with: "wanna")
            .replacingOccurrences(of: "got to", with: "gotta")
        return normalized(canonical)
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .map { String($0) }
            .joined()
    }
}
