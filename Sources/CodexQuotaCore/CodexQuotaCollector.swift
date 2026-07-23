import Foundation

public protocol CodexQuotaLiveLimitProviding: Sendable {
    func currentLimits(timeout: TimeInterval) -> [QuotaLimit]?
}

public protocol CodexTokenUsageProviding: Sendable {
    func currentDailyTokenUsage(timeout: TimeInterval) -> [CodexDailyTokenBucket]?
}

public struct CodexQuotaCollector: Sendable {
    public var scanner: RolloutLogScanner
    public var eventCache: RolloutParsedEventCache?
    public var liveLimitProvider: (any CodexQuotaLiveLimitProviding)?
    public var tokenUsageProvider: (any CodexTokenUsageProviding)?

    public init(
        scanner: RolloutLogScanner = RolloutLogScanner(),
        eventCache: RolloutParsedEventCache? = nil,
        liveLimitProvider: (any CodexQuotaLiveLimitProviding)? = nil,
        tokenUsageProvider: (any CodexTokenUsageProviding)? = nil
    ) {
        self.scanner = scanner
        self.eventCache = eventCache
        self.liveLimitProvider = liveLimitProvider
        self.tokenUsageProvider = tokenUsageProvider
    }

    public func collect(from codexRoot: URL, now: Date = Date(), calendar: Calendar = .current) -> QuotaSnapshot {
        let rootPath = codexRoot.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: rootPath) else {
            return .error("找不到 Codex 数据目录", now: now, rootPath: rootPath)
        }

        let files = scanner.rolloutFiles(in: codexRoot, now: now)
        eventCache?.retainOnly(paths: Set(files.map { $0.standardizedFileURL.path }))
        var events: [RolloutTokenEvent] = []
        var seen = Set<String>()

        for file in files {
            let parsedEvents = eventCache?.events(for: file) ?? RolloutLogParser.parseFile(at: file)
            for event in parsedEvents {
                guard seen.insert(event.duplicateKey).inserted else {
                    continue
                }
                events.append(event)
            }
        }

        let hasLiveLimitProvider = liveLimitProvider != nil
        let liveLimits = liveLimitProvider?.currentLimits(timeout: 8)
        let hasTokenUsageProvider = tokenUsageProvider != nil
        let officialTokenUsage = tokenUsageProvider?.currentDailyTokenUsage(timeout: 8)
        return QuotaSnapshotBuilder.build(
            events: events,
            rootPath: rootPath,
            scannedFileCount: files.count,
            now: now,
            calendar: calendar,
            liveLimits: liveLimits,
            allowsLogLimitFallback: !hasLiveLimitProvider,
            officialTokenUsage: officialTokenUsage,
            allowsLogTokenFallback: !hasTokenUsageProvider
        )
    }
}

enum QuotaSnapshotBuilder {
    static func build(
        events: [RolloutTokenEvent],
        rootPath: String,
        scannedFileCount: Int,
        now: Date,
        calendar: Calendar,
        liveLimits: [QuotaLimit]? = nil,
        allowsLogLimitFallback: Bool = true,
        officialTokenUsage: [CodexDailyTokenBucket]? = nil,
        allowsLogTokenFallback: Bool = true
    ) -> QuotaSnapshot {
        guard !events.isEmpty || liveLimits != nil || officialTokenUsage != nil else {
            return QuotaSnapshot(
                updatedAt: now,
                status: .empty,
                limits: QuotaLimit.defaultLimits(),
                trend: DailyTokenUsage.emptyLastFiveDays(now: now, calendar: calendar),
                dailyAverageTokens: 0,
                source: SnapshotSource(rootPath: rootPath, scannedFileCount: scannedFileCount, parsedEventCount: 0, latestEventAt: nil),
                message: "运行 Codex 后会显示额度数据"
            )
        }

        let sortedEvents = events.sorted { $0.timestamp < $1.timestamp }
        let latestEventAt = sortedEvents.last?.timestamp
        let latestRateLimitEvent = allowsLogLimitFallback
            ? latestCodexRateLimitEvent(in: sortedEvents)
            : nil
        let trend: [DailyTokenUsage]
        let tokenUsageOrigin: TokenUsageOrigin?
        if let officialTokenUsage {
            trend = buildOfficialTrend(from: officialTokenUsage)
            tokenUsageOrigin = .codexProfile
        } else if allowsLogTokenFallback {
            trend = buildTrend(from: events, now: now, calendar: calendar)
            tokenUsageOrigin = .rolloutLogs
        } else {
            trend = DailyTokenUsage.emptyLastFiveDays(now: now, calendar: calendar)
            tokenUsageOrigin = nil
        }
        let dailyAverage = trend.isEmpty ? 0 : trend.reduce(0) { $0 + $1.tokens } / trend.count
        let limits = liveLimits ?? buildLimits(from: latestRateLimitEvent)
        let message: String?
        if limits.allSatisfy({ $0.usedPercent == nil }) {
            message = "已找到 token 历史，但暂无额度窗口数据"
        } else if !allowsLogTokenFallback && officialTokenUsage == nil {
            message = "官方 Token 暂不可用"
        } else {
            message = nil
        }

        return QuotaSnapshot(
            updatedAt: now,
            status: .ready,
            limits: limits,
            trend: trend,
            dailyAverageTokens: dailyAverage,
            source: SnapshotSource(
                rootPath: rootPath,
                scannedFileCount: scannedFileCount,
                parsedEventCount: events.count,
                latestEventAt: latestEventAt,
                tokenUsageOrigin: tokenUsageOrigin
            ),
            message: message
        )
    }

    private static func latestCodexRateLimitEvent(in sortedEvents: [RolloutTokenEvent]) -> RolloutTokenEvent? {
        let rateLimitEvents = sortedEvents.filter { $0.primary != nil || $0.secondary != nil }
        return rateLimitEvents.last { $0.limitID?.lowercased() == "codex" }
            ?? rateLimitEvents.last { $0.limitID == nil }
    }

    private static func buildLimits(from event: RolloutTokenEvent?) -> [QuotaLimit] {
        guard let event else {
            return QuotaLimit.defaultLimits()
        }

        let windows = [event.primary, event.secondary].compactMap { window in
            window.map {
                QuotaWindowValue(
                    usedPercent: $0.usedPercent,
                    resetsAt: $0.resetsAt,
                    windowMinutes: $0.windowMinutes
                )
            }
        }

        return QuotaLimitNormalizer.normalize(windows) ?? QuotaLimit.defaultLimits()
    }

    private static func buildTrend(from events: [RolloutTokenEvent], now: Date, calendar: Calendar) -> [DailyTokenUsage] {
        let dayStarts = TrendCalendar.lastFiveDayStarts(now: now, calendar: calendar)
        guard let firstDay = dayStarts.first, let lastDay = dayStarts.last else {
            return []
        }

        var buckets = Dictionary(uniqueKeysWithValues: dayStarts.map { (TrendCalendar.dayKey(for: $0, calendar: calendar), 0) })

        for event in events {
            let dayStart = calendar.startOfDay(for: event.timestamp)
            guard dayStart >= firstDay, dayStart <= lastDay else {
                continue
            }
            let key = TrendCalendar.dayKey(for: dayStart, calendar: calendar)
            buckets[key, default: 0] += event.lastTotalTokens
        }

        return dayStarts.map { dayStart in
            let key = TrendCalendar.dayKey(for: dayStart, calendar: calendar)
            return DailyTokenUsage(
                dayKey: key,
                label: TrendCalendar.shortLabel(for: dayStart, calendar: calendar),
                tokens: buckets[key, default: 0]
            )
        }
    }

    private static func buildOfficialTrend(from dailyUsage: [CodexDailyTokenBucket]) -> [DailyTokenUsage] {
        let serverBuckets = Dictionary(dailyUsage.map { ($0.dayKey, $0.tokens) }, uniquingKeysWith: max)

        return serverBuckets.keys.sorted().suffix(5).map { key in
            return DailyTokenUsage(
                dayKey: key,
                label: String(key.suffix(5)),
                tokens: serverBuckets[key, default: 0]
            )
        }
    }
}
