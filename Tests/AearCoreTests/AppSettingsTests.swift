import XCTest
@testable import AearCore

final class AppSettingsTests: AearTestCase {
    private func decode(_ json: String) -> AppSettings? {
        try? JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    func testDefaultsRoundTrip() throws {
        let defaults = AppSettings()
        let data = try JSONEncoder().encode(defaults)

        XCTAssertEqual(decode(String(decoding: data, as: UTF8.self)), defaults)
        XCTAssertTrue(defaults.deleteSilentAudio, "silent audio cleanup is enabled by default to avoid filling disk on empty nights/weekends")
    }

    func testSettingsFromAnEarlierBuildKeepTheirValues() {
        let settings = decode(#"{"startAtLogin":true,"retention":{"days":7}}"#)

        XCTAssertEqual(settings?.startAtLogin, true)
        XCTAssertEqual(settings?.retention.days, 7)
        XCTAssertEqual(settings?.deleteSilentAudio, true)
        XCTAssertEqual(settings?.startRecordingAtLaunch, true)
        XCTAssertNil(settings?.storageLocation)
    }

    func testLegacyLanguageAndDisabledCopilotSurviveReloadAndPresetChange() throws {
        XCTAssertEqual(decode("{}")?.peerLanguageMode, .bilingualAuto)
        var settings = try XCTUnwrap(decode(#"{"peerLanguageMode":"chinese","copilotEnabled":false}"#))
        settings.llm.applyPreset(.ollama)
        for _ in 0..<2 {
            settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(settings.peerLanguageMode, .chinese)
            XCTAssertFalse(settings.translatesPeerSpeech)
            XCTAssertFalse(settings.copilotEnabled)
            XCTAssertFalse(settings.llm.enabled)
        }
    }

    func testMeetingAutomationPreferencesAreIndependentAndPersisted() throws {
        var s = try XCTUnwrap(decode(#"{"peerLanguageMode":"english","copilotEnabled":true}"#))
        XCTAssertTrue(s.autoPromptEnabled && s.translatesPeerSpeech)
        for prompt in [false, true] {
            s.autoPromptEnabled = prompt
            for translation in [false, true] {
                s.setAutoTranslateEnabled(translation)
                s = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
                XCTAssertEqual(s.autoPromptEnabled, prompt)
                XCTAssertEqual(s.translatesPeerSpeech, translation)
                XCTAssertEqual(s.peerLanguageMode, .english)
            }
        }
        s.selectPeerLanguageMode(.chinese)
        XCTAssertFalse(s.translatesPeerSpeech)
        s.setAutoTranslateEnabled(true)
        XCTAssertEqual(s.peerLanguageMode, .bilingualAuto)
        XCTAssertTrue(s.translatesPeerSpeech)
        s.setAutoTranslateEnabled(false)
        s.selectPeerLanguageMode(.english)
        XCTAssertTrue(s.translatesPeerSpeech)
        XCTAssertFalse(s.llm.enabled)
    }

    func testOneUnreadableValueLeavesTheOthersAlone() {
        let settings = decode(#"{"retention":"坏掉了","startRecordingAtLaunch":false,"chunkSeconds":600}"#)

        XCTAssertEqual(settings?.startRecordingAtLaunch, false)
        XCTAssertEqual(settings?.chunkSeconds, 600)
        XCTAssertEqual(settings?.retention, RetentionPolicy(days: 30))
    }

    func testRecordingModeRoundTripAndBackwardDefault() throws {
        XCTAssertEqual(AppSettings().recordingMode, .meetingsOnly)

        let legacy = decode(#"{"startAtLogin":false}"#)
        XCTAssertEqual(legacy?.recordingMode, .continuous)

        var updated = AppSettings()
        updated.recordingMode = .continuous
        let data = try JSONEncoder().encode(updated)
        XCTAssertEqual(decode(String(decoding: data, as: UTF8.self))?.recordingMode, .continuous)
    }

    func testPauseOnScreenLockRoundTripAndLegacyDefault() throws {
        let defaults = AppSettings()
        XCTAssertTrue(defaults.pauseOnScreenLock)

        let legacy = decode(#"{"startAtLogin":true}"#)
        XCTAssertEqual(legacy?.pauseOnScreenLock, true)

        var updated = AppSettings()
        updated.pauseOnScreenLock = false
        let data = try JSONEncoder().encode(updated)
        XCTAssertEqual(decode(String(decoding: data, as: UTF8.self))?.pauseOnScreenLock, false)
    }

    func testLegacySettingsIgnoreRetiredKeysOnRoundTrip() throws {
        let url = StorageLayout.databaseURL
        let day = "2026-12-04"
        var chunk = ChunkRecord(
            startMS: ms(hour: 10, minute: 0, day: day), durationMS: 60_000, day: day,
            filePath: scratch.appendingPathComponent("original.caf").path,
            deviceName: "USB Mic", origin: .recovered
        )
        do {
            let store = try Store(url: url)
            try store.insertChunk(&chunk)
            try store.setValue("settings", [
                "lanSyncEnabled": true,
                "iCloudInboxEnabled": true,
                "pauseOnScreenLock": false,
            ])
        }

        let store = try Store(url: url)
        let settingsStore = SettingsStore(store: store)
        let settings = settingsStore.load()
        XCTAssertFalse(settings.pauseOnScreenLock)
        XCTAssertFalse(settings.copilotEnabled)
        XCTAssertEqual(settings.recordingMode, .continuous)

        try settingsStore.save(settings)
        XCTAssertEqual(settingsStore.load(), settings)
        let rows = try store.db.query("SELECT value FROM meta WHERE key = 'settings'") { $0.text(0) }
        let json = try XCTUnwrap(rows.first)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertNil(saved["lanSyncEnabled"])
        XCTAssertNil(saved["iCloudInboxEnabled"])
        XCTAssertEqual(try store.chunk(id: chunk.id), chunk)
    }
}
