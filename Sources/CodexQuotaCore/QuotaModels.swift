import Foundation

public enum QuotaConstants {
    public static let appGroupIdentifier = "group.com.guohuaz.CodexQuota"
    public static let widgetBundleIdentifier = "com.guohuaz.CodexQuota.Widget"
    public static let supportDirectoryName = "CodexQuota"
    public static let snapshotFileName = "quota-snapshot.json"
    public static let staleAfterSeconds: TimeInterval = 45 * 60
    public static let manualRefreshURLScheme = "codexquota"
    public static let manualRefreshURLHost = "refresh"
    public static let manualRefreshURL = URL(string: "\(manualRefreshURLScheme)://\(manualRefreshURLHost)")!

    public static func isManualRefreshURL(_ url: URL) -> Bool {
        url.scheme?.caseInsensitiveCompare(manualRefreshURLScheme) == .orderedSame
            && url.host?.caseInsensitiveCompare(manualRefreshURLHost) == .orderedSame
    }
}

public enum SnapshotStatus: String, Codable, Equatable, Sendable {
    case ready
    case empty
    case stale
    case error
}

public enum RefreshFeedbackState: String, Codable, Equatable, Sendable {
    case refreshing
    case succeeded
    case failed
}

public struct RefreshFeedback: Codable, Equatable, Sendable {
    public var state: RefreshFeedbackState
    public var expiresAt: Date?

    public init(state: RefreshFeedbackState, expiresAt: Date? = nil) {
        self.state = state
        self.expiresAt = expiresAt
    }
}

public struct QuotaSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var updatedAt: Date
    public var status: SnapshotStatus
    public var limits: [QuotaLimit]
    public var trend: [DailyTokenUsage]
    public var dailyAverageTokens: Int
    public var source: SnapshotSource
    public var message: String?
    public var refreshFeedback: RefreshFeedback?

    public init(
        version: Int = 1,
        updatedAt: Date,
        status: SnapshotStatus,
        limits: [QuotaLimit],
        trend: [DailyTokenUsage],
        dailyAverageTokens: Int,
        source: SnapshotSource,
        message: String? = nil,
        refreshFeedback: RefreshFeedback? = nil
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.status = status
        self.limits = limits
        self.trend = trend
        self.dailyAverageTokens = dailyAverageTokens
        self.source = source
        self.message = message
        self.refreshFeedback = refreshFeedback
    }

    public func markingStaleIfNeeded(now: Date = Date()) -> QuotaSnapshot {
        guard status == .ready, now.timeIntervalSince(updatedAt) > QuotaConstants.staleAfterSeconds else {
            return self
        }

        var copy = self
        copy.status = .stale
        copy.message = "数据已超过 45 分钟未刷新"
        return copy
    }

    public func clearingExpiredRefreshFeedback(now: Date = Date()) -> QuotaSnapshot {
        guard let expiresAt = refreshFeedback?.expiresAt, expiresAt <= now else {
            return self
        }

        var copy = self
        copy.refreshFeedback = nil
        return copy
    }

    public func activeRefreshFeedback(now: Date = Date()) -> RefreshFeedback? {
        clearingExpiredRefreshFeedback(now: now).refreshFeedback
    }

    public func preservingStableValues(from previous: QuotaSnapshot, now: Date = Date()) -> QuotaSnapshot {
        guard previous.hasDisplayableQuotaData else {
            return self
        }

        if status == .empty || status == .error {
            return previous.markingStaleIfNeeded(now: now)
        }

        guard status == .ready else {
            return self
        }

        var stabilized = self

        if source.tokenUsageOrigin == nil,
           previous.source.tokenUsageOrigin == .codexProfile,
           previous.hasDisplayableTokenData {
            stabilized.status = .stale
            stabilized.trend = previous.trend
            stabilized.dailyAverageTokens = previous.dailyAverageTokens
            stabilized.source.tokenUsageOrigin = previous.source.tokenUsageOrigin
            stabilized.message = "官方 Token 暂不可用，保留上次成功结果"
        }

        if !stabilized.hasDisplayableLimitData && previous.hasDisplayableLimitData {
            return stabilized.preservingLimits(
                from: previous,
                message: "实时额度暂不可用，保留上次成功结果"
            )
        }

        if stabilized.hasSuspiciousFullQuotaReset(comparedTo: previous) {
            return stabilized.preservingLimits(
                from: previous,
                message: "额度数据异常，保留上次成功结果"
            )
        }

        return stabilized
    }

    public var hasDisplayableQuotaData: Bool {
        hasDisplayableLimitData || trend.contains { $0.tokens > 0 }
    }

    public var hasDisplayableLimitData: Bool {
        limits.contains { $0.remainingPercent != nil || $0.isUnlimited == true }
    }

    public var hasDisplayableTokenData: Bool {
        trend.contains { $0.tokens > 0 }
    }

    public static func placeholder(now: Date = Date()) -> QuotaSnapshot {
        QuotaSnapshot(
            updatedAt: now,
            status: .empty,
            limits: QuotaLimit.defaultLimits(),
            trend: DailyTokenUsage.emptyLastFiveDays(now: now),
            dailyAverageTokens: 0,
            source: SnapshotSource(rootPath: "", scannedFileCount: 0, parsedEventCount: 0, latestEventAt: nil),
            message: "运行 Codex 后会显示额度数据"
        )
    }

    public static func error(_ message: String, now: Date = Date(), rootPath: String = "") -> QuotaSnapshot {
        QuotaSnapshot(
            updatedAt: now,
            status: .error,
            limits: QuotaLimit.defaultLimits(),
            trend: DailyTokenUsage.emptyLastFiveDays(now: now),
            dailyAverageTokens: 0,
            source: SnapshotSource(rootPath: rootPath, scannedFileCount: 0, parsedEventCount: 0, latestEventAt: nil),
            message: message
        )
    }

    private func hasSuspiciousFullQuotaReset(comparedTo previous: QuotaSnapshot) -> Bool {
        for limit in limits {
            guard let remaining = limit.remainingPercent,
                  remaining >= 99.5,
                  let previousLimit = previous.limits.first(where: { $0.id == limit.id }),
                  let previousRemaining = previousLimit.remainingPercent,
                  previousRemaining < 99.5,
                  let previousReset = previousLimit.resetsAt
            else {
                continue
            }

            if updatedAt >= previousReset {
                continue
            }

            if let currentReset = limit.resetsAt,
               currentReset > previousReset,
               currentReset > updatedAt {
                continue
            }

            return true
        }

        return false
    }

    private func preservingLimits(from previous: QuotaSnapshot, message: String) -> QuotaSnapshot {
        var copy = self
        copy.status = .stale
        copy.limits = previous.limits
        copy.message = message
        return copy
    }
}

public struct QuotaLimit: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var usedPercent: Double?
    public var remainingPercent: Double?
    public var resetsAt: Date?
    public var windowMinutes: Int?
    public var isUnlimited: Bool?

    public init(
        id: String,
        label: String,
        usedPercent: Double?,
        resetsAt: Date?,
        windowMinutes: Int?,
        isUnlimited: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.usedPercent = usedPercent.map { min(100, max(0, $0)) }
        self.remainingPercent = usedPercent.map { min(100, max(0, 100 - $0)) }
        self.resetsAt = resetsAt
        self.windowMinutes = windowMinutes
        self.isUnlimited = isUnlimited
    }

    public static func defaultLimits() -> [QuotaLimit] {
        [
            QuotaLimit(id: "primary", label: "5小时", usedPercent: nil, resetsAt: nil, windowMinutes: 300),
            QuotaLimit(id: "secondary", label: "周限额", usedPercent: nil, resetsAt: nil, windowMinutes: 10_080)
        ]
    }
}

struct QuotaWindowValue: Equatable, Sendable {
    var usedPercent: Double?
    var resetsAt: Date?
    var windowMinutes: Int
}

enum QuotaLimitNormalizer {
    static let fiveHourMinutes = 300
    static let weeklyMinutes = 10_080

    static func normalize(_ windows: [QuotaWindowValue]) -> [QuotaLimit]? {
        guard !windows.isEmpty else {
            return nil
        }

        let fiveHourWindow = windows.first { $0.windowMinutes == fiveHourMinutes }
        let weeklyWindow = windows.first { $0.windowMinutes == weeklyMinutes }
        guard fiveHourWindow != nil || weeklyWindow != nil else {
            return nil
        }

        let fiveHourLimit: QuotaLimit
        if let fiveHourWindow {
            fiveHourLimit = makeLimit(
                from: fiveHourWindow,
                id: "primary",
                label: "5小时"
            )
        } else if weeklyWindow != nil {
            fiveHourLimit = QuotaLimit(
                id: "primary",
                label: "5小时",
                usedPercent: nil,
                resetsAt: nil,
                windowMinutes: fiveHourMinutes,
                isUnlimited: true
            )
        } else {
            fiveHourLimit = QuotaLimit.defaultLimits()[0]
        }

        let weeklyLimit = weeklyWindow.map {
            makeLimit(from: $0, id: "secondary", label: "周限额")
        } ?? QuotaLimit.defaultLimits()[1]

        return [fiveHourLimit, weeklyLimit]
    }

    private static func makeLimit(
        from window: QuotaWindowValue,
        id: String,
        label: String
    ) -> QuotaLimit {
        QuotaLimit(
            id: id,
            label: label,
            usedPercent: window.usedPercent,
            resetsAt: window.resetsAt,
            windowMinutes: window.windowMinutes,
            isUnlimited: false
        )
    }
}

public struct DailyTokenUsage: Codable, Equatable, Sendable, Identifiable {
    public var id: String { dayKey }
    public var dayKey: String
    public var label: String
    public var tokens: Int

    public init(dayKey: String, label: String, tokens: Int) {
        self.dayKey = dayKey
        self.label = label
        self.tokens = max(0, tokens)
    }

    public static func emptyLastFiveDays(now: Date = Date(), calendar: Calendar = .current) -> [DailyTokenUsage] {
        TrendCalendar.lastFiveDayStarts(now: now, calendar: calendar).map { dayStart in
            DailyTokenUsage(
                dayKey: TrendCalendar.dayKey(for: dayStart, calendar: calendar),
                label: TrendCalendar.shortLabel(for: dayStart, calendar: calendar),
                tokens: 0
            )
        }
    }
}

public struct CodexDailyTokenBucket: Equatable, Sendable {
    public var dayKey: String
    public var tokens: Int

    public init(dayKey: String, tokens: Int) {
        self.dayKey = dayKey
        self.tokens = max(0, tokens)
    }
}

public enum TokenUsageOrigin: String, Codable, Equatable, Sendable {
    case codexProfile
    case rolloutLogs
}

public struct SnapshotSource: Codable, Equatable, Sendable {
    public var rootPath: String
    public var scannedFileCount: Int
    public var parsedEventCount: Int
    public var latestEventAt: Date?
    public var generatedBy: String
    public var tokenUsageOrigin: TokenUsageOrigin?

    public init(
        rootPath: String,
        scannedFileCount: Int,
        parsedEventCount: Int,
        latestEventAt: Date?,
        generatedBy: String = "CodexQuotaCollector",
        tokenUsageOrigin: TokenUsageOrigin? = nil
    ) {
        self.rootPath = rootPath
        self.scannedFileCount = scannedFileCount
        self.parsedEventCount = parsedEventCount
        self.latestEventAt = latestEventAt
        self.generatedBy = generatedBy
        self.tokenUsageOrigin = tokenUsageOrigin
    }
}
