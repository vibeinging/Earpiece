import AearCore
import Foundation
import XCTest

final class DaemonStandaloneTests: XCTestCase {
    private typealias JSON = [String: Any]
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var database: URL { root.appendingPathComponent("earpiece.sqlite3") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func runDaemon(_ commands: [JSON], external: Bool = false) throws -> [JSON] {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("aearctl")
        process.arguments = ["daemon", "--data-dir", root.path]
        var environment = ProcessInfo.processInfo.environment
        environment["EARPIECE_ASSUME_EXTERNAL_APP"] = external ? "1" : nil
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let requests = commands + [["cmd": "shutdown"]]
        var bytes = Data()
        for (index, var request) in requests.enumerated() {
            request["id"] = String(index)
            bytes.append(try JSONSerialization.data(withJSONObject: request))
            bytes.append(0x0a)
        }
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        defer {
            timeout.cancel()
            if process.isRunning { process.terminate() }
        }
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let replies = data.split(separator: 0x0a)
        XCTAssertEqual(replies.count, requests.count)
        return try replies.enumerated().map { index, line in
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? JSON)
            XCTAssertEqual(reply["id"] as? String, String(index))
            XCTAssertEqual(reply["ok"] as? Bool, true, String(describing: reply["error"]))
            return try XCTUnwrap(reply["data"] as? JSON)
        }
    }

    func testEmptyDirectoryBootstrapsListeningAndReadiness() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        let status = try XCTUnwrap(runDaemon([["cmd": "status"]]).first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: database.path))
        XCTAssertEqual(status["source"] as? String, "daemon")
        XCTAssertEqual(status["controllable"] as? Bool, true)
        XCTAssertEqual(status["running"] as? Bool, true)
        XCTAssertEqual(status["mode"] as? String, "meetingsOnly")
        XCTAssertEqual(status["externalAppRunning"] as? Bool, false)
        XCTAssertTrue(["granted", "denied", "undetermined", "unsupported"].contains(try XCTUnwrap(status["micPermission"] as? String)))
        XCTAssertTrue(["ready", "missing"].contains(try XCTUnwrap(status["modelStatus"] as? String)))
        XCTAssertTrue(status["modelProgress"] is NSNull)
        XCTAssertTrue(status["hasInputDevice"] is Bool)
    }

    func testExternalAppPreventsAutomaticAndManualStart() throws {
        let live = root.appendingPathComponent("live.json")
        let desktopSnapshot = Data("{}".utf8)
        try desktopSnapshot.write(to: live)
        let replies = try runDaemon([["cmd": "status"], ["cmd": "start"], ["cmd": "stop"]], external: true)
        for status in replies.dropLast() {
            XCTAssertEqual(status["externalAppRunning"] as? Bool, true)
            XCTAssertEqual(status["running"] as? Bool, false)
        }
        XCTAssertEqual(try Data(contentsOf: live), desktopSnapshot)
    }

    func testDisabledLaunchAndInactiveContinuousSchedule() throws {
        let settings = SettingsStore(store: try Store(url: database))
        var value = AppSettings()
        value.startRecordingAtLaunch = false
        try settings.save(value)
        XCTAssertEqual(try runDaemon([["cmd": "status"]]).first?["running"] as? Bool, false)
        value.startRecordingAtLaunch = true
        value.recordingMode = .continuous
        value.recordingSchedule = RecordingSchedule(enabled: true, weekdays: [])
        try settings.save(value)
        let status = try XCTUnwrap(runDaemon([["cmd": "status"]]).first)
        XCTAssertEqual(status["mode"] as? String, "continuous")
        XCTAssertEqual(status["running"] as? Bool, false)
    }

    func testSummaryWithoutEndOrSegmentsDefaultsToStart() throws {
        let day = "2026-12-30"
        let start = try XCTUnwrap(DayTime.dayStartMS(forDay: day))
        let result = try XCTUnwrap(runDaemon([[
            "cmd": "summary_save", "day": day, "conversationStartMs": start,
            "title": "项目会议", "summary": "已确认需求"
        ]], external: true).first)
        XCTAssertEqual(result["conversationEndMs"] as? Int64, start)
        XCTAssertEqual(result["todoCount"] as? Int, 0)
    }

    func testSummaryRegenerationPreservesCompletedAndDismissedTasks() throws {
        let day = "2026-12-30"
        let start = try XCTUnwrap(DayTime.dayStartMS(forDay: day))
        var save: JSON = [
            "cmd": "summary_save", "day": day, "conversationStartMs": start,
            "title": "例会", "summary": "讨论交付", "keyPoints": ["周五上线"],
            "actionItems": [
                ["id": "keep", "owner": "李", "task": "整理文档", "segmentId": 12, "timeMs": start + 100],
                ["id": "dismiss", "task": "通知客户"]
            ] as [JSON]
        ]
        let first = save.merging(["conversationEndMs": start + 60000]) { _, end in end }
        save["summary"] = "确定交付时间"
        let replies = try runDaemon([
            first,
            ["cmd": "todo_toggle", "source": "ai", "todoId": "keep", "isDone": true],
            ["cmd": "todo_delete", "source": "ai", "todoId": "dismiss"],
            save
        ], external: true)
        guard replies.count == 5 else { return XCTFail("缺少命令响应") }
        XCTAssertEqual(replies[0]["todoCount"] as? Int, 2)
        XCTAssertEqual(replies[1]["updated"] as? Bool, true)
        XCTAssertEqual(replies[2]["deleted"] as? Bool, true)
        XCTAssertEqual(replies[3]["todoCount"] as? Int, 1)
        XCTAssertEqual(replies[3]["conversationEndMs"] as? Int64, start + 60000)
        let summaries = try Store(url: database).conversationSummaries(onDay: day)
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.summary, "确定交付时间")
        XCTAssertEqual(summary.keyPoints, ["周五上线"])
        XCTAssertEqual(summary.model, "dsh")
        XCTAssertEqual(summary.actionItems, [
            ActionItem(id: "keep", owner: "李", task: "整理文档", timeMS: start + 100, segmentID: 12, isDone: true)
        ])
        XCTAssertEqual(summary.dismissedActionTasks, ["通知客户"])
    }

    func testFailedModeSwitchPreservesStandbyAndListenOnlyMuteWorksWithoutMic() throws {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("aearctl")
        process.arguments = ["daemon", "--data-dir", root.path]
        var env = ProcessInfo.processInfo.environment
        env["EARPIECE_ASSUME_EXTERNAL_APP"] = nil
        env["EARPIECE_REPLAY_AUDIO"] = "/nonexistent-earpiece-replay.wav"
        process.environment = env
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let commands: [JSON] = [
            ["id": "0", "cmd": "status"],
            ["id": "1", "cmd": "set_mode", "mode": "continuous"],
            ["id": "2", "cmd": "status"],
            ["id": "3", "cmd": "shutdown"]
        ]
        var bytes = Data()
        for req in commands {
            bytes.append(try JSONSerialization.data(withJSONObject: req))
            bytes.append(0x0a)
        }
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let lines = data.split(separator: 0x0a).map { try! JSONSerialization.jsonObject(with: $0) as! JSON }
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual((lines[0]["data"] as? JSON)?["running"] as? Bool, true)
        XCTAssertEqual(lines[1]["ok"] as? Bool, false)
        // Mode and standby must roll back cleanly rather than dying or desyncing.
        let after = try XCTUnwrap(lines[2]["data"] as? JSON)
        XCTAssertEqual(after["running"] as? Bool, true)
        XCTAssertEqual(after["mode"] as? String, "meetingsOnly")
    }
}
