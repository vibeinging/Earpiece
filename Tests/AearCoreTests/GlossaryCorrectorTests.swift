import XCTest
@testable import AearCore

final class GlossaryCorrectorTests: XCTestCase {
    func testBackendDefaultsAndLegacySettings() throws {
        XCTAssertEqual(AppSettings().asrBackend, .autoSenseVoice)
        for json in [#"{"startAtLogin":true}"#, #"{"startAtLogin":true,"asrBackend":"future"}"#] {
            let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
            XCTAssertEqual(settings.asrBackend, .autoSenseVoice)
            XCTAssertTrue(settings.startAtLogin)
        }
    }

    func testBackendRoundTrip() throws {
        for backend in LocalASRBackend.allCases {
            var settings = AppSettings()
            settings.asrBackend = backend
            let data = try JSONEncoder().encode(settings)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["asrBackend"] as? String, backend.rawValue)
            XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: data), settings)
        }
    }

    func testBuiltInCorrections() {
        let corrector = GlossaryCorrector()
        XCTAssertEqual(corrector.correct("而反，打开而反悬浮窗。"), "耳返，打开耳返悬浮窗。")
        XCTAssertEqual(corrector.correct("先对其，再对其一下。"), "先对齐，再对齐一下。")
        let ordinary = "对其进行分析，然而反复讨论后他转而反对。"
        XCTAssertEqual(corrector.correct(ordinary), ordinary)
    }

    func testWholeIdentifiersInMixedText() {
        let corrector = GlossaryCorrector(
            terms: ["VexDB", "AgenticData", "AI", "lowercase"],
            quickNotes: ["使用 SQLite、CoreML 和 API，检查 Token/Prompt，Earpiece"]
        )
        XCTAssertEqual(corrector.correct("用vexdb和AGENTICDATA，sqlite coreml api token/prompt earpiece"),
                       "用VexDB和AgenticData，SQLite CoreML API Token/Prompt Earpiece")
        let unrelated = "myvexdb vexdb2 _vexdb vexdb_id apiary ai LOWERCASE"
        XCTAssertEqual(corrector.correct(unrelated), unrelated)
    }

    func testExplicitNamesAndNotes() {
        let corrector = GlossaryCorrector(terms: ["磐维"], speakerNames: ["王晔"], quickNotes: ["张三、耳返"])
        let corrected = corrector.correct("请王夜跟章三看盘围，王也在。")
        XCTAssertEqual(corrected, "请王晔跟张三看磐维，王晔在。")
        XCTAssertEqual(corrector.correct(corrected), corrected)
        XCTAssertEqual(corrector.correct("王，夜 王爷爷 王叶 王一"), "王，夜 王爷爷 王晔 王一")
    }

    func testAmbiguousAndDuplicateEntries() {
        let ambiguous = GlossaryCorrector(terms: ["王烨", "VexDB"], speakerNames: ["王晔"], quickNotes: ["VEXDB"])
        XCTAssertEqual(ambiguous.correct("王夜、王烨、王晔 vexdb"), "王夜、王烨、王晔 vexdb")
        let repeated = GlossaryCorrector(terms: ["王晔"], speakerNames: ["王晔"], quickNotes: ["王晔"])
        XCTAssertEqual(repeated.correct("王夜"), "王晔")
    }

    func testCommonWordsProtectedEvenWithHomophones() {
        let words = ["现在", "问题", "时间", "可以"]
        let homophones = ["县在", "文提", "石坚", "柯乙"]
        let corrector = GlossaryCorrector(speakerNames: homophones)
        let sentence = "现在可以讨论时间问题。"
        XCTAssertEqual(corrector.correct(sentence), sentence)
        let notes = GlossaryCorrector(terms: words, quickNotes: words)
        XCTAssertEqual(notes.correct(homophones.joined(separator: " ")), homophones.joined(separator: " "))
    }

    func testLongestNameAndLengthLimits() {
        let corrector = GlossaryCorrector(speakerNames: ["王", "张三", "张三李肆王五", "张三李四王五赵"])
        XCTAssertEqual(corrector.correct("汪 章散 章散里似汪午"), "汪 张三 张三李肆王五")
        XCTAssertEqual(GlossaryCorrector(terms: ["张三李四王五赵"]).correct("章散里似汪午照"), "章散里似汪午照")
    }

    func testPreservesFormattingAndSyllableBoundaries() {
        let corrector = GlossaryCorrector(terms: ["西安"])
        for text in ["", "  \n👩🏽‍💻\t", "西，安", "先", "西昂", "A耳\n返！"] {
            XCTAssertEqual(corrector.correct(text), text)
        }
    }
}
