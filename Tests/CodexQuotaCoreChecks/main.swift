import Foundation
import CodexQuotaCore

enum CheckFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else {
        throw CheckFailure.failed(message)
    }
}

func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        throw CheckFailure.failed(message)
    }
    return value
}

@main
struct CodexQuotaCoreChecks {
    static func main() throws {
        let checks = CodexQuotaCoreChecks()
        try checks.parseTokenCountLineWithRateLimits()
        try checks.collectorBuildsFiveDayTrendAndDeduplicatesArchivedCopy()
        try checks.collectorUsesLiveLimitsWhenAvailable()
        try checks.collectorDoesNotMixLogLimitsWhenLiveProviderFails()
        try checks.collectorUsesOfficialProfileTokenBuckets()
        try checks.officialProfileTrendDoesNotInventLocalDayZero()
        try checks.collectorDoesNotFallbackToLogsWhenOfficialTokenRequestFails()
        try checks.liveProviderTreatsMissingPercentAsUnknown()
        try checks.liveProviderMapsWeeklyOnlySchemaToUnlimitedFiveHour()
        try checks.collectorFallbackPrefersCodexRateLimitOverModelSpecificLimit()
        try checks.collectorHandlesMissingRateLimitData()
        try checks.parserHandlesPayloadRateLimitsWithNullInfo()
        try checks.collectorIgnoresMalformedLinesAndReportsEmptyData()
        try checks.snapshotPreservesPreviousValuesWhenRefreshIsUnreliable()
        try checks.snapshotStaleThresholdCoversIdleRefreshInterval()
        try checks.scannerKeepsRecentHistoryAndActiveLongRunningSessions()
        try checks.resetLabelUsesTimeTodayAndDateForLaterDay()
        try checks.todayTokenLabelUsesCurrentDayWithFallback()
        try checks.snapshotStoreWritesAndLoadsMirrorURLs()
        print("CodexQuotaCoreChecks passed")
    }

    func parseTokenCountLineWithRateLimits() throws {
        let line = tokenLine(
            timestamp: "2026-06-13T04:31:44.529Z",
            lastTotal: 25_314,
            cumulativeTotal: 25_314,
            primaryUsed: 21,
            secondaryUsed: 9
        )

        let event = try require(RolloutLogParser.parseLine(line), "expected token_count event")
        try check(event.lastTotalTokens == 25_314, "last token count mismatch")
        try check(event.cumulativeTotalTokens == 25_314, "cumulative token count mismatch")
        try check(event.primary?.usedPercent == 21, "primary used percent mismatch")
        try check(event.primary?.windowMinutes == 300, "primary window mismatch")
        try check(event.primary?.resetsAt == Date(timeIntervalSince1970: 1_781_334_127), "primary reset mismatch")
        try check(event.secondary?.usedPercent == 9, "secondary used percent mismatch")
        try check(event.secondary?.windowMinutes == 10_080, "secondary window mismatch")
    }

    func collectorBuildsFiveDayTrendAndDeduplicatesArchivedCopy() throws {
        let root = try makeTemporaryCodexRoot()
        let active = tokenLine(timestamp: "2026-06-09T08:00:00.000Z", lastTotal: 100, cumulativeTotal: 100)
            + "\n"
            + tokenLine(timestamp: "2026-06-10T08:00:00.000Z", lastTotal: 200, cumulativeTotal: 300)
            + "\n"
            + tokenLine(
                timestamp: "2026-06-13T08:00:00.000Z",
                lastTotal: 300,
                cumulativeTotal: 600,
                primaryUsed: 42,
                secondaryUsed: 11
            )
        try writeFile(root: root, path: "sessions/2026/06/13/rollout-current.jsonl", contents: active)

        let duplicate = tokenLine(timestamp: "2026-06-10T08:00:00.000Z", lastTotal: 200, cumulativeTotal: 300)
        try writeFile(root: root, path: "archived_sessions/rollout-archived.jsonl", contents: duplicate)

        let snapshot = CodexQuotaCollector().collect(from: root, now: date("2026-06-13T12:00:00.000Z"), calendar: utcCalendar)

        try check(snapshot.status == .ready, "snapshot should be ready")
        try check(snapshot.source.scannedFileCount == 2, "scanned file count mismatch")
        try check(snapshot.source.parsedEventCount == 3, "parsed event count mismatch")
        try check(snapshot.limits[0].label == "5小时", "primary label mismatch")
        try check(snapshot.limits[0].remainingPercent == 58, "primary remaining mismatch")
        try check(snapshot.limits[1].label == "周限额", "secondary label mismatch")
        try check(snapshot.limits[1].remainingPercent == 89, "secondary remaining mismatch")
        try check(snapshot.trend.map(\.dayKey) == [
            "2026-06-09",
            "2026-06-10",
            "2026-06-11",
            "2026-06-12",
            "2026-06-13"
        ], "trend day keys mismatch")
        try check(snapshot.trend.map(\.tokens) == [100, 200, 0, 0, 300], "trend token buckets mismatch")
        try check(snapshot.dailyAverageTokens == 120, "daily average mismatch")
    }

    func collectorUsesLiveLimitsWhenAvailable() throws {
        let root = try makeTemporaryCodexRoot()
        let contents = tokenLine(
            timestamp: "2026-06-21T12:00:00.000Z",
            lastTotal: 300,
            cumulativeTotal: 600,
            primaryUsed: 1,
            secondaryUsed: 49,
            limitID: "codex"
        )
            + "\n"
            + tokenLine(
                timestamp: "2026-06-25T12:24:23.000Z",
                lastTotal: 400,
                cumulativeTotal: 1_000,
                primaryUsed: 0,
                secondaryUsed: 0,
                limitID: "codex_bengalfox"
            )

        try writeFile(root: root, path: "sessions/2026/06/25/rollout-current.jsonl", contents: contents)

        let liveLimits = [
            QuotaLimit(id: "primary", label: "5小时", usedPercent: 57, resetsAt: date("2026-06-25T15:22:00.000Z"), windowMinutes: 300),
            QuotaLimit(id: "secondary", label: "周限额", usedPercent: 28, resetsAt: date("2026-07-02T00:02:17.000Z"), windowMinutes: 10_080)
        ]
        let collector = CodexQuotaCollector(liveLimitProvider: FakeLiveLimitProvider(limits: liveLimits))
        let snapshot = collector.collect(from: root, now: date("2026-06-25T12:30:00.000Z"), calendar: utcCalendar)

        try check(snapshot.status == .ready, "snapshot should be ready")
        try check(snapshot.limits[0].remainingPercent == 43, "collector should use app-server primary remaining")
        try check(snapshot.limits[1].remainingPercent == 72, "collector should use app-server secondary remaining")
        try check(snapshot.trend.last?.tokens == 400, "trend should still come from logs")
    }

    func collectorDoesNotMixLogLimitsWhenLiveProviderFails() throws {
        let root = try makeTemporaryCodexRoot()
        let contents = tokenLine(
            timestamp: "2026-06-25T12:24:23.000Z",
            lastTotal: 400,
            cumulativeTotal: 1_000,
            primaryUsed: 1,
            secondaryUsed: 49,
            limitID: "codex"
        )

        try writeFile(root: root, path: "sessions/2026/06/25/rollout-current.jsonl", contents: contents)

        let collector = CodexQuotaCollector(liveLimitProvider: FakeLiveLimitProvider(limits: nil))
        let snapshot = collector.collect(from: root, now: date("2026-06-25T12:30:00.000Z"), calendar: utcCalendar)

        try check(snapshot.status == .ready, "snapshot with failed live provider should still include token history")
        try check(snapshot.trend.last?.tokens == 400, "trend should still come from logs when live provider fails")
        try check(snapshot.limits.allSatisfy { $0.remainingPercent == nil }, "failed live provider should not mix in log quota values")
    }

    func collectorUsesOfficialProfileTokenBuckets() throws {
        let root = try makeTemporaryCodexRoot()
        let localLog = tokenLine(
            timestamp: "2026-07-10T12:00:00.000Z",
            lastTotal: 1_131_065_399,
            cumulativeTotal: 1_131_065_399,
            primaryUsed: 3,
            secondaryUsed: 42,
            limitID: "codex"
        )
        try writeFile(root: root, path: "sessions/2026/07/10/rollout-current.jsonl", contents: localLog)

        let officialBuckets = [
            CodexDailyTokenBucket(dayKey: "2026-07-06", tokens: 76_055_121),
            CodexDailyTokenBucket(dayKey: "2026-07-07", tokens: 130_600_661),
            CodexDailyTokenBucket(dayKey: "2026-07-08", tokens: 185_065_251),
            CodexDailyTokenBucket(dayKey: "2026-07-09", tokens: 23_172_953),
            CodexDailyTokenBucket(dayKey: "2026-07-10", tokens: 96_266_428),
        ]
        let collector = CodexQuotaCollector(
            tokenUsageProvider: FakeTokenUsageProvider(buckets: officialBuckets)
        )
        let snapshot = collector.collect(
            from: root,
            now: date("2026-07-10T13:00:00.000Z"),
            calendar: utcCalendar
        )

        try check(snapshot.trend.map(\.tokens) == officialBuckets.map(\.tokens), "trend should use official profile buckets")
        try check(snapshot.trend.last?.tokens == 96_266_428, "today should match the official profile bucket")
        try check(snapshot.source.tokenUsageOrigin == .codexProfile, "snapshot should record the official token origin")
    }

    func officialProfileTrendDoesNotInventLocalDayZero() throws {
        let root = try makeTemporaryCodexRoot()
        let localLog = tokenLine(
            timestamp: "2026-07-11T01:37:30.000Z",
            lastTotal: 500,
            cumulativeTotal: 500,
            primaryUsed: 12,
            secondaryUsed: 2,
            limitID: "codex"
        )
        try writeFile(root: root, path: "sessions/2026/07/11/rollout-current.jsonl", contents: localLog)

        let officialBuckets = [
            CodexDailyTokenBucket(dayKey: "2026-07-07", tokens: 130_600_661),
            CodexDailyTokenBucket(dayKey: "2026-07-08", tokens: 185_065_251),
            CodexDailyTokenBucket(dayKey: "2026-07-09", tokens: 23_172_953),
            CodexDailyTokenBucket(dayKey: "2026-07-10", tokens: 285_557_012),
        ]
        let collector = CodexQuotaCollector(
            tokenUsageProvider: FakeTokenUsageProvider(buckets: officialBuckets)
        )
        let snapshot = collector.collect(
            from: root,
            now: date("2026-07-11T01:39:00.000Z"),
            calendar: utcCalendar
        )

        try check(snapshot.trend.last?.dayKey == "2026-07-10", "trend should end at the latest official profile day")
        try check(snapshot.trend.last?.tokens == 285_557_012, "latest official bucket should remain visible across local midnight")
        try check(!snapshot.trend.contains { $0.dayKey == "2026-07-11" }, "collector must not invent a zero bucket for a local day missing from the profile")
    }

    func collectorDoesNotFallbackToLogsWhenOfficialTokenRequestFails() throws {
        let root = try makeTemporaryCodexRoot()
        let localLog = tokenLine(
            timestamp: "2026-07-10T12:00:00.000Z",
            lastTotal: 1_131_065_399,
            cumulativeTotal: 1_131_065_399,
            primaryUsed: 3,
            secondaryUsed: 42,
            limitID: "codex"
        )
        try writeFile(root: root, path: "sessions/2026/07/10/rollout-current.jsonl", contents: localLog)

        let collector = CodexQuotaCollector(
            tokenUsageProvider: FakeTokenUsageProvider(buckets: nil)
        )
        let snapshot = collector.collect(
            from: root,
            now: date("2026-07-10T13:00:00.000Z"),
            calendar: utcCalendar
        )

        try check(snapshot.trend.allSatisfy { $0.tokens == 0 }, "failed official request must not fall back to local token totals")
        try check(snapshot.source.tokenUsageOrigin == nil, "failed official request should not claim an official result")
    }

    func liveProviderTreatsMissingPercentAsUnknown() throws {
        let root = try makeTemporaryCodexRoot()
        let executable = root.appendingPathComponent("fake-codex")
        let script = """
        #!/bin/zsh
        IFS= read -r initialize_request
        echo '{"jsonrpc":"2.0","id":1,"result":{}}'
        IFS= read -r limits_request
        echo '{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"windowDurationMins":300},"secondary":{"usedPercent":25,"windowDurationMins":10080}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":80},"secondary":{"usedPercent":90}}}}}'
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let limits = CodexAppServerQuotaProvider(codexURL: executable).currentLimits(timeout: 2)

        try check(limits?[0].usedPercent == nil, "missing primary percent should remain unknown")
        try check(limits?[0].remainingPercent == nil, "missing primary percent should not display full quota")
        try check(limits?[1].remainingPercent == 75, "valid secondary percent should still be parsed")
    }

    func liveProviderMapsWeeklyOnlySchemaToUnlimitedFiveHour() throws {
        let root = try makeTemporaryCodexRoot()
        let executable = root.appendingPathComponent("fake-codex-weekly-only")
        let script = """
        #!/bin/zsh
        IFS= read -r initialize_request
        echo '{"jsonrpc":"2.0","id":1,"result":{}}'
        IFS= read -r limits_request
        echo '{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":69,"windowDurationMins":10080,"resetsAt":1785265495},"secondary":null},"rateLimitsByLimitId":{}}}'
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let limits = CodexAppServerQuotaProvider(codexURL: executable).currentLimits(timeout: 2)

        try check(limits?[0].label == "5小时", "first row should remain the five-hour quota")
        try check(limits?[0].isUnlimited == true, "missing five-hour window with a valid weekly window should be unlimited")
        try check(limits?[0].remainingPercent == nil, "unlimited five-hour quota should not expose a percentage")
        try check(limits?[0].resetsAt == nil, "unlimited five-hour quota should not expose a reset time")
        try check(limits?[1].label == "周限额", "weekly window should be normalized to the second row")
        try check(limits?[1].remainingPercent == 31, "weekly remaining percent should be parsed from the promoted primary window")
        try check(limits?[1].windowMinutes == 10_080, "weekly window duration should remain one week")
        try check(limits?[1].resetsAt == Date(timeIntervalSince1970: 1_785_265_495), "weekly reset should be preserved")
    }

    func collectorFallbackPrefersCodexRateLimitOverModelSpecificLimit() throws {
        let root = try makeTemporaryCodexRoot()
        let contents = tokenLine(
            timestamp: "2026-06-21T12:00:00.000Z",
            lastTotal: 300,
            cumulativeTotal: 600,
            primaryUsed: 1,
            secondaryUsed: 49,
            limitID: "codex",
            primaryReset: Int(date("2026-06-21T16:01:09.000Z").timeIntervalSince1970),
            secondaryReset: Int(date("2026-06-24T21:37:45.000Z").timeIntervalSince1970)
        )
            + "\n"
            + tokenLine(
                timestamp: "2026-06-25T12:24:23.000Z",
                lastTotal: 400,
                cumulativeTotal: 1_000,
                primaryUsed: 0,
                secondaryUsed: 0,
                limitID: "codex_bengalfox",
                primaryReset: Int(date("2026-06-25T17:24:14.000Z").timeIntervalSince1970),
                secondaryReset: Int(date("2026-07-02T12:24:14.000Z").timeIntervalSince1970)
            )

        try writeFile(root: root, path: "sessions/2026/06/13/rollout-current.jsonl", contents: contents)

        let snapshot = CodexQuotaCollector().collect(from: root, now: date("2026-06-25T12:30:00.000Z"), calendar: utcCalendar)

        try check(snapshot.status == .ready, "snapshot should be ready")
        try check(snapshot.source.parsedEventCount == 2, "rate limits with different ids should not deduplicate")
        try check(snapshot.limits[0].remainingPercent == 99, "fallback should prefer codex primary rate limit")
        try check(snapshot.limits[1].remainingPercent == 51, "fallback should prefer codex secondary rate limit")
        try check(snapshot.limits[0].resetsAt == date("2026-06-21T16:01:09.000Z"), "fallback should not use model-specific primary reset")
        try check(snapshot.limits[1].resetsAt == date("2026-06-24T21:37:45.000Z"), "fallback should not use model-specific secondary reset")
    }

    func collectorHandlesMissingRateLimitData() throws {
        let root = try makeTemporaryCodexRoot()
        try writeFile(
            root: root,
            path: "sessions/2026/06/13/rollout-no-rate.jsonl",
            contents: tokenLine(timestamp: "2026-06-13T08:00:00.000Z", lastTotal: 123, cumulativeTotal: 123, includeRateLimits: false)
        )

        let snapshot = CodexQuotaCollector().collect(from: root, now: date("2026-06-13T12:00:00.000Z"), calendar: utcCalendar)

        try check(snapshot.status == .ready, "snapshot with token history should be ready")
        try check(snapshot.limits[0].usedPercent == nil, "missing rate limits should keep primary empty")
        try check(snapshot.trend.last?.tokens == 123, "trend should include token-only event")
        try check(snapshot.message == "已找到 token 历史，但暂无额度窗口数据", "missing rate limit message mismatch")
    }

    func parserHandlesPayloadRateLimitsWithNullInfo() throws {
        let root: [String: Any] = [
            "timestamp": "2026-06-13T02:30:03.157Z",
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": NSNull(),
                "rate_limits": [
                    "limit_id": "codex",
                    "primary": [
                        "used_percent": 2.0,
                        "window_minutes": 300,
                        "resets_at": 1_781_334_127
                    ],
                    "secondary": [
                        "used_percent": 6.0,
                        "window_minutes": 10_080,
                        "resets_at": 1_781_765_477
                    ]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let line = String(data: data, encoding: .utf8)!
        let event = try require(RolloutLogParser.parseLine(line), "expected payload rate limit event")

        try check(event.lastTotalTokens == 0, "null info should not add tokens")
        try check(event.primary?.usedPercent == 2, "payload primary rate limit mismatch")
        try check(event.secondary?.usedPercent == 6, "payload secondary rate limit mismatch")
    }

    func collectorIgnoresMalformedLinesAndReportsEmptyData() throws {
        let root = try makeTemporaryCodexRoot()
        try writeFile(root: root, path: "sessions/2026/06/13/rollout-bad.jsonl", contents: "{not json}\n\n[]")

        let snapshot = CodexQuotaCollector().collect(from: root, now: date("2026-06-13T12:00:00.000Z"), calendar: utcCalendar)

        try check(snapshot.status == .empty, "bad-only logs should be empty")
        try check(snapshot.source.scannedFileCount == 1, "bad-only scanned file count mismatch")
        try check(snapshot.source.parsedEventCount == 0, "bad-only parsed event count mismatch")
    }

    func snapshotPreservesPreviousValuesWhenRefreshIsUnreliable() throws {
        let previous = QuotaSnapshot(
            updatedAt: date("2026-06-13T08:00:00.000Z"),
            status: .ready,
            limits: [
                QuotaLimit(id: "primary", label: "5小时", usedPercent: 25, resetsAt: date("2026-06-13T12:15:34.000Z"), windowMinutes: 300),
                QuotaLimit(id: "secondary", label: "周限额", usedPercent: 24, resetsAt: date("2026-06-18T06:51:17.000Z"), windowMinutes: 10_080)
            ],
            trend: [
                DailyTokenUsage(dayKey: "2026-06-13", label: "06-13", tokens: 140_415_700)
            ],
            dailyAverageTokens: 140_415_700,
            source: SnapshotSource(rootPath: "~/.codex", scannedFileCount: 77, parsedEventCount: 12_962, latestEventAt: date("2026-06-13T07:54:49.000Z"))
        )

        let emptyRefresh = QuotaSnapshot.placeholder(now: date("2026-06-13T08:05:00.000Z"))
        let preservedEmpty = emptyRefresh.preservingStableValues(from: previous, now: date("2026-06-13T08:05:00.000Z"))
        try check(preservedEmpty.limits[0].remainingPercent == 75, "empty refresh should preserve previous primary quota")
        try check(preservedEmpty.dailyAverageTokens == 140_415_700, "empty refresh should preserve previous trend data")

        let suspiciousFullRefresh = QuotaSnapshot(
            updatedAt: date("2026-06-13T08:05:00.000Z"),
            status: .ready,
            limits: [
                QuotaLimit(id: "primary", label: "5小时", usedPercent: 0, resetsAt: date("2026-06-13T12:15:34.000Z"), windowMinutes: 300),
                QuotaLimit(id: "secondary", label: "周限额", usedPercent: 24, resetsAt: date("2026-06-18T06:51:17.000Z"), windowMinutes: 10_080)
            ],
            trend: [
                DailyTokenUsage(dayKey: "2026-06-13", label: "06-13", tokens: 140_500_000)
            ],
            dailyAverageTokens: 140_500_000,
            source: SnapshotSource(rootPath: "~/.codex", scannedFileCount: 78, parsedEventCount: 12_963, latestEventAt: date("2026-06-13T08:04:59.000Z"))
        )
        let preservedSuspicious = suspiciousFullRefresh.preservingStableValues(from: previous, now: date("2026-06-13T08:05:00.000Z"))
        try check(preservedSuspicious.limits[0].remainingPercent == 75, "suspicious full refresh should preserve previous primary quota")
        try check(preservedSuspicious.updatedAt == suspiciousFullRefresh.updatedAt, "preserving quota should keep the new collection time")
        try check(preservedSuspicious.dailyAverageTokens == 140_500_000, "preserving quota should keep the new trend data")
        try check(preservedSuspicious.status == .stale, "preserved quota should be marked stale")

        var validResetRefresh = suspiciousFullRefresh
        validResetRefresh.limits[0] = previous.limits[0]
        validResetRefresh.limits[1] = QuotaLimit(
            id: "secondary",
            label: "周限额",
            usedPercent: 0,
            resetsAt: date("2026-06-25T06:51:17.000Z"),
            windowMinutes: 10_080
        )
        let acceptedReset = validResetRefresh.preservingStableValues(
            from: previous,
            now: date("2026-06-13T08:05:00.000Z")
        )
        try check(acceptedReset.limits[1].remainingPercent == 100, "a later reset window should accept refreshed full quota")
        try check(acceptedReset.status == .ready, "a valid later reset window should remain ready")

        var missingLimitRefresh = suspiciousFullRefresh
        missingLimitRefresh.limits = QuotaLimit.defaultLimits()
        let preservedMissingLimits = missingLimitRefresh.preservingStableValues(from: previous, now: date("2026-06-13T08:05:00.000Z"))
        try check(preservedMissingLimits.limits[0].remainingPercent == 75, "missing limits should preserve previous primary quota")
        try check(preservedMissingLimits.dailyAverageTokens == 140_500_000, "missing limits should keep the new trend data")
        try check(preservedMissingLimits.message == "实时额度暂不可用，保留上次成功结果", "missing limits should explain the preserved quota")

        var previousOfficial = previous
        previousOfficial.source.tokenUsageOrigin = .codexProfile
        var failedOfficialRefresh = suspiciousFullRefresh
        failedOfficialRefresh.limits = previous.limits
        failedOfficialRefresh.trend = DailyTokenUsage.emptyLastFiveDays(
            now: date("2026-06-13T08:05:00.000Z"),
            calendar: utcCalendar
        )
        failedOfficialRefresh.dailyAverageTokens = 0
        failedOfficialRefresh.source.tokenUsageOrigin = nil
        let preservedOfficial = failedOfficialRefresh.preservingStableValues(
            from: previousOfficial,
            now: date("2026-06-13T08:05:00.000Z")
        )
        try check(preservedOfficial.trend == previousOfficial.trend, "failed official token request should preserve the previous official trend")
        try check(preservedOfficial.source.tokenUsageOrigin == .codexProfile, "preserved official trend should keep its origin")
        try check(preservedOfficial.status == .stale, "preserved official trend should be marked stale")
        try check(preservedOfficial.message == "官方 Token 暂不可用，保留上次成功结果", "preserved official trend should explain why it is stale")
    }

    func snapshotStaleThresholdCoversIdleRefreshInterval() throws {
        let updatedAt = date("2026-06-25T12:00:00.000Z")
        var snapshot = QuotaSnapshot.placeholder(now: updatedAt)
        snapshot.status = .ready

        let afterIdleRefreshInterval = updatedAt.addingTimeInterval(30 * 60)
        let afterStaleThreshold = updatedAt.addingTimeInterval(46 * 60)

        try check(snapshot.markingStaleIfNeeded(now: afterIdleRefreshInterval).status == .ready, "snapshot should remain ready through the idle refresh interval")
        try check(snapshot.markingStaleIfNeeded(now: afterStaleThreshold).status == .stale, "snapshot should become stale after 45 minutes")
    }

    func scannerKeepsRecentHistoryAndActiveLongRunningSessions() throws {
        let root = try makeTemporaryCodexRoot()
        let now = date("2026-06-13T12:00:00.000Z")
        let inactiveModifiedAt = date("2026-06-12T10:59:00.000Z")
        let activeModifiedAt = date("2026-06-13T11:59:00.000Z")

        try writeFile(root: root, path: "sessions/2026/06/13/rollout-current.jsonl", contents: "{}")
        try writeFile(root: root, path: "sessions/2026/05/10/rollout-2026-05-10T08-00-00-inactive.jsonl", contents: "{}")
        try setModificationDate(root: root, path: "sessions/2026/05/10/rollout-2026-05-10T08-00-00-inactive.jsonl", date: inactiveModifiedAt)
        try writeFile(root: root, path: "sessions/2026/05/10/rollout-2026-05-10T08-00-00-active.jsonl", contents: "{}")
        try setModificationDate(root: root, path: "sessions/2026/05/10/rollout-2026-05-10T08-00-00-active.jsonl", date: activeModifiedAt)
        try writeFile(root: root, path: "archived_sessions/rollout-archived.jsonl", contents: "{}")

        let files = RolloutLogScanner().rolloutFiles(in: root, now: now)
        let paths = files.map(\.path)

        try check(paths.contains { $0.contains("sessions/2026/06/13/rollout-current.jsonl") }, "recent session rollout should be included")
        try check(paths.contains { $0.contains("sessions/2026/05/10/rollout-2026-05-10T08-00-00-active.jsonl") }, "active long-running session should be included")
        try check(paths.contains { $0.contains("archived_sessions/rollout-archived.jsonl") }, "undated recent archived rollout should use mtime fallback")
        try check(!paths.contains { $0.contains("rollout-2026-05-10T08-00-00-inactive.jsonl") }, "inactive old rollout date should be skipped")
    }

    func resetLabelUsesTimeTodayAndDateForLaterDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        let now = date("2026-06-13T04:00:00.000Z")
        let sameDayReset = date("2026-06-13T07:30:00.000Z")
        let laterReset = date("2026-06-18T01:00:00.000Z")

        try check(TrendCalendar.resetLabel(for: sameDayReset, now: now, calendar: calendar) == "15:30", "same-day reset label mismatch")
        try check(TrendCalendar.resetLabel(for: laterReset, now: now, calendar: calendar) == "6月18日", "later reset label mismatch")
    }

    func todayTokenLabelUsesCurrentDayWithFallback() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        let now = date("2026-06-13T04:00:00.000Z")
        let points = [
            DailyTokenUsage(dayKey: "2026-06-12", label: "06-12", tokens: 900_000),
            DailyTokenUsage(dayKey: "2026-06-13", label: "06-13", tokens: 55_131_353),
        ]
        let stalePoints = [
            DailyTokenUsage(dayKey: "2026-06-11", label: "06-11", tokens: 120_000),
            DailyTokenUsage(dayKey: "2026-06-12", label: "06-12", tokens: 340_000),
        ]

        try check(TrendCalendar.todayTokenLabel(from: points, now: now, calendar: calendar) == "55.1M", "today token label mismatch")
        try check(TrendCalendar.todayTokenLabel(from: stalePoints, now: now, calendar: calendar) == "340.0K", "today token fallback mismatch")
        try check(TrendCalendar.todayTokenLabel(from: [], now: now, calendar: calendar) == "0", "empty today token label mismatch")
    }

    func snapshotStoreWritesAndLoadsMirrorURLs() throws {
        let root = try makeTemporaryCodexRoot()
        let primaryURL = root.appendingPathComponent("group/quota-snapshot.json")
        let mirrorURL = root.appendingPathComponent("widget/quota-snapshot.json")
        let store = QuotaSnapshotStore(snapshotURL: primaryURL, mirrorURLs: [mirrorURL])
        let snapshot = QuotaSnapshot(
            updatedAt: date("2026-06-13T08:00:00.000Z"),
            status: .ready,
            limits: [
                QuotaLimit(id: "primary", label: "5小时", usedPercent: 25, resetsAt: date("2026-06-13T12:15:34.000Z"), windowMinutes: 300),
                QuotaLimit(id: "secondary", label: "周限额", usedPercent: 24, resetsAt: date("2026-06-18T06:51:17.000Z"), windowMinutes: 10_080)
            ],
            trend: [
                DailyTokenUsage(dayKey: "2026-06-13", label: "06-13", tokens: 140_415_700)
            ],
            dailyAverageTokens: 140_415_700,
            source: SnapshotSource(rootPath: "~/.codex", scannedFileCount: 77, parsedEventCount: 12_962, latestEventAt: date("2026-06-13T07:54:49.000Z"))
        )

        try store.save(snapshot)
        try check(FileManager.default.fileExists(atPath: primaryURL.path), "primary snapshot was not written")
        try check(FileManager.default.fileExists(atPath: mirrorURL.path), "mirror snapshot was not written")

        try FileManager.default.removeItem(at: primaryURL)
        let loaded = try store.load()
        try check(loaded.status == .ready, "mirror snapshot should load after primary is missing")
        try check(loaded.limits[0].remainingPercent == 75, "mirror primary remaining mismatch")
        try check(loaded.dailyAverageTokens == 140_415_700, "mirror daily average mismatch")
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeTemporaryCodexRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexQuotaChecks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeFile(root: URL, path: String, contents: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func setModificationDate(root: URL, path: String, date: Date) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func date(_ value: String) -> Date {
        CodexDateParser.parseTimestamp(value)!
    }

    private func tokenLine(
        timestamp: String,
        lastTotal: Int,
        cumulativeTotal: Int,
        primaryUsed: Double? = nil,
        secondaryUsed: Double? = nil,
        includeRateLimits: Bool = true,
        limitID: String = "codex",
        primaryReset: Int = 1_781_334_127,
        secondaryReset: Int = 1_781_765_477
    ) -> String {
        var root: [String: Any] = [
            "timestamp": timestamp,
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": [
                    "total_token_usage": ["total_tokens": cumulativeTotal],
                    "last_token_usage": ["total_tokens": lastTotal],
                    "model_context_window": 258_400
                ]
            ]
        ]

        if includeRateLimits {
            var rateLimits: [String: Any] = [:]
            rateLimits["limit_id"] = limitID
            if let primaryUsed {
                rateLimits["primary"] = [
                    "used_percent": primaryUsed,
                    "window_minutes": 300,
                    "resets_at": primaryReset
                ]
            }
            if let secondaryUsed {
                rateLimits["secondary"] = [
                    "used_percent": secondaryUsed,
                    "window_minutes": 10_080,
                    "resets_at": secondaryReset
                ]
            }
            root["rate_limits"] = rateLimits
        }

        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }
}

private struct FakeLiveLimitProvider: CodexQuotaLiveLimitProviding {
    var limits: [QuotaLimit]?

    func currentLimits(timeout _: TimeInterval) -> [QuotaLimit]? {
        limits
    }
}

private struct FakeTokenUsageProvider: CodexTokenUsageProviding {
    var buckets: [CodexDailyTokenBucket]?

    func currentDailyTokenUsage(timeout _: TimeInterval) -> [CodexDailyTokenBucket]? {
        buckets
    }
}
