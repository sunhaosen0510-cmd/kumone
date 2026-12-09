import Foundation

struct CustomAudioSourceProvider: AudioSourceProvider {
    let id: AudioSourceID = .custom
    let displayName = AudioSourceID.custom.displayName

    private let httpClient: AudioSourceClient

    init(httpClient: AudioSourceClient = .shared) {
        self.httpClient = httpClient
    }

    func resolve(track: Track, context: AudioSourceResolveContext) async throws -> ResolvedAudioSource? {
        let trimmedTemplate = context.customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTemplate.isEmpty else { return nil }

        guard let requestURL = Self.buildRequestURL(
            template: trimmedTemplate,
            track: track,
            preferredQuality: context.preferredQuality
        ) else {
            throw AudioSourceProviderError.invalidURL
        }

        let data = try await httpClient.data(
            from: requestURL,
            source: id,
            operation: "resolve",
            headers: context.customEndpointHeaders,
            timeoutInterval: 7
        )

        return try Self.parseResponse(
            data: data,
            track: track,
            sourceID: id,
            displayName: displayName
        )
    }

    static func buildRequestURL(
        template: String,
        track: Track,
        preferredQuality: AudioQuality
    ) -> URL? {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let bitrateParam: String = {
            switch preferredQuality {
            case .hires, .lossless: return "999"
            case .exhigh, .higher: return "320"
            case .standard: return "128"
            }
        }()

        let encodedName = track.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let encodedArtist = (track.artists.first?.name ?? "")
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""

        let hasPlaceholder = trimmed.contains("{id}")
            || trimmed.contains("{name}")
            || trimmed.contains("{artist}")
            || trimmed.contains("{br}")
            || trimmed.contains("{level}")
            || trimmed.contains("{source}")

        let urlString: String
        if hasPlaceholder {
            urlString = trimmed
                .replacingOccurrences(of: "{id}", with: String(track.id))
                .replacingOccurrences(of: "{name}", with: encodedName)
                .replacingOccurrences(of: "{artist}", with: encodedArtist)
                .replacingOccurrences(of: "{br}", with: bitrateParam)
                .replacingOccurrences(of: "{level}", with: preferredQuality.rawValue)
                .replacingOccurrences(of: "{source}", with: Upstream.tag)
        } else {
            let separator = trimmed.contains("?") ? "&" : "?"
            urlString = "\(trimmed)\(separator)id=\(track.id)&br=\(bitrateParam)&name=\(encodedName)&artist=\(encodedArtist)"
        }

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    static func parseResponse(
        data: Data,
        track: Track,
        sourceID: AudioSourceID = .custom,
        displayName: String = AudioSourceID.custom.displayName
    ) throws -> ResolvedAudioSource? {
        if let json = try? JSONSerialization.jsonObject(with: data) {
            let payload: [String: Any]?
            if let dict = json as? [String: Any] {
                if dict["url"] is String {
                    payload = dict
                } else if let nested = dict["data"] as? [String: Any] {
                    payload = nested
                } else if let list = dict["data"] as? [[String: Any]], let first = list.first {
                    payload = first
                } else {
                    payload = nil
                }
            } else if let list = json as? [[String: Any]] {
                payload = list.first
            } else {
                payload = nil
            }

            guard let payload,
                  let rawURL = payload["url"] as? String,
                  !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return nil }

            let rawBitrate = (payload["br"] as? Int)
                ?? Int((payload["br"] as? String) ?? "")
                ?? (payload["bitrate"] as? Int)
            let bitrateKbps: Int? = rawBitrate.flatMap { value in
                guard value > 0 else { return nil }
                return value > 10_000 ? value / 1_000 : value
            }

            let rawDuration = (payload["time"] as? Int)
                ?? (payload["duration"] as? Int)
            let durationMS: Int? = rawDuration.flatMap { value in
                guard value > 0 else { return nil }
                return value < 10_000 ? value * 1_000 : value
            }

            guard AudioSourceTrackMatcher.isAcceptableResolvedDuration(
                trackDurationMS: track.durationMS,
                resolvedDurationMS: durationMS
            ) else { return nil }

            let size = (payload["size"] as? Int64)
                ?? (payload["size"] as? Int).map(Int64.init)
            let ext = (payload["type"] as? String)?.lowercased()
                ?? (url.pathExtension.isEmpty ? nil : url.pathExtension.lowercased())
            let headers = payload["headers"] as? [String: String] ?? [:]

            return ResolvedAudioSource(
                id: sourceID,
                displayName: displayName,
                url: url,
                headers: headers,
                bitrateKbps: bitrateKbps,
                fileExtension: ext,
                byteCount: size,
                durationMS: durationMS
            )
        }

        if let text = String(data: data, encoding: .utf8),
           let range = text.range(of: #"https?://[^\s$"]+"#, options: .regularExpression),
           let url = URL(string: String(text[range])) {
            return ResolvedAudioSource(
                id: sourceID,
                displayName: displayName,
                url: url
            )
        }

        throw AudioSourceProviderError.invalidResponse
    }

    /// Parses user-entered header lines (`Key: Value`, one per line).
    static func parseHeaderLines(_ raw: String) -> [String: String] {
        var headers: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            headers[key] = value
        }
        return headers
    }

    static func testConnection(
        urlTemplate: String,
        headers: [String: String],
        httpClient: AudioSourceClient = .shared
    ) async -> Result<String, Error> {
        let sampleTrackData = Data(
            """
            {
              "id": 186016,
              "name": "晴天",
              "ar": [{"id": 6452, "name": "周杰伦"}],
              "al": {"id": 18905, "name": "叶惠美", "picUrl": null},
              "dt": 269000
            }
            """.utf8
        )
        guard let sampleTrack = try? JSONDecoder().decode(Track.self, from: sampleTrackData) else {
            return .failure(AudioSourceProviderError.invalidResponse)
        }
        let provider = CustomAudioSourceProvider(httpClient: httpClient)
        let context = AudioSourceResolveContext(
            preferredQuality: .exhigh,
            customEndpointURL: urlTemplate,
            customEndpointHeaders: headers
        )
        do {
            if let resolved = try await provider.resolve(track: sampleTrack, context: context) {
                return .success(String(localized: "连接成功（返回 \(resolved.badgeText)）"))
            }
            return .failure(AudioSourceProviderError.missingStreamURL)
        } catch {
            return .failure(error)
        }
    }
}
