import Foundation

public final class CodexProfileTokenProvider: CodexTokenUsageProviding, @unchecked Sendable {
    private struct AuthFile: Decodable {
        struct Tokens: Decodable {
            var accessToken: String
            var accountID: String

            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case accountID = "account_id"
            }
        }

        var tokens: Tokens
    }

    private struct ProfileResponse: Decodable {
        struct Stats: Decodable {
            struct DailyUsageBucket: Decodable {
                var startDate: String
                var tokens: Int

                enum CodingKeys: String, CodingKey {
                    case startDate = "start_date"
                    case tokens
                }
            }

            var dailyUsageBuckets: [DailyUsageBucket]?

            enum CodingKeys: String, CodingKey {
                case dailyUsageBuckets = "daily_usage_buckets"
            }
        }

        var stats: Stats
    }

    private final class PendingResult: @unchecked Sendable {
        let lock = NSLock()
        var buckets: [CodexDailyTokenBucket]?

        func set(_ value: [CodexDailyTokenBucket]?) {
            lock.lock()
            buckets = value
            lock.unlock()
        }

        func get() -> [CodexDailyTokenBucket]? {
            lock.lock()
            defer { lock.unlock() }
            return buckets
        }
    }

    private let authURL: URL
    private let endpoint: URL
    private let session: URLSession

    public init(
        authURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json"),
        endpoint: URL = URL(string: "https://chatgpt.com/backend-api/wham/profiles/me")!,
        session: URLSession? = nil
    ) {
        self.authURL = authURL
        self.endpoint = endpoint

        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration)
        }
    }

    public func currentDailyTokenUsage(timeout: TimeInterval = 5) -> [CodexDailyTokenBucket]? {
        guard let credentials = loadCredentials() else {
            return nil
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("codex-quota-widget/1.0", forHTTPHeaderField: "User-Agent")

        let semaphore = DispatchSemaphore(value: 0)
        let result = PendingResult()
        let task = session.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }

            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let data,
                  let profile = try? JSONDecoder().decode(ProfileResponse.self, from: data),
                  let dailyUsageBuckets = profile.stats.dailyUsageBuckets
            else {
                return
            }

            result.set(dailyUsageBuckets.map {
                CodexDailyTokenBucket(dayKey: $0.startDate, tokens: $0.tokens)
            })
        }

        task.resume()
        guard semaphore.wait(timeout: .now() + timeout + 0.5) == .success else {
            task.cancel()
            return nil
        }

        return result.get()
    }

    private func loadCredentials() -> AuthFile.Tokens? {
        guard let data = try? Data(contentsOf: authURL) else {
            return nil
        }
        return try? JSONDecoder().decode(AuthFile.self, from: data).tokens
    }
}
