import Foundation
import os.log

enum UnblockStrategy: String, CaseIterable, Identifiable, Sendable {
    case qualityFirst
    case fastest

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qualityFirst: return String(localized: "音质优先")
        case .fastest: return String(localized: "极速起播")
        }
    }
}

/// Keeps recently resolved third-party streaming URLs in memory so replaying,
/// switching tracks after 5G/4G URL warmup, or falling back to a runner-up
/// source avoids redundant search round trips.
actor UnblockResolutionCache {
    static let shared = UnblockResolutionCache()

    private struct Entry {
        var bySource: [AudioSourceID: (source: ResolvedAudioSource, expiresAt: Date)]
        var exhaustiveUntil: [String: Date] = [:]
    }

    private var entries: [Int: Entry] = [:]
    private let ttl: TimeInterval
    private let maxTracks: Int

    init(ttl: TimeInterval = 15 * 60, maxTracks: Int = 80) {
        self.ttl = ttl
        self.maxTracks = maxTracks
    }

    func bestCached(
        for trackID: Int,
        enabledSources: Set<AudioSourceID>,
        excluding attemptedSources: Set<AudioSourceID>,
        now: Date = Date()
    ) -> ResolvedAudioSource? {
        guard var entry = entries[trackID] else { return nil }
        entry.bySource = entry.bySource.filter { $0.value.expiresAt > now }
        entry.exhaustiveUntil = entry.exhaustiveUntil.filter { $0.value > now }
        if entry.bySource.isEmpty {
            entries.removeValue(forKey: trackID)
            return nil
        }
        entries[trackID] = entry

        let eligible = entry.bySource.values
            .map(\.source)
            .filter { enabledSources.contains($0.id) && !attemptedSources.contains($0.id) }
        return eligible.max { lhs, rhs in
            if lhs.qualityRank != rhs.qualityRank {
                return lhs.qualityRank < rhs.qualityRank
            }
            return (lhs.bitrateKbps ?? 0) < (rhs.bitrateKbps ?? 0)
        }
    }

    func isExhaustive(
        for trackID: Int,
        preferredQuality: AudioQuality,
        enabledSources: Set<AudioSourceID>,
        strategy: UnblockStrategy,
        now: Date = Date()
    ) -> Bool {
        let key = Self.exhaustiveKey(
            preferredQuality: preferredQuality,
            enabledSources: enabledSources,
            strategy: strategy
        )
        guard let expiresAt = entries[trackID]?.exhaustiveUntil[key] else { return false }
        if expiresAt <= now {
            entries[trackID]?.exhaustiveUntil.removeValue(forKey: key)
            return false
        }
        return true
    }

    func markExhaustive(
        for trackID: Int,
        preferredQuality: AudioQuality,
        enabledSources: Set<AudioSourceID>,
        strategy: UnblockStrategy,
        now: Date = Date()
    ) {
        guard var entry = entries[trackID] else { return }
        let key = Self.exhaustiveKey(
            preferredQuality: preferredQuality,
            enabledSources: enabledSources,
            strategy: strategy
        )
        entry.exhaustiveUntil[key] = now.addingTimeInterval(ttl)
        entries[trackID] = entry
    }

    func store(_ source: ResolvedAudioSource, for trackID: Int, now: Date = Date()) {
        var entry = entries[trackID] ?? Entry(bySource: [:])
        entry.bySource[source.id] = (source, now.addingTimeInterval(ttl))
        entries[trackID] = entry
        if entries.count > maxTracks {
            pruneOldest()
        }
    }

    func invalidate(trackID: Int, sourceID: AudioSourceID? = nil) {
        if let sourceID {
            entries[trackID]?.bySource.removeValue(forKey: sourceID)
            entries[trackID]?.exhaustiveUntil.removeAll()
            if entries[trackID]?.bySource.isEmpty == true {
                entries.removeValue(forKey: trackID)
            }
        } else {
            entries.removeValue(forKey: trackID)
        }
    }

    func clear() {
        entries.removeAll()
    }

    private static func exhaustiveKey(
        preferredQuality: AudioQuality,
        enabledSources: Set<AudioSourceID>,
        strategy: UnblockStrategy
    ) -> String {
        let sources = enabledSources.map(\.rawValue).sorted().joined(separator: ",")
        return "\(strategy.rawValue)|\(preferredQuality.rawValue)|\(sources)"
    }

    private func pruneOldest() {
        let sortedKeys = entries.sorted { lhs, rhs in
            let lMax = lhs.value.bySource.values.map(\.expiresAt).max() ?? .distantPast
            let rMax = rhs.value.bySource.values.map(\.expiresAt).max() ?? .distantPast
            return lMax < rMax
        }
        for (key, _) in sortedKeys.prefix(max(1, entries.count - maxTracks)) {
            entries.removeValue(forKey: key)
        }
    }
}

/// Temporarily cools down a provider that repeatedly fails with network / HTTP
/// errors so a broken upstream does not stall every track switch.
actor UnblockCircuitBreaker {
    static let shared = UnblockCircuitBreaker()

    private struct State {
        var consecutiveFailures: Int = 0
        var openUntil: Date?
    }

    private var states: [AudioSourceID: State] = [:]
    private let failureThreshold: Int
    private let cooldownSeconds: TimeInterval

    init(failureThreshold: Int = 3, cooldownSeconds: TimeInterval = 120) {
        self.failureThreshold = failureThreshold
        self.cooldownSeconds = cooldownSeconds
    }

    func isOpen(for source: AudioSourceID, now: Date = Date()) -> Bool {
        guard let openUntil = states[source]?.openUntil else { return false }
        if now >= openUntil {
            states[source] = State()
            return false
        }
        return true
    }

    func recordSuccess(for source: AudioSourceID) {
        states[source] = State()
    }

    func recordFailure(for source: AudioSourceID, now: Date = Date()) {
        var state = states[source] ?? State()
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= failureThreshold {
            state.openUntil = now.addingTimeInterval(cooldownSeconds)
        }
        states[source] = state
    }

    func reset() {
        states.removeAll()
    }
}

/// Concurrently resolves gray or VIP-restricted tracks across enabled
/// third-party audio providers with quality-first racing, memory URL caching,
/// and per-provider circuit breaking.
enum UnblockService {
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "audio-source")
    static let defaultGraceWindowSeconds: TimeInterval = 0.7
    static let defaultProviderTimeoutSeconds: TimeInterval = 4.0

    private static let defaultProviders: [any AudioSourceProvider] = [
        KugouAudioSourceProvider(),
        KuwoAudioSourceProvider(),
        BilibiliAudioSourceProvider(),
        CustomAudioSourceProvider(),
    ]

    struct Resolution: Sendable {
        let source: ResolvedAudioSource?
        let attemptedSources: Set<AudioSourceID>
    }

    private enum RaceEvent: Sendable {
        case providerFinished(sourceID: AudioSourceID, result: ResolvedAudioSource?, errored: Bool)
        case graceExpired
    }

    static func resolve(
        _ track: Track,
        enabledSources: Set<AudioSourceID>,
        excluding attemptedSources: Set<AudioSourceID>
    ) async -> Resolution {
        let (context, strategy) = await MainActor.run {
            (SettingsManager.shared.currentAudioSourceContext(), SettingsManager.shared.unblockStrategy)
        }
        return await resolve(
            track,
            enabledSources: enabledSources,
            excluding: attemptedSources,
            context: context,
            strategy: strategy
        )
    }

    static func resolve(
        _ track: Track,
        enabledSources: Set<AudioSourceID>,
        excluding attemptedSources: Set<AudioSourceID>,
        context: AudioSourceResolveContext,
        strategy: UnblockStrategy = .qualityFirst,
        graceWindowSeconds: TimeInterval = defaultGraceWindowSeconds,
        providerTimeoutSeconds: TimeInterval = defaultProviderTimeoutSeconds,
        providers: [any AudioSourceProvider]? = nil,
        cache: UnblockResolutionCache = .shared,
        circuitBreaker: UnblockCircuitBreaker = .shared
    ) async -> Resolution {
        guard !Task.isCancelled else { return Resolution(source: nil, attemptedSources: []) }

        let targetRank = min(context.preferredQuality.qualityRank, AudioQuality.lossless.qualityRank)

        if let cached = await cache.bestCached(
            for: track.id,
            enabledSources: enabledSources,
            excluding: attemptedSources
        ) {
            if strategy == .fastest || cached.qualityRank >= targetRank {
                return Resolution(source: cached, attemptedSources: [cached.id])
            }
            if attemptedSources.isEmpty {
                let exhaustive = await cache.isExhaustive(
                    for: track.id,
                    preferredQuality: context.preferredQuality,
                    enabledSources: enabledSources,
                    strategy: strategy
                )
                if exhaustive {
                    return Resolution(source: cached, attemptedSources: [cached.id])
                }
            }
        }

        let allProviders = providers ?? defaultProviders
        let candidateProviders = allProviders.filter { provider in
            guard enabledSources.contains(provider.id),
                  !attemptedSources.contains(provider.id)
            else { return false }
            if provider.id == .custom,
               context.customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
            return true
        }
        guard !candidateProviders.isEmpty else {
            return Resolution(source: nil, attemptedSources: [])
        }

        var activeProviders: [any AudioSourceProvider] = []
        for provider in candidateProviders {
            if !(await circuitBreaker.isOpen(for: provider.id)) {
                activeProviders.append(provider)
            }
        }
        // If every enabled source is currently cooled down, still probe them so
        // playback can recover as soon as the network returns.
        if activeProviders.isEmpty {
            activeProviders = candidateProviders
        }

        return await withTaskGroup(of: RaceEvent.self) { group in
            for provider in activeProviders {
                group.addTask {
                    await runProvider(
                        provider,
                        track: track,
                        context: context,
                        timeoutSeconds: providerTimeoutSeconds
                    )
                }
            }

            var best: ResolvedAudioSource? = await cache.bestCached(
                for: track.id,
                enabledSources: enabledSources,
                excluding: attemptedSources
            )
            var completedUnsuccessful = Set<AudioSourceID>()
            var pendingProviders = activeProviders.count
            var graceStarted = false

            if best != nil, strategy == .qualityFirst, pendingProviders > 0 {
                graceStarted = true
                let graceNanos = UInt64(max(0.05, graceWindowSeconds) * 1_000_000_000)
                group.addTask {
                    try? await Task.sleep(nanoseconds: graceNanos)
                    return .graceExpired
                }
            }

            for await event in group {
                if Task.isCancelled {
                    group.cancelAll()
                    return Resolution(source: nil, attemptedSources: [])
                }

                switch event {
                case .providerFinished(let sourceID, let resolved, let errored):
                    pendingProviders -= 1
                    if errored {
                        await circuitBreaker.recordFailure(for: sourceID)
                    } else {
                        await circuitBreaker.recordSuccess(for: sourceID)
                    }

                    if let resolved {
                        await cache.store(resolved, for: track.id)
                        if Self.isBetter(resolved, than: best) {
                            best = resolved
                        }

                        let reachedTarget = (best?.qualityRank ?? 0) >= targetRank
                        if strategy == .fastest || reachedTarget || pendingProviders == 0 {
                            group.cancelAll()
                            if attemptedSources.isEmpty, best != nil {
                                await cache.markExhaustive(
                                    for: track.id,
                                    preferredQuality: context.preferredQuality,
                                    enabledSources: enabledSources,
                                    strategy: strategy
                                )
                            }
                            return makeResolution(best: best, failedOrEmpty: completedUnsuccessful)
                        }

                        if !graceStarted {
                            graceStarted = true
                            let graceNanos = UInt64(max(0.05, graceWindowSeconds) * 1_000_000_000)
                            group.addTask {
                                try? await Task.sleep(nanoseconds: graceNanos)
                                return .graceExpired
                            }
                        }
                    } else {
                        completedUnsuccessful.insert(sourceID)
                        if pendingProviders == 0 {
                            group.cancelAll()
                            if attemptedSources.isEmpty, best != nil {
                                await cache.markExhaustive(
                                    for: track.id,
                                    preferredQuality: context.preferredQuality,
                                    enabledSources: enabledSources,
                                    strategy: strategy
                                )
                            }
                            return makeResolution(best: best, failedOrEmpty: completedUnsuccessful)
                        }
                    }

                case .graceExpired:
                    if best != nil {
                        group.cancelAll()
                        if attemptedSources.isEmpty {
                            await cache.markExhaustive(
                                for: track.id,
                                preferredQuality: context.preferredQuality,
                                enabledSources: enabledSources,
                                strategy: strategy
                            )
                        }
                        return makeResolution(best: best, failedOrEmpty: completedUnsuccessful)
                    }
                }
            }

            if attemptedSources.isEmpty, best != nil, !Task.isCancelled {
                await cache.markExhaustive(
                    for: track.id,
                    preferredQuality: context.preferredQuality,
                    enabledSources: enabledSources,
                    strategy: strategy
                )
            }
            return makeResolution(best: best, failedOrEmpty: completedUnsuccessful)
        }
    }

    /// Lightweight URL-only pre-resolution for upcoming tracks (usable on both
    /// Wi-Fi and 5G/4G without downloading audio bytes).
    static func warmup(
        _ track: Track,
        enabledSources: Set<AudioSourceID>,
        context: AudioSourceResolveContext,
        strategy: UnblockStrategy = .qualityFirst,
        cache: UnblockResolutionCache = .shared
    ) async {
        guard !Task.isCancelled else { return }
        if let cached = await cache.bestCached(
            for: track.id,
            enabledSources: enabledSources,
            excluding: []
        ) {
            let targetRank = min(context.preferredQuality.qualityRank, AudioQuality.lossless.qualityRank)
            if strategy == .fastest || cached.qualityRank >= targetRank {
                return
            }
            let exhaustive = await cache.isExhaustive(
                for: track.id,
                preferredQuality: context.preferredQuality,
                enabledSources: enabledSources,
                strategy: strategy
            )
            if exhaustive {
                return
            }
        }
        _ = await resolve(
            track,
            enabledSources: enabledSources,
            excluding: [],
            context: context,
            strategy: strategy,
            cache: cache
        )
    }

    static func invalidateCache(trackID: Int, sourceID: AudioSourceID? = nil) async {
        await UnblockResolutionCache.shared.invalidate(trackID: trackID, sourceID: sourceID)
    }

    private static func makeResolution(
        best: ResolvedAudioSource?,
        failedOrEmpty: Set<AudioSourceID>
    ) -> Resolution {
        var attempted = failedOrEmpty
        if let best {
            attempted.insert(best.id)
        }
        return Resolution(source: best, attemptedSources: attempted)
    }

    private static func isBetter(_ candidate: ResolvedAudioSource, than current: ResolvedAudioSource?) -> Bool {
        guard let current else { return true }
        if candidate.qualityRank != current.qualityRank {
            return candidate.qualityRank > current.qualityRank
        }
        return (candidate.bitrateKbps ?? 0) > (current.bitrateKbps ?? 0)
    }

    private static func runProvider(
        _ provider: any AudioSourceProvider,
        track: Track,
        context: AudioSourceResolveContext,
        timeoutSeconds: TimeInterval
    ) async -> RaceEvent {
        await withTaskGroup(of: RaceEvent.self) { group in
            group.addTask {
                do {
                    let result = try await provider.resolve(track: track, context: context)
                    return .providerFinished(sourceID: provider.id, result: result, errored: false)
                } catch {
                    if !Task.isCancelled {
                        logFailure(source: provider.id, operation: "resolve", error: error)
                    }
                    return .providerFinished(sourceID: provider.id, result: nil, errored: !Task.isCancelled)
                }
            }
            group.addTask {
                let nanos = UInt64(max(0.5, timeoutSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                return .providerFinished(sourceID: provider.id, result: nil, errored: true)
            }
            let first = await group.next() ?? .providerFinished(sourceID: provider.id, result: nil, errored: false)
            group.cancelAll()
            return first
        }
    }

    private static func logFailure(source: AudioSourceID, operation: String, error: Error) {
        log.error(
            "source=\(source.rawValue, privacy: .public) operation=\(operation, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
        )
    }
}
