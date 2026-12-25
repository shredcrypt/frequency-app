import XCTest

final class UsageTelemetryTests: XCTestCase {
    func testHostOnlyStripsCredentialsPathsAndQueries() {
        XCTAssertEqual(
            TelemetryPrivacy.hostOnly("https://user:secret@www.YouTube.com:443/watch?v=dQw4w9WgXcQ#t=10"),
            "youtube.com"
        )
        XCTAssertEqual(
            TelemetryPrivacy.hostOnly("https://drive.google.com/drive/folders/abc123?usp=sharing"),
            "drive.google.com"
        )
        XCTAssertEqual(
            TelemetryPrivacy.hostOnly("clarity.microsoft.com/projects/view/123"),
            "clarity.microsoft.com"
        )
        XCTAssertEqual(TelemetryPrivacy.hostOnly(""), "")
        XCTAssertEqual(TelemetryPrivacy.hostOnly("not a host with spaces"), "")
        XCTAssertEqual(TelemetryPrivacy.hostOnly("mailto:test@example.com"), "")
    }

    func testEditRatioMeasuresExactMinorAndTotalRewrite() {
        XCTAssertEqual(TelemetryPrivacy.editRatio(drafted: "sounds good see you soon", sent: "  sounds good see you soon\n"), 0.0, accuracy: 0.0001)

        let minor = TelemetryPrivacy.editRatio(
            drafted: "sounds good see you soon",
            sent: "sounds good see you later"
        )
        XCTAssertGreaterThan(minor, 0.0)
        XCTAssertLessThan(minor, 0.3)

        let rewrite = TelemetryPrivacy.editRatio(
            drafted: "glad da knee is better bun bun",
            sent: "sounds expensive"
        )
        XCTAssertEqual(rewrite, 1.0, accuracy: 0.0001)
    }

    func testSanitizeDropsBlockedKeysAndPreservesMetrics() {
        let sanitized = TelemetryPrivacy.sanitize(fields: [
            "network": "signal",
            "body": "Secret private chat message",
            "text": "Draft reply text",
            "draft": "Do not store this",
            "password": "hunter2",
            "url": "https://private.example/secret?token=123",
            "reason": "HTTP 500 {\"prompt\":\"Hey babe\"}",
            "host": "https://www.fanvue.com/messages?id=99",
            "latency_ms": 1420,
            "edit_ratio": 0.125,
            "in_split": true,
        ])
        XCTAssertNil(sanitized["body"])
        XCTAssertNil(sanitized["text"])
        XCTAssertNil(sanitized["draft"])
        XCTAssertNil(sanitized["password"])
        XCTAssertNil(sanitized["url"])
        XCTAssertNil(sanitized["reason"])
        XCTAssertEqual(sanitized["network"], .string("signal"))
        XCTAssertEqual(sanitized["host"], .string("fanvue.com"))
        XCTAssertEqual(sanitized["latency_ms"], .int(1420))
        XCTAssertEqual(sanitized["edit_ratio"], .double(0.125))
        XCTAssertEqual(sanitized["in_split"], .bool(true))
    }

    func testClassifyAIErrorCodeUsesFixedPrivacySafeCodes() {
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("HTTP 429: free-models-per-day exceeded"), "daily_limit")
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("nemotron: HTTP 429 rate limit"), "rate_limit")
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("timed out waiting on upstream"), "timeout")
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("empty reply"), "empty_reply")
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("HTTP 401 unauthorized"), "auth_error")
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("HTTP 404: no endpoints"), "model_unavailable")
        XCTAssertEqual(TelemetryPrivacy.classifyAIErrorCode("weird raw payload containing Secret Chat Text"), "unknown")
    }

    func testStorageAppendsRotatesAndSummarizesJSONL() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("frequency-telemetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("usage-telemetry.jsonl")
        let storage = TelemetryStorage(fileURL: logURL, maxBytes: 1024 * 1024)

        let events: [TelemetryEvent] = [
            TelemetryEvent(ts: 1000, event: "tab_switch", fields: [
                "from": .string("net:signal"),
                "to": .string("youtube"),
                "dwell_ms": .int(18000),
                "via": .string("click"),
            ]),
            TelemetryEvent(ts: 2000, event: "ai_draft_ready", fields: [
                "network": .string("signal"),
                "model": .string("gemma-4-26b-a4b-it"),
                "latency_ms": .int(1200),
                "context_msgs": .int(50),
                "feedback_count": .int(2),
            ]),
            TelemetryEvent(ts: 2500, event: "ai_draft_ready", fields: [
                "network": .string("signal"),
                "model": .string("nemotron-3.5-lightning"),
                "latency_ms": .int(2400),
            ]),
            TelemetryEvent(ts: 3000, event: "ai_draft_ready", fields: [
                "network": .string("fanvue"),
                "model": .string("nemotron-3.5-super-vl"),
                "latency_ms": .int(1800),
            ]),
            TelemetryEvent(ts: 4000, event: "ai_draft_outcome", fields: [
                "network": .string("signal"),
                "outcome": .string("sent_as_is"),
                "model": .string("gemma-4-26b-a4b-it"),
            ]),
            TelemetryEvent(ts: 5000, event: "ai_draft_outcome", fields: [
                "network": .string("signal"),
                "outcome": .string("sent_edited"),
                "edit_ratio": .double(0.18),
            ]),
            TelemetryEvent(ts: 6000, event: "ai_draft_outcome", fields: [
                "network": .string("signal"),
                "outcome": .string("dismissed"),
            ]),
            TelemetryEvent(ts: 7000, event: "split_opened", fields: [
                "primary": .string("net:signal"),
                "secondary": .string("youtube"),
                "via": .string("toolbar"),
            ]),
        ]

        storage.flushSync(events: events)
        let summary = storage.loadSummarySync()

        XCTAssertEqual(summary.totalEvents, 8)
        XCTAssertEqual(summary.aiDraftsReady, 3)
        XCTAssertEqual(summary.aiAcceptedCount, 2)
        XCTAssertEqual(summary.aiOutcomeCount, 3)
        XCTAssertEqual(summary.aiAcceptanceRate ?? 0, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(summary.medianAILatencyMs, 1800)
        XCTAssertEqual(summary.splitSessions, 1)
        XCTAssertEqual(summary.topTabKind, "net:signal")
        XCTAssertGreaterThan(summary.fileSizeBytes, 0)

        // Verify rotation moves oversized file to .prev.jsonl cleanly.
        let smallRotator = TelemetryStorage(fileURL: logURL, maxBytes: 100)
        smallRotator.flushSync(events: [TelemetryEvent(ts: 9000, event: "action", fields: ["detail": .string("rotated")])])
        XCTAssertTrue(FileManager.default.fileExists(atPath: smallRotator.backupURL.path))
        let rotatedSummary = smallRotator.loadSummarySync()
        XCTAssertEqual(rotatedSummary.totalEvents, 1)
    }

    func testClearAsyncCancelsPendingQueuedAppends() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("frequency-telemetry-clear-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("usage-telemetry.jsonl")
        let storage = TelemetryStorage(fileURL: logURL)

        storage.append(events: [TelemetryEvent(ts: 1000, event: "action", fields: ["detail": .string("stale")])])
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            storage.clearAsync { continuation.resume() }
        }
        let afterClear = storage.loadSummarySync()
        XCTAssertEqual(afterClear.totalEvents, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
    }
}
