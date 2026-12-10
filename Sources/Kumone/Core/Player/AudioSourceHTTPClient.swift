import Foundation
import os.log

enum AudioSourceError: LocalizedError, Sendable {
    case invalidURL
    case invalidResponse
    case httpStatus(Int)
    case transport(URLError.Code)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid audio-source URL"
        case .invalidResponse: return "Invalid audio-source HTTP response"
        case .httpStatus(let status): return "Audio-source HTTP status \(status)"
        case .transport(let code): return "Audio-source network error \(code.rawValue)"
        }
    }
}

struct AudioSourceClient: Sendable {
    static let shared = AudioSourceClient()

    private static let log = Logger(subsystem: "sb.moe.kumone", category: "audio-source")
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
            return
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        self.session = URLSession(configuration: configuration)
    }

    func data(
        from urlString: String,
        source: AudioSourceID,
        operation: String,
        userAgent: String = "Mozilla/5.0",
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval = 8
    ) async throws -> Data {
        guard let url = URL(string: urlString) else { throw AudioSourceError.invalidURL }
        return try await data(
            from: url,
            source: source,
            operation: operation,
            userAgent: userAgent,
            headers: headers,
            timeoutInterval: timeoutInterval
        )
    }

    func data(
        from url: URL,
        source: AudioSourceID,
        operation: String,
        userAgent: String = "Mozilla/5.0",
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval = 8
    ) async throws -> Data {
        let (data, _) = try await response(
            from: url,
            source: source,
            operation: operation,
            userAgent: userAgent,
            headers: headers,
            timeoutInterval: timeoutInterval
        )
        return data
    }

    func response(
        from url: URL,
        source: AudioSourceID,
        operation: String,
        userAgent: String = "Mozilla/5.0",
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval = 8
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try await execute(request, source: source, operation: operation)
    }

    func headContentLength(
        for url: URL,
        source: AudioSourceID,
        operation: String = "head-size",
        userAgent: String = "Mozilla/5.0",
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval = 3.5
    ) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeoutInterval
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode)
            else { return nil }
            if let raw = http.value(forHTTPHeaderField: "Content-Length"),
               let length = Int64(raw), length > 0 {
                return length
            }
            return http.expectedContentLength > 0 ? http.expectedContentLength : nil
        } catch {
            return nil
        }
    }

    private func execute(
        _ request: URLRequest,
        source: AudioSourceID,
        operation: String
    ) async throws -> (Data, HTTPURLResponse) {
        let startedAt = Date()
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                logFailure(source: source, operation: operation, url: request.url, detail: "non-http", startedAt: startedAt)
                throw AudioSourceError.invalidResponse
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                logFailure(
                    source: source,
                    operation: operation,
                    url: request.url,
                    detail: "status=\(httpResponse.statusCode)",
                    startedAt: startedAt
                )
                throw AudioSourceError.httpStatus(httpResponse.statusCode)
            }
            return (data, httpResponse)
        } catch let error as AudioSourceError {
            throw error
        } catch let error as URLError {
            logFailure(
                source: source,
                operation: operation,
                url: request.url,
                detail: "url-error=\(error.code.rawValue)",
                startedAt: startedAt
            )
            throw AudioSourceError.transport(error.code)
        } catch {
            logFailure(source: source, operation: operation, url: request.url, detail: "unexpected", startedAt: startedAt)
            throw error
        }
    }

    private func logFailure(
        source: AudioSourceID,
        operation: String,
        url: URL?,
        detail: String,
        startedAt: Date
    ) {
        let elapsedMS = Int(Date().timeIntervalSince(startedAt) * 1_000)
        Self.log.error(
            "source=\(source.rawValue, privacy: .public) operation=\(operation, privacy: .public) host=\(url?.host ?? "", privacy: .public) detail=\(detail, privacy: .public) elapsed-ms=\(elapsedMS, privacy: .public)"
        )
    }
}
