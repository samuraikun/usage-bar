import Foundation
import XCTest
@testable import UsageCore

final class AntigravityQuotaSnapshotTests: XCTestCase {
    /// `agy usage --json` の出力と同じ形。会話の ID や説明文はファイルに書かない。
    private func usageOutput(remaining: String = "0.8231176137924194", reset: String = "2026-12-16T06:54:40Z", extraBucket: String = "") -> Data {
        Data(#"""
        {"conversation_id":"secret-conversation","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t82%\t2026-12-16T06:54:40Z\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"secret description","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Hydrogen","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit","window":"weekly","remaining_fraction":\#(remaining),"reset_time":"\#(reset)"}\#(extraBucket)]}]}}}
        """#.utf8)
    }

    private let now = Date(timeIntervalSince1970: 1_796_800_000) // 2026-12-09

    func testExtractsOnlyNumbersFromUsageOutput() throws {
        let snapshot = try XCTUnwrap(AntigravityQuotaSnapshot.fromUsageOutput(usageOutput(), now: now))
        XCTAssertEqual(snapshot.windows.count, 1)
        let window = try XCTUnwrap(snapshot.windows.first)
        XCTAssertEqual(window.group, "Gemini Models")
        XCTAssertEqual(window.name, "Weekly Limit Remaining")
        XCTAssertEqual(window.window, "weekly")
        XCTAssertEqual(window.used_percentage, (1 - 0.8231176137924194) * 100, accuracy: 1e-9)
        XCTAssertEqual(window.resets_at, LogTimestamp.parse("2026-12-16T06:54:40Z")?.timeIntervalSince1970)

        let encoded = String(decoding: try snapshot.encoded(), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret"), "出力のうち、数値と枠の名前以外はファイルに書かない")
        XCTAssertFalse(encoded.contains("Hydrogen"))

        let limits = snapshot.rateLimitSnapshot
        XCTAssertEqual(limits.windows.map { $0.label(in: .ja) }, ["週間枠（Gemini Models）"])
        XCTAssertEqual(limits.windows.map { $0.label(in: .en) }, ["Weekly (Gemini Models)"])
        XCTAssertEqual(limits.highestPercent(at: now) ?? 0, 17.69, accuracy: 0.01)
    }

    func testUnknownWindowFallsBackToBucketName() throws {
        let extra = #",{"id":"x","name":"Burst <b>Limit</b>","window":"burst","remaining_fraction":0.5}"#
        let snapshot = try XCTUnwrap(AntigravityQuotaSnapshot.fromUsageOutput(usageOutput(extraBucket: extra), now: now))
        XCTAssertEqual(snapshot.windows.count, 2)
        let burst = snapshot.rateLimitSnapshot.windows[1]
        XCTAssertNil(burst.windowMinutes)
        XCTAssertNil(burst.resetsAt)
        XCTAssertEqual(burst.usedPercent, 50)
        XCTAssertEqual(burst.label(in: .en), "Burst bLimitb (Gemini Models)", "画面に出す名前は英数字と一部の記号だけにする")
    }

    func testRejectsUnexpectedOutput() {
        XCTAssertNil(AntigravityQuotaSnapshot.fromUsageOutput(Data("garbage".utf8), now: now))
        XCTAssertNil(AntigravityQuotaSnapshot.fromUsageOutput(Data(#"{"status":"ERROR","command":{"name":"usage","data":{"groups":[]}}}"#.utf8), now: now))
        XCTAssertNil(AntigravityQuotaSnapshot.fromUsageOutput(Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#.utf8), now: now))
        XCTAssertNil(AntigravityQuotaSnapshot.fromUsageOutput(Data(#"{"status":"SUCCESS","command":{"name":"models","data":{"groups":[{"name":"g","buckets":[{"name":"n","remaining_fraction":0.1}]}]}}}"#.utf8), now: now))
        XCTAssertNil(AntigravityQuotaSnapshot.fromUsageOutput(usageOutput(remaining: "null"), now: now))
    }

    func testClampsOutOfRangeValues() throws {
        let snapshot = try XCTUnwrap(AntigravityQuotaSnapshot.fromUsageOutput(usageOutput(remaining: "-3", reset: "9999-01-01T00:00:00Z"), now: now))
        XCTAssertEqual(snapshot.windows.first?.used_percentage, 100)
        XCTAssertNil(snapshot.windows.first?.resets_at)
    }

    func testStaleFetchDoesNotLowerSameWindow() {
        let reset = now.timeIntervalSince1970 + 86400
        let newer = AntigravityQuotaSnapshot(observed_at: 2, windows: [.init(group: "g", name: "w", window: "weekly", used_percentage: 40, resets_at: reset)])
        let stale = AntigravityQuotaSnapshot(observed_at: 3, windows: [.init(group: "g", name: "w", window: "weekly", used_percentage: 30, resets_at: reset + 5)])
        XCTAssertEqual(stale.merged(onto: newer, now: now).windows.first?.used_percentage, 40)

        let nextWeek = AntigravityQuotaSnapshot(observed_at: 3, windows: [.init(group: "g", name: "w", window: "weekly", used_percentage: 1, resets_at: reset + 7 * 86400)])
        XCTAssertEqual(nextWeek.merged(onto: newer, now: now).windows.first?.used_percentage, 1)

        let other = AntigravityQuotaSnapshot(observed_at: 3, windows: [.init(group: "h", name: "w", window: "weekly", used_percentage: 5, resets_at: reset)])
        XCTAssertEqual(other.merged(onto: newer, now: now).windows.map(\.group), ["h", "g"])
        let expired = AntigravityQuotaSnapshot(observed_at: 1, windows: [.init(group: "g", name: "w", window: "weekly", used_percentage: 40, resets_at: now.timeIntervalSince1970 - 1)])
        XCTAssertEqual(other.merged(onto: expired, now: now).windows.map(\.group), ["h"])
    }

    func testLoadRejectsSymlinkedOversizedAndWrongVersion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("usagebar-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let valid = directory.appendingPathComponent("valid.json")
        let snapshot = AntigravityQuotaSnapshot(observed_at: now.timeIntervalSince1970, windows: [.init(group: "g", name: "w", window: "weekly", used_percentage: 500, resets_at: nil)])
        try snapshot.encoded().write(to: valid)
        XCTAssertEqual(AntigravityQuotaSnapshot.load(path: valid.path)?.windows.first?.used_percentage, 100)

        let link = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid)
        XCTAssertNil(AntigravityQuotaSnapshot.load(path: link.path))

        let big = directory.appendingPathComponent("big.json")
        try Data(repeating: 0x20, count: AntigravityQuotaSnapshot.maxFileBytes + 1).write(to: big)
        XCTAssertNil(AntigravityQuotaSnapshot.load(path: big.path))

        let wrongVersion = directory.appendingPathComponent("v2.json")
        try Data(#"{"version":2,"observed_at":1,"windows":[]}"#.utf8).write(to: wrongVersion)
        XCTAssertNil(AntigravityQuotaSnapshot.load(path: wrongVersion.path))
    }

    func testEngineReadsSnapshotAndReportsMissingHook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usagebar-agy-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("antigravity-quota.json")
        let engine = UsageEngine(configuration: .init(
            claudeRoots: [root.appendingPathComponent("claude").path],
            codexRoots: [root.appendingPathComponent("codex").path],
            claudeBridgeSnapshotPath: root.appendingPathComponent("claude.json").path,
            antigravitySnapshotPath: path.path
        ))

        await engine.scanAll()
        var summary = await engine.summary()
        XCTAssertNil(summary.antigravity.rateLimits)
        XCTAssertEqual(summary.antigravity.notes, [.antigravityHookNotConfigured])

        let snapshot = try XCTUnwrap(AntigravityQuotaSnapshot.fromUsageOutput(usageOutput(), now: Date()))
        try snapshot.encoded().write(to: path)
        await engine.process(changedPaths: [path.path])
        summary = await engine.summary()
        XCTAssertEqual(summary.antigravity.rateLimits?.windows.count, 1)
        XCTAssertEqual(summary.antigravity.notes, [])
        XCTAssertEqual(summary.provider(.antigravity), summary.antigravity)
    }
}

final class AntigravityHookTests: XCTestCase {
    func testInstallKeepsOtherHooksAndReplacesOurs() throws {
        let other: [String: Any] = ["lint": ["Stop": [["command": "./lint.sh"]]]]
        let first = AntigravityHook.installing(into: other, command: "old")
        let second = AntigravityHook.installing(into: first, command: "new")
        XCTAssertNotNil(second["lint"])
        let ours = try XCTUnwrap(second["usagebar"] as? [String: Any])
        XCTAssertEqual(Set(ours.keys), ["SessionStart", "Stop"])
        let stop = try XCTUnwrap((ours["Stop"] as? [[String: Any]])?.first)
        XCTAssertEqual(stop["command"] as? String, "new")
        XCTAssertEqual(stop["type"] as? String, "command")
        // hooks.json として書ける形であること。
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: second))

        let removed = try XCTUnwrap(AntigravityHook.removing(from: second))
        XCTAssertNil(removed["usagebar"])
        XCTAssertNotNil(removed["lint"])
        XCTAssertNil(AntigravityHook.removing(from: removed), "登録されていなければ何も変えない")
    }

    /// 偽の agy と中継コマンドで、フックのコマンドをシェルで実際に動かす。
    func testCommandPipesUsageToBridgeInBackgroundAndStopsRecursion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("usagebar hook '\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agy = directory.appendingPathComponent("agy")
        let bridge = directory.appendingPathComponent("usagebar-bridge")
        let output = directory.appendingPathComponent("received")
        try "#!/bin/sh\necho \"$1 $2 stdin=$(cat | wc -c | tr -d ' ')\"\n".write(to: agy, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n{ echo \"$1\"; cat; } > \"$(dirname \"$0\")/received\"\n".write(to: bridge, atomically: true, encoding: .utf8)
        for file in [agy, bridge] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        XCTAssertEqual(AntigravityHook.findAgy(path: "relative/dir:/nonexistent:" + directory.path), agy.path)
        XCTAssertEqual(AntigravityHook.findAgy(path: "/nonexistent"), "agy")

        let command = AntigravityHook.command(agy: agy.path, bridge: bridge.path)
        func run(environment: [String: String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = environment
            // フックの入力（Stop の JSON）は agy usage に渡さない。
            let stdin = Pipe()
            process.standardInput = stdin
            try process.run()
            stdin.fileHandleForWriting.write(Data(#"{"hookEventName":"Stop"}"#.utf8))
            try stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }

        try run(environment: ["PATH": "/usr/bin:/bin", "USAGEBAR_HOOK": "1"])
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "フックの中から呼ばれたときは何もしない")

        try run(environment: ["PATH": "/usr/bin:/bin"])
        // 新しく作ったスクリプトの初回の実行は、macOS の検査で数秒かかることがある。
        let deadline = Date().addingTimeInterval(20)
        let expected = "antigravity\nusage --json stdin=0\n"
        while (try? String(contentsOf: output, encoding: .utf8)) != expected, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), expected)
    }
}
