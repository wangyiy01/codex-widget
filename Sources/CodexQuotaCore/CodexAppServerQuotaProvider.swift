import Foundation

public final class CodexAppServerQuotaProvider: CodexQuotaLiveLimitProviding, @unchecked Sendable {
    private final class PendingResponse {
        let semaphore = DispatchSemaphore(value: 0)
        var message: [String: Any]?
    }

    private let codexURL: URL
    private let queue = DispatchQueue(label: "com.guohuaz.CodexQuota.app-server")
    private let lock = NSLock()

    private var process: Process?
    private var inputPipe: Pipe?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var outputBuffer = ""
    private var pendingResponses: [Int: PendingResponse] = [:]
    private var nextRequestID = 1
    private var initialized = false

    public init(codexURL: URL? = nil) {
        self.codexURL = codexURL ?? Self.defaultCodexURL()
    }

    deinit {
        stop()
    }

    public func currentLimits(timeout: TimeInterval = 3) -> [QuotaLimit]? {
        queue.sync {
            guard startIfNeeded() else {
                return nil
            }

            if !initialized {
                guard initialize(timeout: timeout) else {
                    stopLocked()
                    return nil
                }
                initialized = true
            }

            guard
                let message = sendRequest(method: "account/rateLimits/read", params: NSNull(), timeout: timeout),
                let result = message["result"] as? [String: Any]
            else {
                stopLocked()
                return nil
            }

            return parseLimits(from: result)
        }
    }

    public func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func initialize(timeout: TimeInterval) -> Bool {
        let params: [String: Any] = [
            "clientInfo": [
                "name": "codex-quota-widget",
                "title": "Codex Quota",
                "version": "1.0.17",
            ],
            "capabilities": [
                "experimentalApi": true,
                "optOutNotificationMethods": [],
            ],
        ]

        return sendRequest(method: "initialize", params: params, timeout: timeout)?["result"] != nil
    }

    private static func defaultCodexURL(fileManager: FileManager = .default) -> URL {
        let candidates = [
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "\(NSHomeDirectory())/Applications/Codex.app/Contents/Resources/codex",
            "\(NSHomeDirectory())/Applications/ChatGPT.app/Contents/Resources/codex",
        ]

        return candidates
            .map { URL(fileURLWithPath: $0) }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
            ?? URL(fileURLWithPath: candidates[0])
    }

    private func startIfNeeded() -> Bool {
        if process?.isRunning == true, inputPipe != nil {
            return true
        }

        stopLocked()

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()

        process.executableURL = codexURL
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        process.terminationHandler = { [weak self] _ in
            self?.lock.lock()
            self?.initialized = false
            self?.lock.unlock()
        }

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.handleOutput(data)
        }

        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }

        do {
            try process.run()
        } catch {
            return false
        }

        self.process = process
        self.inputPipe = inputPipe
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        self.outputBuffer = ""
        self.initialized = false
        return true
    }

    private func stopLocked() {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        inputPipe?.fileHandleForWriting.closeFile()
        if process?.isRunning == true {
            process?.terminate()
        }
        process = nil
        inputPipe = nil
        outputPipe = nil
        errorPipe = nil
        outputBuffer = ""
        pendingResponses.removeAll()
        initialized = false
    }

    private func sendRequest(method: String, params: Any, timeout: TimeInterval) -> [String: Any]? {
        guard let inputPipe else {
            return nil
        }

        let requestID = nextRequestID
        nextRequestID += 1

        let pending = PendingResponse()
        lock.lock()
        pendingResponses[requestID] = pending
        lock.unlock()

        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method,
            "params": params,
        ]

        guard
            JSONSerialization.isValidJSONObject(request),
            var data = try? JSONSerialization.data(withJSONObject: request)
        else {
            removePendingResponse(requestID)
            return nil
        }

        data.append(0x0A)
        inputPipe.fileHandleForWriting.write(data)

        let waitResult = pending.semaphore.wait(timeout: .now() + timeout)
        lock.lock()
        let message = pending.message
        pendingResponses[requestID] = nil
        lock.unlock()

        guard waitResult == .success else {
            return nil
        }
        return message
    }

    private func removePendingResponse(_ requestID: Int) {
        lock.lock()
        pendingResponses[requestID] = nil
        lock.unlock()
    }

    private func handleOutput(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else {
            return
        }

        lock.lock()
        outputBuffer.append(text)

        while let newlineIndex = outputBuffer.firstIndex(of: "\n") {
            let line = String(outputBuffer[..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            outputBuffer.removeSubrange(...newlineIndex)
            handleLineLocked(line)
        }

        lock.unlock()
    }

    private func handleLineLocked(_ line: String) {
        guard
            !line.isEmpty,
            let data = line.data(using: .utf8),
            let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let requestID = (message["id"] as? NSNumber)?.intValue ?? Int("\(message["id"] ?? "")"),
            let pending = pendingResponses[requestID]
        else {
            return
        }

        pending.message = message
        pending.semaphore.signal()
    }

    private func parseLimits(from result: [String: Any]) -> [QuotaLimit]? {
        let rateLimitsByID = result["rateLimitsByLimitId"] as? [String: Any]
        let codexRateLimits = rateLimitsByID?["codex"] as? [String: Any]
        let primaryRateLimits = result["rateLimits"] as? [String: Any]
        let rateLimits = [primaryRateLimits, codexRateLimits]
            .compactMap { $0 }
            .first { ($0["limitId"] as? String)?.lowercased() == "codex" }

        guard let rateLimits else {
            return nil
        }

        let windows = [
            (rateLimits["primary"] as? [String: Any]).map {
                parseWindowValue($0, defaultWindowMinutes: QuotaLimitNormalizer.fiveHourMinutes)
            },
            (rateLimits["secondary"] as? [String: Any]).map {
                parseWindowValue($0, defaultWindowMinutes: QuotaLimitNormalizer.weeklyMinutes)
            },
        ].compactMap { $0 }

        return QuotaLimitNormalizer.normalize(windows)
    }

    private func parseWindowValue(
        _ payload: [String: Any],
        defaultWindowMinutes: Int
    ) -> QuotaWindowValue {
        let windowMinutes = (payload["windowDurationMins"] as? NSNumber)?.intValue
            ?? Int("\(payload["windowDurationMins"] ?? "")")
            ?? defaultWindowMinutes
        let usedPercent = clampPercent(payload["usedPercent"])
        let resetsEpoch = (payload["resetsAt"] as? NSNumber)?.intValue
            ?? Int("\(payload["resetsAt"] ?? "")")

        return QuotaWindowValue(
            usedPercent: usedPercent,
            resetsAt: resetsEpoch.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            windowMinutes: windowMinutes
        )
    }

    private func clampPercent(_ value: Any?) -> Double? {
        guard let value,
              let number = (value as? NSNumber)?.doubleValue ?? Double("\(value)")
        else {
            return nil
        }
        return min(max(number, 0), 100)
    }
}
