import Foundation
import Testing
import GRDB
@testable import QuotaMonitor

@Suite("Codex RateLimitPoller state machine")
struct RateLimitPollerTests {
    actor MockCodexRateLimitsFetcher: CodexRateLimitsFetching {
        enum Step: Sendable {
            case success(RateLimitsPayload)
            case failure(any Error)
            case hang
        }

        private var script: [Step]
        private var calls = 0

        init(script: [Step]) {
            self.script = script
        }

        func readRateLimits() async throws -> RateLimitsPayload {
            calls += 1
            let step = script.count > 1 ? script.removeFirst() : script[0]
            switch step {
            case .success(let payload):
                return payload
            case .failure(let error):
                throw error
            case .hang:
                return await withUnsafeContinuation { (_: UnsafeContinuation<RateLimitsPayload, Never>) in }
            }
        }

        var callCount: Int { calls }
    }

    final class SnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [RateLimitSnapshot] = []

        func append(_ snapshot: RateLimitSnapshot) {
            lock.lock()
            defer { lock.unlock() }
            snapshots.append(snapshot)
        }

        var all: [RateLimitSnapshot] {
            lock.lock()
            defer { lock.unlock() }
            return snapshots
        }
    }

    actor CompletionBox<T: Sendable> {
        private var continuation: CheckedContinuation<T, Never>?
        private var result: T?

        func wait() async -> T {
            if let result {
                return result
            }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func finish(_ value: T) {
            guard result == nil else { return }
            result = value
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(returning: value)
        }
    }

    private func makeDatabase() throws -> DatabaseManager {
        let dir = TestResources.temporaryDirectory
            .appendingPathComponent("codexmonitor-tests", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(
            "codex-poller-\(UUID().uuidString).sqlite")
        return try DatabaseManager(url: url)
    }

    private func makePayload(
        primary: Double = 10,
        secondary: Double = 20,
        resetCreditsAvailable: Int? = nil
    ) throws -> RateLimitsPayload {
        let reset = Int(Date(timeIntervalSinceNow: 3600).timeIntervalSince1970)
        let resetCredits = resetCreditsAvailable.map {
            #""rateLimitResetCredits": { "availableCount": \#($0) },"#
        } ?? ""
        let json = """
        {
          \(resetCredits)
          "planType": "pro",
          "rateLimits": {
            "planType": "pro",
            "primary": {
              "usedPercent": \(primary),
              "windowDurationMins": 300,
              "resetsAt": \(reset)
            },
            "secondary": {
              "usedPercent": \(secondary),
              "windowDurationMins": 10080,
              "resetsAt": \(reset)
            }
          }
        }
        """
        return try JSONDecoder().decode(RateLimitsPayload.self, from: Data(json.utf8))
    }

    @Test("Fetch failures notify cached consumers, including a scheduled 429")
    func failureNotifiesCachedConsumers() async throws {
        actor FailureCount {
            var value = 0
            func increment() { value += 1 }
        }
        let count = FailureCount()
        let mock = MockCodexRateLimitsFetcher(script: [.failure(NSError(domain: "fixture", code: 429,
            userInfo: [NSLocalizedDescriptionKey: "Too Many Requests"]))])
        let poller = RateLimitPoller(fetcher: mock, database: try makeDatabase(),
            onFailure: { await count.increment() }, onSnapshot: { _ in Issue.record("Unexpected success") })
        _ = await poller.pollOnce()
        #expect(await count.value == 1)
        _ = await poller.pollOnce()
        #expect(await count.value == 1) // A cooldown skip is not a new failure.
    }

    private func makePoller(
        fetcher: any CodexRateLimitsFetching,
        db: DatabaseManager,
        snapshots: SnapshotBox,
        fetchTimeout: Duration = .seconds(30)
    ) -> RateLimitPoller {
        RateLimitPoller(
            fetcher: fetcher,
            database: db,
            interval: .seconds(300),
            fetchTimeout: fetchTimeout,
            onSnapshot: { snapshot in
                snapshots.append(snapshot)
            })
    }

    private func completeWithin(
        _ duration: Duration,
        operation: @escaping @Sendable () async -> RateLimitPoller.PollOutcome
    ) async -> RateLimitPoller.PollOutcome? {
        let box = CompletionBox<RateLimitPoller.PollOutcome?>()
        Task {
            let outcome = await operation()
            await box.finish(outcome)
        }
        Task {
            try? await Task.sleep(for: duration)
            await box.finish(nil)
        }
        return await box.wait()
    }

    @Test("two rapid pollOnce calls collapse to one Codex usage fetch")
    func minimumGapCollapsesRapidCalls() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [
            .success(try makePayload())
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()
        await poller.pollOnce()

        let calls = await mock.callCount
        #expect(calls == 1, "second pollOnce inside the Codex minimum gap must not hit app-server")
        #expect(snapshots.all.count == 1)
    }

    @Test("poller publishes reset credit count through RateLimitSnapshot")
    func pollerPublishesResetCreditCount() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [
            .success(try makePayload(resetCreditsAvailable: 2))
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()

        #expect(snapshots.all.first?.resetCreditsAvailable == 2)
    }

    @Test("sample write failure rolls back cycle state without hiding live Codex quota")
    func persistenceFailureStillPublishesLiveQuota() async throws {
        let db = try makeDatabase()
        try await db.pool.write { conn in
            try conn.execute(sql: """
                CREATE TRIGGER reject_quota_sample BEFORE INSERT ON rate_limit_samples
                BEGIN SELECT RAISE(ABORT, 'simulated storage failure'); END
                """)
        }
        let mock = MockCodexRateLimitsFetcher(script: [
            .success(try makePayload(primary: 37, resetCreditsAvailable: 2))
        ])
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        let outcome = await poller.pollOnce()

        #expect(snapshots.all.count == 1)
        #expect(snapshots.all.first?.primary?.usedPercent == 37)
        #expect(snapshots.all.first?.resetCreditsAvailable == 2)
        guard case .success = outcome else {
            Issue.record("a successful fetch must remain successful when local storage fails")
            return
        }
        let persisted = try await db.pool.read { conn in
            (try QuotaCycleStore.cycles(db: conn).count,
             try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM rate_limit_samples"))
        }
        #expect(persisted.0 == 0)
        #expect(persisted.1 == 0)
        #expect(await poller._cooldownUntilForTest == nil)
    }

    @Test("weekly-only wire primary persists as a semantic 7-day window")
    func weeklyOnlyWindowPersistsSemanticBucketAndDuration() async throws {
        let reset = Int(Date(timeIntervalSinceNow: 5 * 86_400).timeIntervalSince1970)
        let json = """
        {
          "planType": "pro",
          "rateLimits": {
            "planType": "pro",
            "primary": {
              "usedPercent": 64,
              "windowDurationMins": 10080,
              "resetsAt": \(reset)
            },
            "secondary": null
          }
        }
        """
        let payload = try JSONDecoder().decode(
            RateLimitsPayload.self,
            from: Data(json.utf8))
        let mock = MockCodexRateLimitsFetcher(script: [.success(payload)])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()

        let row = try #require(try await db.pool.read { conn in
            try Row.fetchOne(conn, sql: """
                SELECT bucket, window_start, resets_at
                FROM rate_limit_samples
                WHERE source_kind = 'live' AND limit_name IS NULL
                """)
        })
        let windowStart = try #require(
            ISO8601.parse(row["window_start"] as String? ?? ""))
        let resetsAt = try #require(
            ISO8601.parse(row["resets_at"] as String? ?? ""))

        #expect((row["bucket"] as String?) == "secondary")
        #expect(abs(resetsAt.timeIntervalSince(windowStart) - 604_800) < 0.001)
    }

    @Test("forced pollOnce bypasses the minimum gap for manual refresh")
    func forcedPollBypassesMinimumGap() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [
            .success(try makePayload(primary: 10, secondary: 20)),
            .success(try makePayload(primary: 15, secondary: 25))
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()
        await poller.pollOnce(bypassMinimumGap: true)

        let calls = await mock.callCount
        #expect(calls == 2, "manual refresh must be able to force a fresh Codex usage fetch")
        #expect(snapshots.all.count == 2)
        #expect(snapshots.all.last?.primary?.usedPercent == 15)
    }

    @Test("429 cooldown blocks even a forced manual refresh")
    func rateLimitCooldownBlocksForcedFetches() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [
            .failure(AppServerClient.ClientError.rpcError(
                JSONRPCError(
                    code: -32603,
                    message: "failed to fetch codex rate limits: GET https://chatgpt.com/backend-api/wham/usage failed: 429 Too Many Requests",
                    data: nil))),
            .success(try makePayload(primary: 12, secondary: 22))
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()
        let next = await poller._nextDelayOverrideSecondsForTest
        await poller.pollOnce(bypassMinimumGap: true)

        let calls = await mock.callCount
        let cooldown = await poller._cooldownUntilForTest
        #expect(calls == 1, "active 429 cooldown must block manual and scheduled callers")
        #expect(cooldown != nil)
        #expect(next == 300, "first 429 without Retry-After backs off for 5 minutes")
        #expect(snapshots.all.isEmpty, "429 should not publish a new snapshot")
    }

    @Test("active 429 cooldown is reported before the minimum gap")
    func activeCooldownTakesPrecedenceOverMinimumGap() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [
            .failure(AppServerClient.ClientError.rpcError(
                JSONRPCError(
                    code: -32603,
                    message: "failed to fetch codex rate limits: 429 Too Many Requests",
                    data: nil)))
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()
        let outcome = await poller.pollOnce()

        guard case .skipped(.rateLimitCooldown) = outcome else {
            Issue.record("expected active 429 cooldown to win over minimum-gap skip")
            return
        }
    }

    @Test("hung fetch returns failure instead of stranding pollOnce")
    func hungFetchTimesOut() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [.hang])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(
            fetcher: mock,
            db: db,
            snapshots: snapshots,
            fetchTimeout: .milliseconds(50))

        // This is a deadlock watchdog, not a wall-clock performance assertion.
        // Shared CI executors can delay both tasks well beyond one second while
        // the full suite starts. The poller still has to produce its own 50 ms
        // timeout failure; a missing timeout must not pass via this watchdog.
        let outcome = await completeWithin(.seconds(60)) {
            await poller.pollOnce(trigger: "manual")
        }

        guard case .failure(let message) = outcome else {
            Issue.record("expected hung Codex usage fetch to return failure before the UI refresh can be stranded")
            return
        }

        #expect(message.contains("timed out"))
        #expect(snapshots.all.isEmpty)
    }

    @Test("success after an elapsed 429 cooldown clears the cooldown")
    func successAfterCooldownClearsState() async throws {
        let mock = MockCodexRateLimitsFetcher(script: [
            .failure(AppServerClient.ClientError.rpcError(
                JSONRPCError(
                    code: -32603,
                    message: "failed to fetch codex rate limits: GET https://chatgpt.com/backend-api/wham/usage failed: 429 Too Many Requests",
                    data: nil))),
            .success(try makePayload(primary: 12, secondary: 22))
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        await poller.pollOnce()
        await poller._clearLastAttemptForTest()
        await poller._setCooldownToPastForTest()
        await poller.pollOnce()

        let calls = await mock.callCount
        let cooldown = await poller._cooldownUntilForTest
        #expect(calls == 2)
        #expect(cooldown == nil)
        #expect(snapshots.all.count == 1)
        #expect(snapshots.all.first?.primary?.usedPercent == 12)
    }

    @Test("an incidental '429' inside a larger number is not treated as rate limiting")
    func incidentalDigitsDoNotTripCooldown() async throws {
        // "14290" and "4291003" both embed the substring "429" but are not an
        // HTTP 429. A naive contains("429") check would wrongly start a long
        // cooldown and silently stall quota updates.
        let mock = MockCodexRateLimitsFetcher(script: [
            .failure(AppServerClient.ClientError.rpcError(
                JSONRPCError(
                    code: -32000,
                    message: "decode failed: unexpected token at offset 14290 (request 4291003)",
                    data: nil)))
        ])
        let db = try makeDatabase()
        let snapshots = SnapshotBox()
        let poller = makePoller(fetcher: mock, db: db, snapshots: snapshots)

        let outcome = await poller.pollOnce()
        let cooldown = await poller._cooldownUntilForTest
        let count = await poller._consecutiveRateLimitsForTest

        guard case .failure = outcome else {
            Issue.record("a non-rate-limit error must surface as .failure, not a 429 cooldown")
            return
        }
        #expect(cooldown == nil, "an incidental 429-like substring must not start a cooldown")
        #expect(count == 0)
    }

    private func importQuota(
        into db: DatabaseManager, home: URL, age: TimeInterval = 10,
        resetIn: TimeInterval = 3600, used: Double = 42, limit: String? = nil
    ) async throws {
        let reset = Date(timeIntervalSinceNow: resetIn)
        let sample = RateLimitSampleRecord(
            sourceKind: "jsonl", sourceSessionId: UUID().uuidString, bucket: "secondary",
            sampleTimestamp: ISO8601.fractional.string(from: Date(timeIntervalSinceNow: -age)),
            planType: nil, limitName: limit,
            windowStart: ISO8601.fractional.string(from: reset.addingTimeInterval(-604800)),
            resetsAt: ISO8601.fractional.string(from: reset),
            usedPercent: used, remainingPercent: 100 - used,
            sourcePath: home.appendingPathComponent("sessions/rollout-test.jsonl").path)
        try await db.pool.write { conn in try sample.insert(conn) }
    }

    @Test("Launch, overlay and timer prefer current-home samples; manual refresh still goes live")
    func localFirst() async throws {
        let db = try makeDatabase()
        let home = URL(fileURLWithPath: "/test/codex")
        let mock = MockCodexRateLimitsFetcher(script: [.success(try makePayload())])
        let snapshots = SnapshotBox()
        let poller = RateLimitPoller(
            fetcher: mock, database: db,
            source: { .init(home: home, authModified: .distantPast) },
            onSnapshot: { snapshots.append($0) })
        try await importQuota(into: db, home: home)
        try await importQuota(into: db, home: URL(fileURLWithPath: "/test/codex-bot"), age: 1, used: 99)

        await poller.pollOnce(trigger: "launch")
        #expect(snapshots.all.last?.secondary?.usedPercent == 42)
        #expect(snapshots.all.last?.primary == nil)
        try await importQuota(into: db, home: home, age: 5, used: 45)
        let imported = try #require(await poller.refreshFromHistory())
        #expect(imported.secondary?.usedPercent == 45)
        await poller.pollOnce(trigger: "codex-overlay")
        await poller.pollOnce(trigger: "popover")
        await poller.pollOnce()
        #expect(await mock.callCount == 0)
        #expect(await poller._lastAttemptAtForTest == nil)
        #expect(snapshots.all.last?.capturedAt == imported.capturedAt)
        let count = try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM rate_limit_samples") }
        #expect(count == 3)

        await poller.pollOnce(trigger: "manual", bypassMinimumGap: true)
        #expect(await mock.callCount == 1)
        #expect(snapshots.all.last?.secondary?.usedPercent == 20)
        await poller.pollOnce()
        #expect(snapshots.all.last?.secondary?.usedPercent == 20)
    }

    @Test("Invalid, pre-login, expired or non-headline samples cannot suppress a live check",
          arguments: ["stale", "expired", "pre-login", "future", "extra", "other-home"])
    func liveFallback(reason: String) async throws {
        let db = try makeDatabase()
        let home = URL(fileURLWithPath: "/test/codex")
        let source = RateLimitsHydrator.Source(
            home: home, authModified: reason == "pre-login" ? Date() : .distantPast)
        let mock = MockCodexRateLimitsFetcher(script: [.success(try makePayload())])
        let poller = RateLimitPoller(
            fetcher: mock, database: db, source: { source }, onSnapshot: { _ in })
        try await importQuota(
            into: db, home: reason == "other-home" ? URL(fileURLWithPath: "/test/bot") : home,
            age: reason == "stale" ? 305 : (reason == "future" ? -60 : 10),
            resetIn: reason == "expired" ? -1 : 3600,
            limit: reason == "extra" ? "additional" : nil)
        #expect(await poller.refreshFromHistory() == nil)
        #expect(await mock.callCount == 0)
        await poller.pollOnce()
        #expect(await mock.callCount == 1)
    }

    @Test("Replacing login metadata forces calibration even with fresh imports")
    func loginChange() async throws {
        let db = try makeDatabase()
        let home = TestResources.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let login = home.appendingPathComponent("auth.json")
        try Data("{}".utf8).write(to: login)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: login.path)
        let mock = MockCodexRateLimitsFetcher(script: [.success(try makePayload())])
        let snapshots = SnapshotBox()
        let poller = RateLimitPoller(
            fetcher: mock, database: db, source: { .current(home: home) },
            onSnapshot: { snapshots.append($0) })
        try await importQuota(into: db, home: home)
        await poller.pollOnce()
        #expect(await mock.callCount == 0)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -30)], ofItemAtPath: login.path)
        await poller.pollOnce()
        #expect(await mock.callCount == 1)
        #expect(snapshots.all.last?.secondary?.usedPercent == 20)
    }

    @Test("Local quota can update during backoff without lifting the live cooldown")
    func localDuringCooldown() async throws {
        let home = URL(fileURLWithPath: "/test/codex")
        let db = try makeDatabase()
        let mock = MockCodexRateLimitsFetcher(script: [.failure(NSError(
            domain: "fixture", code: 429, userInfo: [NSLocalizedDescriptionKey: "Too Many Requests"]))])
        let snapshots = SnapshotBox()
        let poller = RateLimitPoller(
            fetcher: mock, database: db, source: { .init(home: home, authModified: .distantPast) },
            onSnapshot: { snapshots.append($0) })
        await poller.pollOnce()
        try await importQuota(into: db, home: home)
        await poller.pollOnce()
        #expect(snapshots.all.last?.secondary?.usedPercent == 42)
        let result = await poller.pollOnce(trigger: "manual", bypassMinimumGap: true)
        guard case .skipped(.rateLimitCooldown) = result else {
            Issue.record("Manual refresh must respect the server cooldown")
            return
        }
        #expect(await mock.callCount == 1)
    }
}
