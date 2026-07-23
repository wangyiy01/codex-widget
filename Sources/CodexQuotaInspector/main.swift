import Foundation
import CodexQuotaCore

let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "\(NSHomeDirectory())/.codex", isDirectory: true)
let snapshot = CodexQuotaCollector(
    liveLimitProvider: CodexAppServerQuotaProvider(),
    tokenUsageProvider: CodexProfileTokenProvider()
).collect(from: root)

print("status=\(snapshot.status.rawValue)")
print("root=\(snapshot.source.rootPath)")
print("files=\(snapshot.source.scannedFileCount) events=\(snapshot.source.parsedEventCount)")
print("latest=\(snapshot.source.latestEventAt?.description ?? "nil")")
print("tokenOrigin=\(snapshot.source.tokenUsageOrigin?.rawValue ?? "nil")")
print("todayTokens=\(snapshot.trend.last?.tokens ?? 0)")
for limit in snapshot.limits {
    print("\(limit.id) unlimited=\(limit.isUnlimited == true) used=\(limit.usedPercent.map(String.init(describing:)) ?? "nil") remaining=\(limit.remainingPercent.map(String.init(describing:)) ?? "nil") reset=\(limit.resetsAt?.description ?? "nil")")
}
