import Foundation

/// An in-memory head chunk (bytes `0..<data.count`) of an upcoming audio track,
/// pre-fetched before the listener switches to it so playback starts immediately
/// while the remainder streams in the background.
struct PrefetchedAudioHead: Sendable {
    let url: URL
    let contentLength: Int64
    let contentType: String?
    let fileExtension: String
    let data: Data
    let fetchedAt: Date
}

/// Bounded in-memory LRU cache of pre-buffered track heads (similar to Douyin /
/// Soda Music / NetEase Cloud Music's concurrent head-chunk pre-warming).
/// Keeps ~512 KB per track on cellular (1 MB on Wi-Fi) within a 12 MB ceiling.
actor HeadChunkPrefetchCache {
    static let shared = HeadChunkPrefetchCache()

    static let cellularChunkBytes: Int64 = 524_288   // 512 KB (~15–25s MP3/AAC)
    static let wifiChunkBytes: Int64 = 1_048_576     // 1 MB (~30–45s MP3/AAC)
    static let defaultMaxMemoryBytes: Int = 12 * 1_024 * 1_024
    static let defaultTTL: TimeInterval = 15 * 60

    static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    private struct StoredEntry {
        var head: PrefetchedAudioHead
        var lastAccessedAt: Date
    }

    private var entries: [String: StoredEntry] = [:]
    private var inFlight: Set<String> = []
    private let maxMemoryBytes: Int
    private let ttl: TimeInterval

    init(
        maxMemoryBytes: Int = HeadChunkPrefetchCache.defaultMaxMemoryBytes,
        ttl: TimeInterval = HeadChunkPrefetchCache.defaultTTL
    ) {
        self.maxMemoryBytes = max(1_024, maxMemoryBytes)
        self.ttl = ttl
    }

    func cachedHead(for url: URL, now: Date = Date()) -> PrefetchedAudioHead? {
        let key = url.absoluteString
        guard var entry = entries[key] else { return nil }
        if now.timeIntervalSince(entry.head.fetchedAt) >= ttl {
            entries.removeValue(forKey: key)
            return nil
        }
        entry.lastAccessedAt = now
        entries[key] = entry
        return entry.head
    }

    func store(_ head: PrefetchedAudioHead, now: Date = Date()) {
        guard !head.data.isEmpty, head.contentLength >= Int64(head.data.count) else { return }
        let key = head.url.absoluteString
        entries[key] = StoredEntry(head: head, lastAccessedAt: now)
        pruneIfNeeded(now: now)
    }

    func invalidate(url: URL) {
        entries.removeValue(forKey: url.absoluteString)
    }

    func clear() {
        entries.removeAll()
        inFlight.removeAll()
    }

    var totalStoredBytes: Int {
        entries.values.reduce(0) { $0 + $1.head.data.count }
    }

    /// Pre-fetches the first `chunkBytes` of `url` into memory so `CachingAudioResourceLoader`
    /// can answer AVPlayer's initial probe and first playback frames in <1 ms.
    @discardableResult
    func prefetch(
        url: URL,
        headers: [String: String] = [:],
        chunkBytes: Int64 = HeadChunkPrefetchCache.cellularChunkBytes,
        expectedTrackDurationMS: Int = 0,
        requiresUnblockValidation: Bool = false,
        session: URLSession = HeadChunkPrefetchCache.defaultSession
    ) async -> PrefetchedAudioHead? {
        guard !Task.isCancelled else { return nil }
        let preferredURL = CDNHost.preferred(for: url)
        let key = preferredURL.absoluteString
        if let existing = cachedHead(for: preferredURL) {
            return existing
        }
        guard !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        let upperInclusive = max(Int64(1), chunkBytes) - 1
        var request = URLRequest(url: preferredURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 6
        request.setValue("bytes=0-\(upperInclusive)", forHTTPHeaderField: "Range")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  !data.isEmpty
            else { return nil }

            let totalLength: Int64
            if http.statusCode == 206 {
                guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                      let parsed = CachingAudioResourceLoader.parseContentRange(contentRange),
                      parsed.lowerBound == 0,
                      Int64(data.count) == parsed.upperBound - parsed.lowerBound
                else { return nil }
                totalLength = parsed.totalLength
            } else if http.statusCode == 200, Int64(data.count) <= chunkBytes {
                totalLength = Int64(data.count)
            } else {
                return nil
            }

            if requiresUnblockValidation {
                if totalLength == KuwoAudioSourceProvider.placeholderByteCount {
                    return nil
                }
                if !AudioSourceTrackMatcher.isAcceptableFileSize(
                    trackDurationMS: expectedTrackDurationMS,
                    byteCount: totalLength
                ) {
                    return nil
                }
            }

            let responseContentType = http.mimeType ?? http.value(forHTTPHeaderField: "Content-Type")
            guard let fileExtension = CachingAudioResourceLoader.fileExtension(
                for: preferredURL,
                contentType: responseContentType
            ), CachingAudioResourceLoader.resourceContentType(for: fileExtension) != nil else {
                return nil
            }

            let head = PrefetchedAudioHead(
                url: preferredURL,
                contentLength: totalLength,
                contentType: responseContentType,
                fileExtension: fileExtension,
                data: data,
                fetchedAt: Date()
            )
            store(head)
            return head
        } catch {
            return nil
        }
    }

    private func pruneIfNeeded(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value.head.fetchedAt) < ttl }
        var total = totalStoredBytes
        guard total > maxMemoryBytes else { return }
        let oldestFirst = entries.sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }
        for (key, stored) in oldestFirst where total > maxMemoryBytes {
            entries.removeValue(forKey: key)
            total -= stored.head.data.count
        }
    }
}
