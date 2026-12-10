import Foundation
import Testing
@testable import KumoneCore

private final class MockAudioURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func register(id: String, handler: @escaping Handler) {
        lock.lock()
        handlers[id] = handler
        lock.unlock()
    }

    static func unregister(id: String) {
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }

    static func makeClient(id: String, handler: @escaping Handler) -> AudioSourceClient {
        register(id: id, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAudioURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-Test-ID": id]
        return AudioSourceClient(session: URLSession(configuration: config))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Mock-Test-ID") ?? ""
        Self.lock.lock()
        let handler = Self.handlers[id]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct StubProvider: AudioSourceProvider {
    let id: AudioSourceID
    let delayMS: UInt64
    let result: ResolvedAudioSource?
    let shouldThrow: Bool
    let counter: CallCounter?

    init(
        id: AudioSourceID,
        delayMS: UInt64,
        result: ResolvedAudioSource?,
        shouldThrow: Bool,
        counter: CallCounter? = nil
    ) {
        self.id = id
        self.delayMS = delayMS
        self.result = result
        self.shouldThrow = shouldThrow
        self.counter = counter
    }

    var displayName: String { id.displayName }

    func resolve(track: Track, context: AudioSourceResolveContext) async throws -> ResolvedAudioSource? {
        counter?.increment()
        if delayMS > 0 {
            try await Task.sleep(nanoseconds: delayMS * 1_000_000)
        }
        if shouldThrow {
            throw AudioSourceError.httpStatus(503)
        }
        return result
    }
}

private func makeSampleTrack(id: Int = 1001, name: String, artist: String, durationMS: Int) throws -> Track {
    let data = Data(
        """
        {
          "id": \(id),
          "name": "\(name)",
          "ar": [{"id": 2, "name": "\(artist)"}],
          "al": {"id": 3, "name": "Album", "picUrl": null},
          "dt": \(durationMS)
        }
        """.utf8
    )
    return try JSONDecoder().decode(Track.self, from: data)
}

private func httpJSONResponse(for url: URL, json: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
    let data = try JSONSerialization.data(withJSONObject: json)
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [
        "Content-Type": "application/json"
    ])!
    return (response, data)
}

@Suite("Enhanced unblock, quality, and speed tests", .timeLimit(.minutes(1)))
struct UnblockEnhancedTests {
    @Test func kugouPrefersFLACAndRejects60SecondTrialClips() async throws {
        let testID = UUID().uuidString
        defer { MockAudioURLProtocol.unregister(id: testID) }

        let client = MockAudioURLProtocol.makeClient(id: testID) { request in
            let url = request.url!
            if url.host == "mobilecdn.kugou.com" {
                return try httpJSONResponse(for: url, json: [
                    "data": [
                        "info": [
                            [
                                "songname": "Big Big World (Complete version originally performed by Emilia)",
                                "singername": "Emilia",
                                "duration": 205,
                                "album_id": "42",
                                "sqhash": "TRIAL_SQ_HASH",
                                "320hash": "FULL_320_HASH",
                                "hash": "FULL_128_HASH"
                            ]
                        ]
                    ]
                ])
            }
            if url.absoluteString.contains("TRIAL_SQ_HASH") {
                return try httpJSONResponse(for: url, json: [
                    "status": 1,
                    "free_part": 1,
                    "timeLength": 60,
                    "bitRate": 905,
                    "extName": "flac",
                    "url": ["http://cdn.kugou.test/trial.flac"]
                ])
            }
            if url.absoluteString.contains("FULL_320_HASH") {
                return try httpJSONResponse(for: url, json: [
                    "status": 1,
                    "timeLength": 205,
                    "bitRate": 320,
                    "extName": "mp3",
                    "fileSize": 8_200_000,
                    "url": ["http://cdn.kugou.test/full320.mp3"]
                ])
            }
            return try httpJSONResponse(for: url, json: [
                "status": 1,
                "timeLength": 205,
                "bitRate": 128,
                "extName": "mp3",
                "url": ["http://cdn.kugou.test/full128.mp3"]
            ])
        }

        let provider = KugouAudioSourceProvider(httpClient: client)
        let track = try makeSampleTrack(name: "Big Big World", artist: "Emilia", durationMS: 205_000)
        let resolved = try #require(await provider.resolve(
            track: track,
            context: AudioSourceResolveContext(preferredQuality: .lossless)
        ))

        #expect(resolved.url.absoluteString == "http://cdn.kugou.test/full320.mp3")
        #expect(resolved.bitrateKbps == 320)
        #expect(resolved.qualityLevel == AudioQuality.exhigh.rawValue)
    }

    @Test func kuwoSkipsPlaceholderCandidateAndDecodesEntities() async throws {
        let testID = UUID().uuidString
        defer { MockAudioURLProtocol.unregister(id: testID) }

        let client = MockAudioURLProtocol.makeClient(id: testID) { request in
            let url = request.url!
            if url.host == "search.kuwo.cn" {
                return try httpJSONResponse(for: url, json: [
                    "content": [
                        [:],
                        [
                            "musicpage": [
                                "abslist": [
                                    [
                                        "MUSICRID": "MUSIC_111",
                                        "SONGNAME": "Nothing&#39;s Going to Change",
                                        "ARTIST": "Westlife &amp; Friends",
                                        "DURATION": "229"
                                    ],
                                    [
                                        "MUSICRID": "MUSIC_222",
                                        "SONGNAME": "Nothing&#39;s Going to Change",
                                        "ARTIST": "Westlife",
                                        "DURATION": "229"
                                    ],
                                    [
                                        "MUSICRID": "MUSIC_333",
                                        "SONGNAME": "Nothing&#39;s Going to Change",
                                        "ARTIST": "Westlife",
                                        "DURATION": "229"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ])
            }
            if request.httpMethod == "HEAD" {
                let length = url.absoluteString.contains("trial60s") ? "961483" : "3680000"
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": length]
                )!
                return (response, Data())
            }
            if url.absoluteString.contains("111") {
                let data = Data("https://kw.test/nf/resource/n1/placeholder.mp3".utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, data)
            }
            if url.absoluteString.contains("222") {
                let data = Data("https://kw.test/resource/30106/trial60s.mp3".utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, data)
            }
            if url.absoluteString.contains("333") {
                let data = Data("https://kw.test/resource/30106/full.mp3".utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, data)
            }
            return try httpJSONResponse(for: url, json: ["code": 404], status: 404)
        }

        let provider = KuwoAudioSourceProvider(httpClient: client)
        let track = try makeSampleTrack(name: "Nothing's Going to Change", artist: "Westlife", durationMS: 229_000)
        let resolved = try #require(await provider.resolve(
            track: track,
            context: AudioSourceResolveContext(preferredQuality: .exhigh)
        ))

        #expect(resolved.url.absoluteString == "https://kw.test/resource/30106/full.mp3")
        #expect(resolved.byteCount == 3_680_000)
        #expect(resolved.bitrateKbps == 128)
        #expect(resolved.qualityLevel == AudioQuality.standard.rawValue)
    }

    @Test func bilibiliResolvesDashAudioWithRefererAndM4AExtension() async throws {
        let testID = UUID().uuidString
        defer { MockAudioURLProtocol.unregister(id: testID) }

        let client = MockAudioURLProtocol.makeClient(id: testID) { request in
            let url = request.url!
            if url.path.contains("/finger/spi") {
                return try httpJSONResponse(for: url, json: ["data": ["b_3": "MOCK-BUVID3"]])
            }
            if url.path.contains("/search/type") {
                return try httpJSONResponse(for: url, json: [
                    "code": 0,
                    "data": [
                        "result": [
                            [
                                "bvid": "BV_LONG",
                                "title": "BROODS - 1000x",
                                "author": "Random",
                                "duration": "9:06"
                            ],
                            [
                                "bvid": "BV_GOOD",
                                "title": "【无损】BROODS - 1000x (Official Audio)",
                                "author": "MusicHD",
                                "duration": "4:02"
                            ]
                        ]
                    ]
                ])
            }
            if url.path.contains("/view") {
                return try httpJSONResponse(for: url, json: [
                    "code": 0,
                    "data": ["cid": 98765, "duration": 242]
                ])
            }
            if url.path.contains("/playurl") {
                return try httpJSONResponse(for: url, json: [
                    "code": 0,
                    "data": [
                        "dash": [
                            "audio": [
                                [
                                    "id": 30232,
                                    "bandwidth": 132_000,
                                    "baseUrl": "https://upos-sz-mirrorcos.bilivideo.com/audio-30232.m4s"
                                ],
                                [
                                    "id": 30280,
                                    "bandwidth": 192_000,
                                    "baseUrl": "https://xy12x34x56x78xy.mcdn.bilivideo.cn:8082/audio-30280.m4s",
                                    "backupUrl": [
                                        "https://upos-sz-mirrorcos.bilivideo.com/audio-30280.m4s"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ])
            }
            return try httpJSONResponse(for: url, json: [:], status: 404)
        }

        let store = BilibiliSessionStore()
        let provider = BilibiliAudioSourceProvider(httpClient: client, sessionStore: store)
        let track = try makeSampleTrack(name: "1000x", artist: "BROODS", durationMS: 242_000)
        let resolved = try #require(await provider.resolve(
            track: track,
            context: AudioSourceResolveContext(preferredQuality: .lossless)
        ))

        #expect(resolved.url.absoluteString == "https://upos-sz-mirrorcos.bilivideo.com/audio-30280.m4s")
        #expect(resolved.headers["Referer"] == BilibiliAudioSourceProvider.referer)
        #expect(resolved.fileExtension == "mp4")
        #expect(resolved.bitrateKbps == 192)
    }

    @Test func customProviderBuildsTemplatesAndParsesNestedJSON() throws {
        let track = try makeSampleTrack(id: 5566, name: "晴天", artist: "周杰伦", durationMS: 269_000)
        let url = try #require(CustomAudioSourceProvider.buildRequestURL(
            template: "https://example.com/api?id={id}&br={br}",
            track: track,
            preferredQuality: .lossless
        ))
        #expect(url.absoluteString == "https://example.com/api?id=5566&br=999")

        let headers = CustomAudioSourceProvider.parseHeaderLines("Authorization: Bearer abc\nX-Key: 123")
        #expect(headers["Authorization"] == "Bearer abc")
        #expect(headers["X-Key"] == "123")

        let nestedData = try JSONSerialization.data(withJSONObject: [
            "data": [
                ["url": "https://cdn.example.com/song.flac", "br": 999_000, "time": 269_000]
            ]
        ])
        let parsed = try #require(try CustomAudioSourceProvider.parseResponse(data: nestedData, track: track))
        #expect(parsed.qualityLevel == AudioQuality.lossless.rawValue)
        #expect(parsed.bitrateKbps == 999)
    }

    @Test func unblockServicePrefersHigherQualityWithinGraceWindowAndSupportsFastestMode() async throws {
        let track = try makeSampleTrack(id: 7788, name: "Test Song", artist: "Artist", durationMS: 200_000)
        let fastLow = StubProvider(
            id: .kuwo,
            delayMS: 20,
            result: ResolvedAudioSource(
                id: .kuwo,
                displayName: "酷我音乐",
                url: URL(string: "https://kuwo.test/128.mp3")!,
                qualityLevel: AudioQuality.standard.rawValue,
                bitrateKbps: 128
            ),
            shouldThrow: false
        )
        let slowerLossless = StubProvider(
            id: .kugou,
            delayMS: 120,
            result: ResolvedAudioSource(
                id: .kugou,
                displayName: "酷狗音乐",
                url: URL(string: "https://kugou.test/900.flac")!,
                qualityLevel: AudioQuality.lossless.rawValue,
                bitrateKbps: 900
            ),
            shouldThrow: false
        )

        let qualityCache = UnblockResolutionCache()
        let qualityResult = await UnblockService.resolve(
            track,
            enabledSources: [.kuwo, .kugou],
            excluding: [],
            context: AudioSourceResolveContext(preferredQuality: .lossless),
            strategy: .qualityFirst,
            graceWindowSeconds: 0.5,
            providers: [fastLow, slowerLossless],
            cache: qualityCache,
            circuitBreaker: UnblockCircuitBreaker()
        )
        #expect(qualityResult.source?.id == .kugou)
        #expect(qualityResult.source?.bitrateKbps == 900)

        let fastCache = UnblockResolutionCache()
        let fastResult = await UnblockService.resolve(
            track,
            enabledSources: [.kuwo, .kugou],
            excluding: [],
            context: AudioSourceResolveContext(preferredQuality: .lossless),
            strategy: .fastest,
            graceWindowSeconds: 0.5,
            providers: [fastLow, slowerLossless],
            cache: fastCache,
            circuitBreaker: UnblockCircuitBreaker()
        )
        #expect(fastResult.source?.id == .kuwo)
        // Canceled provider (.kugou) is not marked attempted so failover can still try it.
        #expect(!fastResult.attemptedSources.contains(.kugou))
    }

    @Test func circuitBreakerOpensAfterConsecutiveFailures() async {
        let breaker = UnblockCircuitBreaker(failureThreshold: 3, cooldownSeconds: 60)
        let now = Date()
        #expect(!(await breaker.isOpen(for: .bilibili, now: now)))
        await breaker.recordFailure(for: .bilibili, now: now)
        await breaker.recordFailure(for: .bilibili, now: now)
        #expect(!(await breaker.isOpen(for: .bilibili, now: now)))
        await breaker.recordFailure(for: .bilibili, now: now)
        #expect(await breaker.isOpen(for: .bilibili, now: now))
        #expect(!(await breaker.isOpen(for: .bilibili, now: now.addingTimeInterval(61))))
    }

    @Test func resourceLoaderMapsM4SToMPEG4AudioAndWarmupPermitsCellular() {
        let dashURL = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/track-30280.m4s?token=abc")!
        #expect(CachingAudioResourceLoader.fileExtension(for: dashURL, contentType: "audio/mp4") == "mp4")
        let m4sContentType = CachingAudioResourceLoader.resourceContentType(for: "m4s")
        #expect(m4sContentType == "public.mpeg-4")
        #expect(m4sContentType == CachingAudioResourceLoader.resourceContentType(for: "mp4"))

        let cellular = DownloadNetworkState(connected: true, expensive: true, constrained: false)
        #expect(!QueuePrefetcher.permits(network: cellular, lowPower: false))
        #expect(QueuePrefetcher.permitsURLWarmup(network: cellular, lowPower: false))
        #expect(!QueuePrefetcher.permitsURLWarmup(network: cellular, lowPower: true))
    }

    @Test func exhaustiveCacheServesBestAvailableQualityImmediatelyUnderLosslessPreference() async throws {
        let track = try makeSampleTrack(id: 9901, name: "Cached Track", artist: "Artist", durationMS: 210_000)
        let counter = CallCounter()
        let only320 = StubProvider(
            id: .kugou,
            delayMS: 10,
            result: ResolvedAudioSource(
                id: .kugou,
                displayName: "酷狗音乐",
                url: URL(string: "https://kugou.test/320.mp3")!,
                qualityLevel: AudioQuality.exhigh.rawValue,
                bitrateKbps: 320
            ),
            shouldThrow: false,
            counter: counter
        )
        let emptyKuwo = StubProvider(id: .kuwo, delayMS: 15, result: nil, shouldThrow: false, counter: counter)
        let cache = UnblockResolutionCache()
        let breaker = UnblockCircuitBreaker()
        let context = AudioSourceResolveContext(preferredQuality: .lossless)

        let first = await UnblockService.resolve(
            track,
            enabledSources: [.kugou, .kuwo],
            excluding: [],
            context: context,
            strategy: .qualityFirst,
            graceWindowSeconds: 0.3,
            providers: [only320, emptyKuwo],
            cache: cache,
            circuitBreaker: breaker
        )
        #expect(first.source?.bitrateKbps == 320)
        #expect(counter.count == 2)

        // Second lookup with the same lossless preference must hit cache immediately
        // without re-probing providers even though 320k < lossless.
        let second = await UnblockService.resolve(
            track,
            enabledSources: [.kugou, .kuwo],
            excluding: [],
            context: context,
            strategy: .qualityFirst,
            graceWindowSeconds: 0.3,
            providers: [only320, emptyKuwo],
            cache: cache,
            circuitBreaker: breaker
        )
        #expect(second.source?.url.absoluteString == "https://kugou.test/320.mp3")
        #expect(counter.count == 2)

        // Invalidating the source clears the exhaustive flag so failover re-probes.
        await cache.invalidate(trackID: track.id, sourceID: .kugou)
        #expect(!(await cache.isExhaustive(
            for: track.id,
            preferredQuality: .lossless,
            enabledSources: [.kugou, .kuwo],
            strategy: .qualityFirst
        )))
    }

    @Test func headChunkPrefetchCacheFetchesValidatesAndEvictsLRU() async throws {
        let testID = UUID().uuidString
        defer { MockAudioURLProtocol.unregister(id: testID) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAudioURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-Test-ID": testID]
        let session = URLSession(configuration: config)

        let chunk = Data(repeating: 0xAB, count: 4_096)
        MockAudioURLProtocol.register(id: testID) { request in
            let url = request.url!
            if url.absoluteString.contains("trial60s") {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/mpeg",
                        "Content-Range": "bytes 0-4095/961483"
                    ]
                )!
                return (response, chunk)
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "audio/mpeg",
                    "Content-Range": "bytes 0-4095/4000000"
                ]
            )!
            return (response, chunk)
        }

        let cache = HeadChunkPrefetchCache(maxMemoryBytes: 6_000)
        let trialURL = URL(string: "https://kw.test/resource/trial60s.mp3")!
        let rejected = await cache.prefetch(
            url: trialURL,
            chunkBytes: 4_096,
            expectedTrackDurationMS: 240_000,
            requiresUnblockValidation: true,
            session: session
        )
        #expect(rejected == nil)

        let url1 = URL(string: "https://cdn.test/song1.mp3")!
        let head1 = try #require(await cache.prefetch(
            url: url1,
            chunkBytes: 4_096,
            expectedTrackDurationMS: 240_000,
            requiresUnblockValidation: true,
            session: session
        ))
        #expect(head1.data.count == 4_096)
        #expect(head1.contentLength == 4_000_000)
        #expect(head1.fileExtension == "mp3")
        #expect(await cache.cachedHead(for: url1)?.data.count == 4_096)

        // Adding a second 4 KB entry exceeds the 6 KB budget and evicts song1.
        let url2 = URL(string: "https://cdn.test/song2.mp3")!
        let head2 = try #require(await cache.prefetch(
            url: url2,
            chunkBytes: 4_096,
            session: session
        ))
        #expect(head2.data.count == 4_096)
        #expect(await cache.cachedHead(for: url1) == nil)
        #expect(await cache.cachedHead(for: url2) != nil)
        #expect(await cache.totalStoredBytes <= 6_000)
    }

    @Test func bilibiliPrefersFastCosAndHwbMirrorsOverGenericHuawei() {
        let itemCos: [String: Any] = [
            "baseUrl": "https://upos-sz-mirrorhw.bilivideo.com/a.m4s",
            "backupUrl": ["https://upos-sz-mirrorcos.bilivideo.com/a.m4s"]
        ]
        #expect(
            BilibiliAudioSourceProvider.preferredCDNURL(from: itemCos)?.host
                == "upos-sz-mirrorcos.bilivideo.com"
        )

        let itemHwb: [String: Any] = [
            "baseUrl": "https://upos-sz-mirrorhw.bilivideo.com/a.m4s",
            "backupUrl": ["https://upos-sz-mirrorhwb.bilivideo.com/a.m4s"]
        ]
        #expect(
            BilibiliAudioSourceProvider.preferredCDNURL(from: itemHwb)?.host
                == "upos-sz-mirrorhwb.bilivideo.com"
        )
    }

    @Test func homeAutoRefreshDetectsStalenessDayChangeAndNewLikes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        #expect(!HomeViewModel.shouldAutoRefresh(
            lastLoadedAt: base,
            lastLoadedDay: base,
            lastLikedCount: 10,
            currentLikedCount: 12,
            now: base.addingTimeInterval(5 * 60),
            calendar: calendar
        ))
        #expect(HomeViewModel.shouldAutoRefresh(
            lastLoadedAt: base,
            lastLoadedDay: base,
            lastLikedCount: 10,
            currentLikedCount: 10,
            now: base.addingTimeInterval(31 * 60),
            calendar: calendar
        ))
        #expect(HomeViewModel.shouldAutoRefresh(
            lastLoadedAt: base,
            lastLoadedDay: base,
            lastLikedCount: 10,
            currentLikedCount: 13,
            now: base.addingTimeInterval(2 * 60),
            calendar: calendar
        ))
        #expect(HomeViewModel.shouldAutoRefresh(
            lastLoadedAt: base,
            lastLoadedDay: base,
            lastLikedCount: 10,
            currentLikedCount: 10,
            now: base.addingTimeInterval(24 * 3_600),
            calendar: calendar
        ))
    }
}
