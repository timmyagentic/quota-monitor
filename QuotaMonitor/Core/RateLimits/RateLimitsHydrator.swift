import Foundation
import GRDB

/// Reads the most recent persisted Codex rate-limit snapshot from
/// `rate_limit_samples` so the menu bar / popover have something to
/// render on cold start — even before `RateLimitPoller` has finished
/// its first live poll. Mirror of `ClaudeUsageHydrator` for the Codex
/// side.
///
/// Codex rows can come from two sources (`live` polls and `jsonl` rollout
/// imports) at arbitrary timestamps. We select one latest timestamp per
/// `limit_name`, then keep only the windows present in that coherent snapshot.
/// A missing window is meaningful (for example, the temporary weekly-only
/// policy), so it must never be backfilled from an older timestamp.
///
/// `source_kind = 'claude_oauth'` is excluded so Claude's own samples
/// (which share the table) can't leak into a Codex hydrate.
enum RateLimitsHydrator {
    /// Never use additional history roots (e.g. a bot's account) for the active quota.
    /// A credential-file replacement invalidates older samples without reading any tokens.
    struct Source: Equatable, Sendable {
        let home: URL
        let authModified: Date

        static func current(home: URL? = SessionScanner.defaultCodexHome()) -> Source? {
            guard let home else { return nil }
            let access = FoundationSecurityScopedResourceAccessing().access(home)
            defer { access.stop() }
            guard let modified = try? home.appendingPathComponent("auth.json")
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return nil }
            return Source(home: home, authModified: modified)
        }
    }

    static func loadLatest(
        database: DatabaseManager,
        source: Source? = nil,
        since: Date = .distantPast,
        now: Date = .distantFuture
    ) async throws -> RateLimitSnapshot? {
        try await database.pool.read { db in
            // Latest snapshot per limit group, joined back to fetch every
            // window in that snapshot. `COALESCE(limit_name, '')` keeps the
            // headline group separate from per-model additional limits.
            let prefix = source?.home.appendingPathComponent("sessions").path
            let lower = max(source?.authModified ?? since, since)
            let rows = try Row.fetchAll(db, sql: """
                WITH samples AS NOT MATERIALIZED (
                    SELECT * FROM rate_limit_samples
                    WHERE source_kind IN ('live', 'jsonl')
                      AND sample_timestamp >= :lower AND sample_timestamp <= :upper
                      AND (:root IS NULL OR
                          (source_kind = 'jsonl' AND instr(source_path, :root) = 1))
                ),
                latest_times AS (
                    SELECT COALESCE(limit_name, '') AS lname,
                           MAX(sample_timestamp) AS sample_timestamp
                    FROM samples
                    GROUP BY COALESCE(limit_name, '')
                ),
                latest_snapshots AS (
                    SELECT latest.lname,
                           anchor.source_kind,
                           COALESCE(anchor.source_session_id, '') AS session_key,
                           anchor.sample_timestamp
                    FROM latest_times latest
                    JOIN samples anchor
                      ON COALESCE(anchor.limit_name, '') = latest.lname
                     AND anchor.sample_timestamp = latest.sample_timestamp
                    WHERE anchor.id = (
                        SELECT candidate.id
                        FROM samples candidate
                        WHERE COALESCE(candidate.limit_name, '') = latest.lname
                          AND candidate.sample_timestamp = latest.sample_timestamp
                        ORDER BY CASE WHEN candidate.source_kind = 'live' THEN 0 ELSE 1 END,
                                 candidate.id DESC
                        LIMIT 1
                    )
                )
                SELECT s.source_kind, s.source_session_id, s.bucket,
                       s.limit_name, s.plan_type,
                       s.used_percent, s.window_start, s.resets_at,
                       s.sample_timestamp
                FROM samples s
                JOIN latest_snapshots latest
                  ON latest.lname = COALESCE(s.limit_name, '')
                 AND latest.source_kind = s.source_kind
                 AND latest.session_key = COALESCE(s.source_session_id, '')
                 AND latest.sample_timestamp = s.sample_timestamp
                WHERE s.id = (
                    SELECT MAX(duplicate.id)
                    FROM samples duplicate
                    WHERE duplicate.source_kind = s.source_kind
                      AND COALESCE(duplicate.source_session_id, '')
                          = COALESCE(s.source_session_id, '')
                      AND COALESCE(duplicate.limit_name, '')
                          = COALESCE(s.limit_name, '')
                      AND duplicate.sample_timestamp = s.sample_timestamp
                      AND duplicate.bucket = s.bucket
                )
                """, arguments: [
                    "lower": ISO8601.fractional.string(from: lower),
                    "upper": ISO8601.fractional.string(from: now),
                    "root": prefix.map { $0 + "/" }
                ])

            guard !rows.isEmpty else { return nil }

            func parseDate(_ s: String?) -> Date? {
                guard let s else { return nil }
                return ISO8601.parse(s)
            }

            var primary: RateLimitSnapshot.Window?
            var secondary: RateLimitSnapshot.Window?
            var additional: [String: (primary: RateLimitSnapshot.Window?,
                                      secondary: RateLimitSnapshot.Window?)] = [:]
            var plan: String?
            var newestCaptured: Date?
            var headlineCaptured: Date?

            func snapshotKey(_ row: Row) -> String {
                let sourceKind: String = row["source_kind"] ?? ""
                let sourceSessionId: String = row["source_session_id"] ?? ""
                let limitName: String = row["limit_name"] ?? ""
                let timestamp: String = row["sample_timestamp"] ?? ""
                return [sourceKind, sourceSessionId, limitName, timestamp]
                    .joined(separator: "\u{1F}")
            }

            let pairedSecondarySnapshots = Set(rows.compactMap { row -> String? in
                let bucket: String = row["bucket"] ?? ""
                return bucket == CodexQuotaWindowBucket.secondary.rawValue
                    ? snapshotKey(row)
                    : nil
            })

            for row in rows {
                let rawBucket: String = row["bucket"] ?? ""
                guard let legacySlot = CodexQuotaWindowBucket(rawValue: rawBucket)
                else { continue }
                let limitName: String? = row["limit_name"]
                let usedPercent: Double = row["used_percent"] ?? 0
                guard let resetAt = parseDate(row["resets_at"] as String?),
                      let captured = parseDate(row["sample_timestamp"] as String?)
                else { continue }
                let windowStart = parseDate(row["window_start"] as String?)
                guard let bucket = CodexQuotaWindowClassifier.classifyPersisted(
                    legacySlot: legacySlot,
                    windowStart: windowStart,
                    sampleAt: captured,
                    resetAt: resetAt,
                    hasPairedSecondary: pairedSecondarySnapshots.contains(snapshotKey(row)))
                else { continue }

                if newestCaptured == nil || captured > newestCaptured! {
                    newestCaptured = captured
                    plan = row["plan_type"] as String?
                }

                let window = RateLimitSnapshot.Window(
                    usedPercent: usedPercent,
                    windowDuration: CodexQuotaWindowClassifier.duration(for: bucket),
                    resetAt: resetAt)

                if let limitName, !limitName.isEmpty {
                    var entry = additional[limitName] ?? (nil, nil)
                    if bucket == .primary { entry.primary = window }
                    else { entry.secondary = window }
                    additional[limitName] = entry
                } else {
                    headlineCaptured = captured
                    if bucket == .primary { primary = window }
                    else { secondary = window }
                }
            }

            // No usable rows (e.g. every row failed to parse `resets_at`)
            // → signal "nothing to hydrate" so the caller leaves the
            // menu-bar fallback alone.
            if primary == nil && secondary == nil && additional.isEmpty {
                return nil
            }

            // A recent per-model observation cannot refresh the headline quota.
            return RateLimitSnapshot(
                capturedAt: headlineCaptured ?? newestCaptured ?? Date(),
                planType: plan,
                primary: primary,
                secondary: secondary,
                additional: additional.map { (name, pair) in
                    RateLimitSnapshot.Additional(
                        limitName: name,
                        meteredFeature: nil,
                        primary: pair.primary,
                        secondary: pair.secondary)
                },
                resetCreditsAvailable: nil)
        }
    }
}
