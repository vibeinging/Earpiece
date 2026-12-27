import Foundation
import XCTest
@testable import AearCore

final class LegacyMigrationAndTranslationStoreTests: AearTestCase {
    func testLegacyDirectoryAndDatabaseMigration() throws {
        let support = scratch.appendingPathComponent("Application Support")
        let old = support.appendingPathComponent("A-ear")
        let new = support.appendingPathComponent("Earpiece")
        let relative = "Recordings/2026-12-04/143005.caf"
        let audio = try writeFile(old.appendingPathComponent(relative), bytes: 128)
        var chunk = chunkRecord(audio)
        let external = try writeFile(scratch.appendingPathComponent("external/2026-12-04/143010.caf"), bytes: 64)
        var outside = chunkRecord(external)
        do {
            let store = try Store(url: old.appendingPathComponent("aear.sqlite3"))
            try store.insertChunk(&chunk)
            try store.insertChunk(&outside)
            try store.recordTranscript(.init(chunkID: chunk.id, state: .done, finishedMS: 1), segments: [
                .init(chunkID: chunk.id, startMS: 1, endMS: 2, day: chunk.day, text: "Existing line")
            ])
            try store.db.execute("ALTER TABLE segments DROP COLUMN translatedText")
        }

        StorageLayout.useRoot(new)
        XCTAssertFalse(StorageLayout.migrateLegacyDataDirectoryIfNeeded())
        XCTAssertTrue(try StorageLayout.migrateLegacyDirectory(from: old, to: new))
        XCTAssertFalse(try StorageLayout.migrateLegacyDirectory(from: old, to: new))
        XCTAssertEqual(StorageLayout.databaseURL.lastPathComponent, "earpiece.sqlite3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: StorageLayout.databaseURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: new.appendingPathComponent("aear.sqlite3").path))
        let migrated = try Store()
        let updated = try XCTUnwrap(migrated.chunk(id: chunk.id))
        XCTAssertEqual(updated.filePath, new.appendingPathComponent(relative).path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: updated.filePath)).count, 128)
        XCTAssertEqual(try migrated.chunk(id: outside.id)?.filePath, external.path)
        let line = try XCTUnwrap(migrated.segments(chunkID: chunk.id).first)
        XCTAssertEqual(line.text, "Existing line")
        XCTAssertNil(line.translatedText)
        try migrated.updateSegmentTranslation(segmentID: line.id, translatedText: "历史记录")
        XCTAssertEqual(try migrated.searchSegments(query: "历史").first?.id, line.id)
    }

    func testRewritesMissingAudioButKeepsOldFileUntilReplacementExists() throws {
        let support = scratch.appendingPathComponent("Application Support")
        let old = support.appendingPathComponent("A-ear")
        let new = support.appendingPathComponent("Earpiece")
        let database = new.appendingPathComponent("earpiece.sqlite3")
        let present = "Recordings/2026-12-04/143005.caf"
        let missing = "Recordings/2026-12-04/143010.caf"
        var retained = chunkRecord(try writeFile(old.appendingPathComponent(present), bytes: 4))
        var expired = chunkRecord(old.appendingPathComponent(missing))
        do {
            let store = try Store(url: database)
            try store.insertChunk(&retained)
            try store.insertChunk(&expired)
        }
        do {
            let store = try Store(url: database)
            XCTAssertEqual(try store.chunk(id: retained.id)?.filePath, retained.filePath)
            XCTAssertEqual(try store.chunk(id: expired.id)?.filePath, new.appendingPathComponent(missing).path)
        }
        try writeFile(new.appendingPathComponent(present), bytes: 4)
        XCTAssertEqual(try Store(url: database).chunk(id: retained.id)?.filePath, new.appendingPathComponent(present).path)
    }

    func testPrecreatedDestinationAndInterruptedRename() throws {
        let old = scratch.appendingPathComponent("A-ear")
        let new = scratch.appendingPathComponent("Earpiece")
        try StorageLayout.ensureDirectory(new)
        try writeFile(old.appendingPathComponent("aear.sqlite3"), bytes: 9)
        try writeFile(old.appendingPathComponent("Recordings/clip.caf"), bytes: 7)
        XCTAssertTrue(try StorageLayout.migrateLegacyDirectory(from: old, to: new))
        XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("Recordings/clip.caf")).count, 7)

        let interrupted = scratch.appendingPathComponent("interrupted")
        try writeFile(interrupted.appendingPathComponent("aear.sqlite3"), bytes: 9)
        try writeFile(interrupted.appendingPathComponent("earpiece.sqlite3-wal"), bytes: 6)
        try writeFile(interrupted.appendingPathComponent("aear.sqlite3-shm"), bytes: 3)
        XCTAssertTrue(try StorageLayout.migrateLegacyDirectory(from: old, to: interrupted))
        XCTAssertEqual(try Data(contentsOf: interrupted.appendingPathComponent("earpiece.sqlite3")).count, 9)
        XCTAssertEqual(try Data(contentsOf: interrupted.appendingPathComponent("earpiece.sqlite3-wal")).count, 6)
        XCTAssertEqual(try Data(contentsOf: interrupted.appendingPathComponent("earpiece.sqlite3-shm")).count, 3)
    }

    func testExistingDatabaseIsNeverReplacedAndSidecarsMove() throws {
        let old = scratch.appendingPathComponent("A-ear")
        let new = scratch.appendingPathComponent("Earpiece")
        try writeFile(old.appendingPathComponent("aear.sqlite3"), bytes: 5)
        for suffix in ["-wal", "-shm", "-journal"] {
            try writeFile(old.appendingPathComponent("aear.sqlite3" + suffix), bytes: 3)
        }
        XCTAssertTrue(try StorageLayout.migrateLegacyDirectory(from: old, to: new))
        for suffix in ["-wal", "-shm", "-journal"] {
            XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("earpiece.sqlite3" + suffix)).count, 3)
        }
        let another = try writeFile(old.appendingPathComponent("aear.sqlite3"), bytes: 8)
        XCTAssertFalse(try StorageLayout.migrateLegacyDirectory(from: old, to: new))
        XCTAssertEqual(try Data(contentsOf: another).count, 8)
        XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("earpiece.sqlite3")).count, 5)
    }

    func testTranslationSurvivesDraftFinalAndReopen() throws {
        var chunk = chunkRecord(scratch.appendingPathComponent("2026-12-04/143005.caf"))
        let id: Int64
        do {
            let store = try Store()
            try store.insertChunk(&chunk)
            let line = SegmentRecord(chunkID: chunk.id, startMS: 1, endMS: 2, day: chunk.day,
                                     text: "Ship on Friday", translatedText: "周五发布")
            try store.saveDraftSegments([line], forChunkID: chunk.id)
            XCTAssertEqual(try store.segments(chunkID: chunk.id).first?.translatedText, "周五发布")
            try store.recordTranscript(.init(chunkID: chunk.id, state: .done, finishedMS: 3), segments: [line])
            id = try XCTUnwrap(store.searchSegments(query: "Friday 发布").first?.id)
            try store.updateSegmentTranslation(segmentID: id, translatedText: "周五上线")
        }
        let reopened = try Store()
        let hit = try XCTUnwrap(reopened.searchAll(query: "上线").first?.segment)
        XCTAssertEqual(hit.text, "Ship on Friday")
        XCTAssertEqual(hit.translatedText, "周五上线")
        XCTAssertEqual(hit.id, id)
        XCTAssertTrue(try reopened.searchSegments(query: "发布").isEmpty)
        try reopened.updateSegmentTranslation(segmentID: id, translatedText: nil)
        XCTAssertTrue(try reopened.searchAll(query: "上线").isEmpty)
        XCTAssertEqual(try reopened.searchSegments(query: "Friday").first?.id, id)
    }

    func testLegacyModelConfigurationDoesNotEnableLiveCopilot() throws {
        let decoder = JSONDecoder()
        let legacy = Data(#"{"llm":{"model":"existing-model"}}"#.utf8)
        let settings = try decoder.decode(AppSettings.self, from: legacy)
        XCTAssertEqual(settings.llm.model, "existing-model")
        XCTAssertFalse(settings.copilotEnabled)
        XCTAssertTrue(AppSettings().copilotEnabled)
        for value in ["null", "false", "1"] {
            let data = Data(#"{"copilotEnabled":\#(value)}"#.utf8)
            XCTAssertFalse(try decoder.decode(AppSettings.self, from: data).copilotEnabled)
        }
    }

    func testIndependentTracksAlignAfterSixtySecondsOfSkippedSilence() {
        let start: Int64 = 1_800_000_000_000
        var me = LiveStreamTimeline(sampleRate: 16_000)
        var peer = LiveStreamTimeline(sampleRate: 16_000)
        for index in 0..<640 {
            let onset = start + Int64(index * 100)
            me.recordSubmission(frameCount: 1_600, wallStartMS: onset)
            // Peer submits the first two seconds, then resumes at wall second 62.
            if index < 20 || index >= 620 {
                peer.recordSubmission(frameCount: 1_600, wallStartMS: onset)
            }
        }
        XCTAssertEqual(peer.mapStreamOffsetToWallMS(1.999), start + 1_999)
        XCTAssertEqual(peer.mapStreamOffsetToWallMS(2), start + 62_000)
        XCTAssertEqual(peer.mapStreamOffsetToWallMS(2.375), start + 62_375)
        XCTAssertEqual(peer.mapStreamOffsetToWallMS(2.375), me.mapStreamOffsetToWallMS(62.375))
        // A delayed final result still uses the span before the gap.
        XCTAssertEqual(peer.mapStreamOffsetToWallMS(0.425), start + 425)
    }

    func testTimelineStartsAtFirstSubmittedBufferAndResetsPerRequest() {
        var timeline = LiveStreamTimeline(sampleRate: 48_000)
        XCTAssertNil(timeline.mapStreamOffsetToWallMS(0))
        timeline.recordSubmission(frameCount: 0, wallStartMS: 1)
        timeline.recordSubmission(frameCount: 12_000, wallStartMS: 60_000)
        XCTAssertEqual(timeline.mapStreamOffsetToWallMS(0), 60_000)
        XCTAssertEqual(timeline.mapStreamOffsetToWallMS(0.125), 60_125)
        XCTAssertNil(timeline.mapStreamOffsetToWallMS(.nan))
        XCTAssertNil(timeline.mapStreamOffsetToWallMS(-1))
        timeline = LiveStreamTimeline(sampleRate: 48_000)
        timeline.recordSubmission(frameCount: 480, wallStartMS: 90_000)
        XCTAssertEqual(timeline.mapStreamOffsetToWallMS(0.005), 90_005)
    }

    func testLegacySettingsDefaultsAndRoundTrip() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"chunkSeconds":120}"#.utf8))
        XCTAssertEqual(settings.chunkSeconds, 120)
        XCTAssertFalse(settings.copilotEnabled)
        XCTAssertTrue(settings.copilotAutoPopupInCall)
        XCTAssertNil(settings.activeWorkspaceProfileID)
        XCTAssertEqual(settings.userRoleBrief, "")
        XCTAssertEqual(settings.peerLanguageMode, .bilingualAuto)
        XCTAssertEqual(PeerLanguageMode.allCases.map(\.preferredASRIdentifier), ["zh-CN", "en-US", "zh-CN"])
        settings.copilotEnabled = true
        settings.copilotAutoPopupInCall = false
        settings.activeWorkspaceProfileID = "wp_test"
        settings.userRoleBrief = "研发"
        settings.peerLanguageMode = .english
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
    }
}
