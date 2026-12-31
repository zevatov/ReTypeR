import XCTest
import AppKit
import Combine
@testable import ReTypeR

/// Regression pairs taken verbatim from the v1.2 production log
/// (`~/Library/Application Support/ReTypeR/conversion_log.jsonl`).
/// Each case reproduces a real user-visible failure; expectations follow the
/// task's ground truth, not the logged (buggy) output.
final class LogRegressionTests: XCTestCase {

    override func setUpWithError() throws {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()
    }

    override func tearDownWithError() throws {
        SmartScorer.shared.resetHysteresis()
    }

    private func convert(_ text: String) -> String {
        LayoutMapper.shared.convert(text, smart: true, source: .hotkey)
    }

    /// Log: `tcnm ,tpkbvbnyst ,tcgkfnyst vjltkb` was left half-converted.
    /// NOTE: the task's expected «платные» is unreachable honestly — in the
    /// Russian Mac layout `,` maps to «б», so `,tcgkfnyst` yields
    /// «бесплатные», and the full run converts to «есть безлимитные
    /// бесплатные модели». The regression target is "fully converted RU run",
    /// which this asserts.
    func testLog01FreePaidModels() {
        XCTAssertEqual(convert("tcnm ,tpkbvbnyst ,tcgkfnyst vjltkb"),
                       "есть безлимитные бесплатные модели")
    }

    /// Mixed phrase: RU part must survive, EN fragment must still convert.
    func testLog02MixedPhraseRuPartUntouched() {
        let input = "800к токенов на Гемени + 0.1$ за привязку тг + tcnm ,tpkbvbnyst ,tcgkfnyst vjltkb"
        let output = convert(input)
        // RU-часть не портится.
        XCTAssertTrue(output.contains("800к токенов"), "RU part damaged: \(output)")
        XCTAssertTrue(output.contains("Гемени"), "word-like «Гемени» must stay: \(output)")
        XCTAssertTrue(output.contains("привязку тг"), "slang «тг» must stay: \(output)")
        // EN-набор конвертируется в RU-слова.
        XCTAssertTrue(output.contains("есть безлимитные бесплатные модели"),
                      "EN run not converted: \(output)")
    }

    /// Log: `PFGECNB KJRFK[JCN` produced `ЗАПУСТИ KJRFK[JCN` (CAPS lost).
    func testLog03CapsLaunchLocalhost() {
        XCTAssertEqual(convert("PFGECNB KJRFK[JCN"), "ЗАПУСТИ ЛОКАЛХОСТ")
    }

    /// Log: `NTCNS FCCTNJD` produced `NTCNS АССЕТОВ` (first word lost).
    /// NOTE: `ntcns` maps to «тесты» (plural) per the actual layout map, so
    /// the honest full conversion is «ТЕСТЫ АССЕТОВ»; the v1.2 bug (losing
    /// the first word) is what must not recur.
    func testLog04CapsTestAssets() {
        XCTAssertEqual(convert("NTCNS FCCTNJD"), "ТЕСТЫ АССЕТОВ")
    }

    /// Log: lone nickname `erafox` became `укфащч`.
    func testLog05LoneNicknameErafoxUntouched() {
        XCTAssertEqual(convert("erafox"), "erafox")
    }

    /// Log: OCR-ish garbage `• USa•C` became `• ГЫф•С`.
    func testLog06BulletGarbageUntouched() {
        XCTAssertEqual(convert("• USa•C"), "• USa•C")
    }

    /// Log: hyphenated OCR junk must never flip. Per spec §1.3/T-C-C1 this is
    /// an OCR-source rule; the hotkey path legitimately converts the second
    /// fragment («n-if,kjyjd» → «т-шаблонов»).
    func testLog07HyphenatedOcrJunkUntouched() {
        XCTAssertEqual(
            LayoutMapper.shared.convert("т-шаблонов n-if,kjyjd", smart: true, source: .ocr),
            "т-шаблонов n-if,kjyjd"
        )
    }

    /// User reference (Hero SMS transliteration): MUST convert exactly so.
    func testLog08HeroSMSTransliteration() {
        XCTAssertEqual(convert("[bhjcvc"), "хиросмс")
    }

    /// Canonical greeting with SI units kept intact.
    func testLog09GreetingWithUnits() {
        XCTAssertEqual(convert("ghbdtn kb gb bp"), "привет kb gb bp")
    }

    /// Glued words: split into two valid words or stay unchanged — never fuse
    /// into «ключмоделей».
    func testLog10GluedKeyModels() {
        let output = convert("rk.xvjltktq")
        XCTAssertTrue(output == "ключ моделей" || output == "rk.xvjltktq",
                      "expected split or unchanged, got \(output)")
    }

    /// Log #88: Russian slang «кароч» in a valid Russian sentence must never be
    /// converted to English garbage «rfhjx» via edge-trimming «каро».
    func testLog11KarochInRussianPhraseUntouched() {
        let input = "кароч и на телефоне и на маке вот эта вот скачай "
        XCTAssertEqual(convert(input), input)
    }

    /// Log #68: Russian «хф» must not turn into «[a» (unbalanced bracket +
    /// single letter «a») inside a Russian/mixed sentence.
    func testLog12KhfBracketArtifactUntouched() {
        let input = "токены хф отозвал все gjlcrf;b"
        let output = convert(input)
        XCTAssertTrue(output.contains("хф"), "«хф» must stay untouched, got: \(output)")
        XCTAssertFalse(output.contains("[a"), "must not produce '[a', got: \(output)")
        XCTAssertTrue(output.contains("подскажи"), "EN part must still convert: \(output)")
    }

    /// Log #6/#7: 5-letter transliterated/brand words with overwhelming bigram
    /// contrast («рфмфд» → «haval») should resolve cleanly.
    func testLog13FiveLetterBigramHaval() {
        XCTAssertEqual(convert("рфмфд"), "haval")
    }

    /// Log #11/#21: longer unknown compounds/brands («фтньщвуд» → «anymodel»,
    /// «ыещтладн» → «stonkfly») convert when original bigrams are clearly invalid.
    func testLog14LongCompoundBigramAnymodelAndStonkfly() {
        XCTAssertEqual(convert("фтньщвуд"), "anymodel")
        XCTAssertEqual(convert("ыещтладн"), "stonkfly")
    }

    /// Log #17: non-dictionary Russian slang («xtryb» → «чекни») next to an
    /// actively converted neighbor («kjub» → «логи») should follow the conversion.
    func testLog15CheckniLogiWithConvertedNeighbor() {
        XCTAssertEqual(convert("xtryb kjub"), "чекни логи")
    }

    /// Log #15/#28/#35: «of» resolves to «ща» when surrounded by actively
    /// converted EN→RU words and no kept English context, while staying «of»
    /// alone and in English/bilingual sentences.
    func testLog16OfToShaInConvertedRussianContext() {
        XCTAssertEqual(convert("cer z of gjlevfk"), "сук я ща подумал")
        XCTAssertEqual(convert("of"), "of")
        XCTAssertEqual(convert("a cup of tea"), "a cup of tea")
        XCTAssertEqual(convert("это of course круто"), "это of course круто")
    }

    /// Log #105: «j,cblbfyt» → «обсидиане» must convert both standalone and inside
    /// a mixed sentence alongside non-dictionary Russian words («кароч,», «параллел»).
    func testLog17ObsidianMixedSentenceWithKaroch() {
        XCTAssertEqual(convert("j,cblbfyt"), "обсидиане")
        let input = "лан ща скачаю параллел десктоп кароч, pfabrcbheq d j,cblbfyt dct ghj,ktvs rfrbt ,skb b yf ,eleott xnj, "
        let expected = "лан ща скачаю параллел десктоп кароч, зафиксируй в обсидиане все проблемы какие были и на будущее чтоб "
        XCTAssertEqual(convert(input), expected)
    }

    /// Log #108: «'n» (1 letter + apostrophe) → «эт» converts when neighboring words
    /// actively converted EN→RU, while staying untouched in isolation.
    func testLog18ApostropheTwoLetterEtInConvertedContext() {
        XCTAssertEqual(convert("'n"), "'n")
        XCTAssertEqual(
            convert("'n jn ueukf ghjcnj cjplftim yjdsq ,kjryjn "),
            "эт от гугла просто создаешь новый блокнот "
        )
    }

    /// Log #101 & #68: bound prefixes («анти-», «пере-») must not be split off
    /// from compound words by splitCandidate.
    func testLog19CompoundPrefixWordsNotSplit() {
        XCTAssertEqual(convert("fynbuhfdbnb"), "антигравити")
        XCTAssertEqual(convert("gthtdsgecnbnm"), "перевыпустить")
        XCTAssertEqual(
            convert("ghb ghbukfitybb d ctvm. rdjnf fynbuhfdbnb j,ofz bkb kbxyfz"),
            "при приглашении в семью квота антигравити общая или личная"
        )
    }

    /// StatisticsManager.reset() must clear persisted history.json even when
    /// history recording is currently toggled off.
    func testStatisticsResetClearsPersistedHistoryWhenDisabled() {
        let prevEnabled = PreferencesManager.shared.isHistoryEnabled
        let prevTotal = StatisticsManager.shared.totalConversions
        let prevChars = StatisticsManager.shared.totalCharactersConverted
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReTypeRTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempHistoryURL = tempDir.appendingPathComponent("history.json")

        defer {
            PreferencesManager.shared.isHistoryEnabled = prevEnabled
            StatisticsManager.shared.totalConversions = prevTotal
            StatisticsManager.shared.totalCharactersConverted = prevChars
            try? FileManager.default.removeItem(at: tempDir)
        }

        let manager = StatisticsManager(historyFileURL: tempHistoryURL)
        PreferencesManager.shared.isHistoryEnabled = true
        manager.recordConversion(original: "ghbdtn", converted: "привет")
        XCTAssertFalse(manager.history.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempHistoryURL.path))

        PreferencesManager.shared.isHistoryEnabled = false
        manager.reset()
        XCTAssertTrue(manager.history.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHistoryURL.path),
                       "history.json must be removed on reset even when history is disabled")
    }
}

/// Regression guard for the v1.3 "bare v" bug: the clipboard-fallback copy
/// step posted `virtualKey: 9` with empty flags — i.e. a bare `v` keystroke
/// (`kVK_ANSI_V = 0x09`) instead of Cmd+C (`kVK_ANSI_C = 0x08`). The typed
/// character replaced the user's selection and the conversion silently
/// aborted. Also: select-all posted `virtualKey: 7` — `kVK_ANSI_X`, a Cut,
/// not a Select All. These tests pin the synthetic-key mapping to HIToolbox
/// `Events.h` values so the codes can never silently drift again.
final class SyntheticKeyRegressionTests: XCTestCase {

    /// HIToolbox Events.h: kVK_ANSI_A = 0x00.
    func testSelectAllUsesANSIAWithCommand() {
        let key = TextService.SyntheticKey.selectAll
        XCTAssertEqual(key.virtualKey, 0x00,
                       "Select-all must be kVK_ANSI_A (0x00); 0x07 is kVK_ANSI_X — a Cut, not a Select All")
        XCTAssertEqual(key.flags, .maskCommand, "Select-all requires the Command modifier")
    }

    /// HIToolbox Events.h: kVK_ANSI_C = 0x08. The v1.3 bug posted 0x09 (V)
    /// with no flags → literal "v" typed into the focused field.
    func testCopyUsesANSICWithCommand() {
        let key = TextService.SyntheticKey.copy
        XCTAssertEqual(key.virtualKey, 0x08,
                       "Copy must be kVK_ANSI_C (0x08); 0x09 is kVK_ANSI_V — the 'bare v' regression")
        XCTAssertEqual(key.flags, .maskCommand, "Copy requires the Command modifier; empty flags typed a literal 'v'")
    }

    /// HIToolbox Events.h: kVK_ANSI_V = 0x09.
    func testPasteUsesANSIVWithCommand() {
        let key = TextService.SyntheticKey.paste
        XCTAssertEqual(key.virtualKey, 0x09, "Paste must be kVK_ANSI_V (0x09)")
        XCTAssertEqual(key.flags, .maskCommand, "Paste requires the Command modifier; without it a bare 'v' is typed")
    }

    /// The three shortcuts must map to three distinct physical keys —
    /// a collision would make one shortcut trigger another action.
    func testShortcutsAreDistinctKeys() {
        let codes = [
            TextService.SyntheticKey.selectAll.virtualKey,
            TextService.SyntheticKey.copy.virtualKey,
            TextService.SyntheticKey.paste.virtualKey,
        ]
        XCTAssertEqual(Set(codes).count, 3, "SelectAll/Copy/Paste must use distinct virtual key codes")
    }

    /// Regression guard for v1.4 double-paste: if a failed AX write already
    /// changed the field value or collapsed the selection, Cmd+V fallback must be skipped.
    func testAXMutationGuardPreventsDoublePaste() {
        XCTAssertTrue(TextService.axMutationAlreadyApplied(
            expectedSelection: "кароч",
            preValue: "кароч",
            postValue: "rfhjx",
            postSelected: ""
        ))
        XCTAssertTrue(TextService.axMutationAlreadyApplied(
            expectedSelection: "кароч",
            preValue: nil,
            postValue: nil,
            postSelected: ""
        ))
        XCTAssertFalse(TextService.axMutationAlreadyApplied(
            expectedSelection: "кароч",
            preValue: "кароч",
            postValue: "кароч",
            postSelected: "кароч"
        ))
        XCTAssertFalse(TextService.axMutationAlreadyApplied(
            expectedSelection: "кароч",
            preValue: nil,
            postValue: nil,
            postSelected: nil
        ))
    }

    // MARK: - v1.4.1 Log Regressions (#113, #117, #120) & Auto-Select Guards

    /// Log #120: Russian prefix (`keptB`) must reinforce A→B conversion (not flip the
    /// global vote to B→A), so trailing typo `flktt` → `адлее` converts while `pypl`
    /// (consonantal RU candidate «знзд») stays untouched.
    func testLog20RussianPrefixWithMistypedTailConvertsFlkttAndKeepsPypl() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        let input = "так вопрос а что мы делаем с версиями на хагинфейс и pypl gjrf jndtnm yf djghjcs gjnjv crf;e xnj ltkftv flktt"
        let output = LayoutMapper.shared.convert(input, smart: true, source: .hotkey)
        XCTAssertEqual(
            output,
            "так вопрос а что мы делаем с версиями на хагинфейс и pypl пока ответь на вопросы потом скажу что делаем адлее"
        )
    }

    /// Log #113: valid Russian words (`эмулирует`, `сканирует`, `дубли`, `тег`) and
    /// Markdown inline code / ALL-CAPS acronyms (`WRAM`, `OAM`, `SBP`, `KB`, `C++`,
    /// `Слой B`, `vs`) must never be corrupted in technical Russian documents.
    func testLog21TechnicalRussianDocumentPreservesCodeAndRussianWords() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        let input = "Нативное C++ ядро игнорирует `WRAM` (32 KB RAM) и `OAM`, не эмулирует DPCM, сканирует тег в Слой B (`ROL` vs `ROR`, 256 B, дубли `SBP`) и -v`."
        let output = LayoutMapper.shared.convert(input, smart: true, source: .hotkey)
        XCTAssertEqual(output, input)
    }

    /// Log #117: filenames (`README.md`, `SECURITY.md`, `CHANGELOG.md,`), CLI flags
    /// (`-D`, `cargo fmt`), units (`MiB`), acronyms (`RTX`, `AAD`, `DDP`), and `Phase C.`
    /// must remain intact even when a trailing mistyped Russian fragment is present.
    func testLog22FilenamesAcronymsAndUnitsSurviveAlongsideMistypedTail() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        let input = "Обновлены README.md, SECURITY.md и CHANGELOG.md, проверены RTX, AAD, DDP, 131.9 MiB, cargo fmt, -D warnings и Phase C. Теперь ghjljk;b"
        let output = LayoutMapper.shared.convert(input, smart: true, source: .hotkey)
        XCTAssertTrue(output.contains("README.md,"), "README.md corrupted: \(output)")
        XCTAssertTrue(output.contains("SECURITY.md"), "SECURITY.md corrupted: \(output)")
        XCTAssertTrue(output.contains("CHANGELOG.md,"), "CHANGELOG.md corrupted: \(output)")
        XCTAssertTrue(output.contains("RTX,"), "RTX corrupted: \(output)")
        XCTAssertTrue(output.contains("AAD,"), "AAD corrupted: \(output)")
        XCTAssertTrue(output.contains("DDP,"), "DDP corrupted: \(output)")
        XCTAssertTrue(output.contains("131.9 MiB,"), "MiB corrupted: \(output)")
        XCTAssertTrue(output.contains("cargo fmt,"), "cargo fmt corrupted: \(output)")
        XCTAssertTrue(output.contains("-D warnings"), "-D corrupted: \(output)")
        XCTAssertTrue(output.contains("Phase C."), "Phase C. corrupted: \(output)")
        XCTAssertTrue(output.hasSuffix("продолжи"), "mistyped tail not converted: \(output)")
    }

    /// Auto-select-all must never fire Cmd+A when text is already selected, in
    /// terminal emulators, or on read-only containers; and must prefer scoped AX
    /// selection on native editable text fields.
    func testAutoSelectDecisionGuards() {
        XCTAssertEqual(
            TextService.decideAutoSelectAction(
                hasExistingSelection: true,
                existingText: "ghbdtn",
                editability: .editable,
                bundleID: "com.apple.Notes",
                canUseScopedAXRange: true
            ),
            .skippedAlreadySelected(existingText: "ghbdtn")
        )

        if case .refused = TextService.decideAutoSelectAction(
            hasExistingSelection: false,
            existingText: nil,
            editability: .editable,
            bundleID: "com.apple.Terminal",
            canUseScopedAXRange: false
        ) {
            // Expected refusal in Terminal
        } else {
            XCTFail("Terminal apps must refuse synthetic Cmd+A auto-select")
        }

        if case .refused = TextService.decideAutoSelectAction(
            hasExistingSelection: false,
            existingText: nil,
            editability: .readOnly(reason: "role=AXStaticText"),
            bundleID: "com.example.Chat",
            canUseScopedAXRange: false
        ) {
            // Expected refusal on read-only container
        } else {
            XCTFail("Read-only AX elements must refuse auto-select")
        }

        XCTAssertEqual(
            TextService.decideAutoSelectAction(
                hasExistingSelection: false,
                existingText: nil,
                editability: .editable,
                bundleID: "com.apple.Notes",
                canUseScopedAXRange: true
            ),
            .selectedViaAXRange
        )
    }

    func testEditabilityClassificationAndRunawayAutoSelectGuard() {
        XCTAssertEqual(
            TextService.classifyEditability(
                role: "AXStaticText",
                isValueSettable: false,
                isSelectedTextSettable: false,
                isEditableAttr: nil,
                hasSelectedRange: false
            ),
            .readOnly(reason: "role=AXStaticText")
        )
        XCTAssertEqual(
            TextService.classifyEditability(
                role: "AXWebArea",
                isValueSettable: false,
                isSelectedTextSettable: false,
                isEditableAttr: false,
                hasSelectedRange: false
            ),
            .readOnly(reason: "role=AXWebArea_not_editable")
        )
        XCTAssertEqual(
            TextService.classifyEditability(
                role: "AXTextArea",
                isValueSettable: true,
                isSelectedTextSettable: true,
                isEditableAttr: true,
                hasSelectedRange: true
            ),
            .editable
        )

        XCTAssertFalse(TextService.isRunawayAutoSelection("обычное сообщение на 500 символов"))
        XCTAssertTrue(TextService.isRunawayAutoSelection(String(repeating: "a", count: 4_500)))
        XCTAssertTrue(TextService.isRunawayAutoSelection(Array(repeating: "line", count: 30).joined(separator: "\n")))
    }

    func testAppLoggerSanitizesURLsAndQuerySecrets() {
        let sanitized = AppLogger.sanitize("fetch https://api.example.com/v1?token=secret123&key=abc ok")
        XCTAssertFalse(sanitized.contains("secret123"))
        XCTAssertFalse(sanitized.contains("https://"))
        XCTAssertTrue(sanitized.contains("<url-redacted>"))
    }

    // MARK: - v1.4.2 Log Regressions, Layout Switch Side & Conversion Improvements

    /// Production conversion_log.jsonl failure: Russian phrase ending in
    /// mistyped 5-letter no-vowel word `nfrlt` («такде» <- «также») left unchanged.
    func testLog23MixedRussianSentenceTrailingTypoNfrltAndWhisper() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        let input = "не работает нихуя приложение я скачал виспер и один и другой протестил и пиздец чекни логи посмоти в чем проблема как будто вообще не реагирует nfrlt "
        let result = LayoutMapper.shared.convertDetailed(input, smart: true, source: .hotkey)
        XCTAssertTrue(result.changed)
        XCTAssertEqual(
            result.text,
            "не работает нихуя приложение я скачал виспер и один и другой протестил и пиздец чекни логи посмоти в чем проблема как будто вообще не реагирует такде "
        )
        XCTAssertEqual(result.targetLayoutSide, .secondary)
    }

    func testLog24ColloquialSlangAndSingleTypoRescue() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        XCTAssertEqual(LayoutMapper.shared.convert("nfrlt", smart: true, source: .hotkey), "такде")
        XCTAssertEqual(LayoutMapper.shared.convert("cjhzy", smart: true, source: .hotkey), "сорян")
        XCTAssertEqual(LayoutMapper.shared.convert("dbcgth", smart: true, source: .hotkey), "виспер")
        XCTAssertEqual(LayoutMapper.shared.convert("xtryb", smart: true, source: .hotkey), "чекни")
        XCTAssertEqual(LayoutMapper.shared.convert("rjhjx", smart: true, source: .hotkey), "короч")
        XCTAssertEqual(LayoutMapper.shared.convert("gjcvjnb", smart: true, source: .hotkey), "посмоти")
    }

    func testLog25TargetLayoutSideFollowsConvertedDirection() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        // Mixed 50/50 EN->RU must switch to secondary (Russian)
        let mixedEnToRu = LayoutMapper.shared.convertDetailed("Привет, ghbdtn!", smart: true, source: .hotkey)
        XCTAssertEqual(mixedEnToRu.text, "Привет, привет!")
        XCTAssertEqual(mixedEnToRu.targetLayoutSide, .secondary)

        // Russian prefix + mistyped EN tail must ALSO switch to secondary (Russian)
        let longRuPrefix = LayoutMapper.shared.convertDetailed("привет как дела ghj,ktvf", smart: true, source: .hotkey)
        XCTAssertEqual(longRuPrefix.text, "привет как дела проблема")
        XCTAssertEqual(longRuPrefix.targetLayoutSide, .secondary)

        // Reverse RU->EN in English/Russian mixed text must switch to primary (ABC)
        let ruToEn = LayoutMapper.shared.convertDetailed("hello руддщ", smart: true, source: .hotkey)
        XCTAssertEqual(ruToEn.text, "hello hello")
        XCTAssertEqual(ruToEn.targetLayoutSide, .primary)

        // Unchanged text must not switch
        let unchanged = LayoutMapper.shared.convertDetailed("привет мир", smart: true, source: .hotkey)
        XCTAssertFalse(unchanged.changed)
        XCTAssertNil(unchanged.targetLayoutSide)

        // Basic mode reports nil dominantSourceScript AND sets targetLayoutSide
        let basicEnToRu = LayoutMapper.shared.convertDetailed("ghbdtn", smart: false, source: .hotkey)
        XCTAssertNil(basicEnToRu.dominantSourceScript)
        XCTAssertEqual(basicEnToRu.targetLayoutSide, .secondary)
    }

    func testLog26TechProtocolsAndNamesUntouchedInRussianProse() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        let input = "Я проверил https json mcp git xcode github retyper whisper gemini в проекте"
        XCTAssertEqual(LayoutMapper.shared.convert(input, smart: true, source: .hotkey), input)
    }

    func testLog27BackslashAnsiYoAndProtectedEscapes() {
        // Explicit ANSI snapshot where '\' maps to 'ё'
        var aToB = LayoutMapper.shared.aToBMap
        var bToA = LayoutMapper.shared.bToAMap
        aToB["\\"] = "ё"
        bToA["ё"] = "\\"
        let snapshot = LayoutMapper.ConversionSnapshot(
            aToB: aToB,
            bToA: bToA,
            languageA: "en",
            languageB: "ru",
            smart: true,
            tieBreakAToB: true
        )

        XCTAssertEqual(LayoutMapper.convertDetailed("dc\\", using: snapshot).text, "всё")
        XCTAssertEqual(LayoutMapper.convertDetailed("C:\\Users\\name", using: snapshot).text, "C:\\Users\\name")
        XCTAssertEqual(LayoutMapper.convertDetailed("\\n", using: snapshot).text, "\\n")
        XCTAssertEqual(LayoutMapper.convertDetailed("true\\false", using: snapshot).text, "true\\false")
    }

    // MARK: - v1.4.3 Production Log Regressions & macOS 27.3 Guards

    /// Production conversion_log.jsonl #41: brand name «Hullyeah» next to mistyped
    /// Russian must never turn into «Ргдднуфр», while «nl)» in the same Russian
    /// parenthetical converts to «тд)» without affecting English/uppercase codes.
    func testLog28ProperNounsSurviveAdjacentConvertedRussian() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        let input = "пайплайн через Hullyeah (nfv pt,hf ctnrf b nl) и то там не"
        let output = LayoutMapper.shared.convert(input, smart: true, source: .hotkey)
        XCTAssertEqual(output, "пайплайн через Hullyeah (там зебра сетка и тд) и то там не")

        // Additional proper nouns next to mistyped Russian stay untouched.
        XCTAssertEqual(
            LayoutMapper.shared.convert("через Blender nfv pt,hf и Clipen nfv pt,hf", smart: true, source: .hotkey),
            "через Blender там зебра и Clipen там зебра"
        )

        // Standalone / English / uppercase 2-letter codes stay protected.
        XCTAssertEqual(LayoutMapper.shared.convert("nl", smart: true, source: .hotkey), "nl")
        XCTAssertEqual(LayoutMapper.shared.convert("run ng serve", smart: true, source: .hotkey), "run ng serve")
        XCTAssertEqual(LayoutMapper.shared.convert("доставка из NL в РФ", smart: true, source: .hotkey), "доставка из NL в РФ")
    }

    /// Production conversion_log.jsonl #38: «gk.c» → «плюс» must not be blocked
    /// by the `.c` file extension rule, while real source files stay protected.
    func testLog29SingleLetterFileExtensionCollisionPlusVsMainC() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        XCTAssertEqual(
            LayoutMapper.shared.convert("yf crjkmrj [dfnftn fcnhs 6 3 yf gk.c gjlgbcrt ", smart: true, source: .hotkey),
            "на сколько хватает астры 6 3 на плюс подписке "
        )
        XCTAssertEqual(LayoutMapper.shared.convert("Gk.c", smart: true, source: .hotkey), "Плюс")
        XCTAssertEqual(LayoutMapper.shared.convert("GK.C", smart: true, source: .hotkey), "ПЛЮС")

        let codeInput = "Поправь main.c, app.h, AppDelegate.m и README.md в проекте"
        XCTAssertEqual(LayoutMapper.shared.convert(codeInput, smart: true, source: .hotkey), codeInput)
    }

    /// Production conversion_log.jsonl #36: sentence-ending period/comma after a valid
    /// Russian word (`vj;yj.` → `можно.`) stays punctuation instead of becoming `ю`/`б`,
    /// while genuine `-ю` Russian endings (`dthcb.` → `версию`, `regk.` → `куплю`) still convert.
    func testLog30TrailingSentencePeriodPreservedOnValidWord() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        XCTAssertEqual(
            LayoutMapper.shared.convert("SpaceWare уже сделать gjkexftncz njulf vj;yj.", smart: true, source: .hotkey),
            "SpaceWare уже сделать получается тогда можно."
        )
        XCTAssertEqual(LayoutMapper.shared.convert("ghbdtn, cgfcb,j.", smart: true, source: .hotkey), "привет, спасибо.")

        // Genuine Cyrillic «ю» on `.` key must keep converting when the full word is valid.
        XCTAssertEqual(LayoutMapper.shared.convert("ltkf.", smart: true, source: .hotkey), "делаю")
        XCTAssertEqual(LayoutMapper.shared.convert("dthcb.", smart: true, source: .hotkey), "версию")
        XCTAssertEqual(LayoutMapper.shared.convert("ntreoe.", smart: true, source: .hotkey), "текущую")
        XCTAssertEqual(LayoutMapper.shared.convert("regk.", smart: true, source: .hotkey), "куплю")
        XCTAssertEqual(LayoutMapper.shared.convert(".pf.", smart: true, source: .hotkey), "юзаю")
    }

    /// Production conversion_log.jsonl #11, #26, #27, #28: «шейдеры» must not be split
    /// into «шей деры», and colloquial «оч» / «гпт» / «вайб» must convert cleanly.
    func testLog31ShadersNotSplitAndShortRussianSlangConverts() {
        LayoutMapper.shared.refreshAvailableLayouts()
        LayoutMapper.shared.buildBidirectionalMap(
            layoutAID: "com.apple.keylayout.ABC",
            layoutBID: "com.apple.keylayout.Russian"
        )
        PreferencesManager.shared.isSmartRecognitionEnabled = true
        SmartScorer.shared.resetHysteresis()

        XCTAssertEqual(
            LayoutMapper.shared.convert("yf 10 ghjwtynjd itqlths ntgktt yfv yflj dfq, rfr yf crhbyt ", smart: true, source: .hotkey),
            "на 10 процентов шейдеры теплее нам надо вайб как на скрине "
        )
        XCTAssertEqual(
            LayoutMapper.shared.convert("yt yflj ytjnrfnsdfqcz 'rcgthbvtynbhetv ghzvj ctqxfc ltkftv njkmrj itqlths", smart: true, source: .hotkey),
            "не надо неоткатывайся экспериментируем прямо сейчас делаем только шейдеры"
        )
        XCTAssertEqual(
            LayoutMapper.shared.convert("vyt yt jx yhfdbncz", smart: true, source: .hotkey),
            "мне не оч нравится"
        )
        XCTAssertEqual(
            LayoutMapper.shared.convert("nfr ye cvjnhb xnj vyt ugn bvtl;", smart: true, source: .hotkey),
            "так ну смотри что мне гпт имедж"
        )
    }

    /// Empty AXSelectedText strings (Firefox AXComboBox timing quirk) must be treated
    /// as unreadable so TextService falls back to clipboard capture.
    func testUsableAXSelectedTextRejectsEmptyStrings() {
        XCTAssertNil(TextService.usableAXSelectedText(nil))
        XCTAssertNil(TextService.usableAXSelectedText(""))
        XCTAssertEqual(TextService.usableAXSelectedText("ghbdtn"), "ghbdtn")
        XCTAssertFalse(PermissionsManager.permissionSectionTitle.isEmpty)
    }

    // MARK: - v1.4.4 Idle CPU Loop & Status Bar Appearance Regressions

    func testStatusIconStateResolution() {
        XCTAssertEqual(StatusIconState.resolve(isEnabled: true, isAccessibilityGranted: true), .active)
        XCTAssertEqual(StatusIconState.resolve(isEnabled: true, isAccessibilityGranted: false), .missingPermissions)
        XCTAssertEqual(StatusIconState.resolve(isEnabled: false, isAccessibilityGranted: true), .paused)
        XCTAssertEqual(StatusIconState.resolve(isEnabled: false, isAccessibilityGranted: false), .paused)

        XCTAssertEqual(StatusIconState.active.toolTip, "ReTypeR: Работает")
        XCTAssertEqual(StatusIconState.missingPermissions.toolTip, "ReTypeR: Требуются разрешения")
        XCTAssertEqual(StatusIconState.paused.toolTip, "ReTypeR: На паузе")
    }

    /// The single status-bar NSImage must resolve light/dark keyboard glyph contrast
    /// dynamically from `NSAppearance.currentDrawing()` without KVO-observing
    /// `button.effectiveAppearance` (which caused a 60–100% CPU replicant snapshot loop).
    @MainActor
    func testDynamicStatusIconAdaptsToCurrentDrawingAppearance() throws {
        let image = AppDelegate.makeStatusIconImage(for: .active)

        func averageGlyphLuminance(for appearanceName: NSAppearance.Name) throws -> Double {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 56,
                pixelsHigh: 36,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            rep.size = NSSize(width: 28, height: 18)
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            appearance.performAsCurrentDrawingAppearance {
                image.draw(in: NSRect(x: 0, y: 0, width: 28, height: 18))
            }
            NSGraphicsContext.restoreGraphicsState()

            var lumaSum = 0.0
            var opaqueCount = 0
            // Sample the keyboard glyph zone (left side, excluding the status dot on the right).
            for y in 0..<36 {
                for x in 0..<38 {
                    if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.5 {
                        lumaSum += 0.299 * color.redComponent + 0.587 * color.greenComponent + 0.114 * color.blueComponent
                        opaqueCount += 1
                    }
                }
            }
            XCTAssertGreaterThan(opaqueCount, 50, "Expected keyboard glyph pixels to render")
            return lumaSum / Double(opaqueCount)
        }

        let darkBarLuma = try averageGlyphLuminance(for: .darkAqua)
        let lightBarLuma = try averageGlyphLuminance(for: .aqua)
        let darkBarLumaAgain = try averageGlyphLuminance(for: .darkAqua)

        XCTAssertGreaterThan(darkBarLuma, 0.85, "Dark menu bar should render a bright white keyboard glyph")
        XCTAssertLessThan(lightBarLuma, 0.25, "Light menu bar should render a dark keyboard glyph")
        XCTAssertGreaterThan(darkBarLumaAgain, 0.85, "Switching back to dark appearance must retain white glyph")
    }

    /// Repeated permission checks with unchanged OS state must not emit spurious
    /// `ObservableObject.objectWillChange` notifications.
    func testPermissionsManagerDeduplicatesUnchangedChecks() {
        let manager = PermissionsManager.shared
        manager.checkAccessibility()

        var changeCount = 0
        let cancellable = manager.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        manager.checkPasteboardAccess()
        manager.checkAccessibility()

        XCTAssertEqual(changeCount, 0)
    }

    // MARK: - v1.4.5 Menu-Bar Popover Double-Toggle Regression

    /// Clicking the menu-bar icon while the transient popover is open causes AppKit's
    /// `.transient` monitor (or global monitor) to dismiss the popover right before
    /// `statusItemClicked` runs for that same click. `PopoverToggleGuard` must suppress
    /// reopening for the same click eventNumber (even across long holds) while allowing
    /// an immediate subsequent click to reopen with zero artificial cooldown.
    func testPopoverToggleGuardSuppressesSameClickReopen() {
        var guardState = PopoverToggleGuard()

        // First click when popover has never been dismissed -> open.
        XCTAssertTrue(guardState.shouldOpenOnStatusClick(eventNumber: 100, at: 10.0))

        // Second click (eventNumber 101): transient dismissal runs first, then button action.
        guardState.recordDismissal(eventNumber: 101, at: 12.0)
        XCTAssertFalse(
            guardState.shouldOpenOnStatusClick(eventNumber: 101, at: 12.002),
            "Same click event that dismissed the popover must not reopen it"
        )

        // Third click (eventNumber 102) immediately afterwards -> must reopen right away.
        XCTAssertTrue(
            guardState.shouldOpenOnStatusClick(eventNumber: 102, at: 12.080),
            "A distinct subsequent click must reopen the popover without delay"
        )

        // Even if the dismissal wasn't consumed by statusItemClicked (e.g. direct close),
        // a different eventNumber opens immediately.
        guardState.recordDismissal(eventNumber: 103, at: 15.0)
        XCTAssertTrue(guardState.shouldOpenOnStatusClick(eventNumber: 104, at: 15.050))

        // Long press with the same eventNumber (held > fallback window) is still suppressed.
        guardState.recordDismissal(eventNumber: 105, at: 20.0)
        XCTAssertFalse(guardState.shouldOpenOnStatusClick(eventNumber: 105, at: 20.800))
    }

    /// When a dismissal arrives without a mouse eventNumber (e.g. nil / non-mouse event),
    /// the short fallback suppression window prevents an immediate reopen, while clicks
    /// after the window open normally — and a nil-event notification never overwrites a
    /// concrete mouse eventNumber recorded in the same burst.
    func testPopoverToggleGuardFallbackWindowAndPreservation() {
        var guardState = PopoverToggleGuard()

        guardState.recordDismissal(eventNumber: nil, at: 30.0)
        XCTAssertFalse(guardState.shouldOpenOnStatusClick(eventNumber: 200, at: 30.050))
        // After the click is suppressed and consumed, the very next click reopens cleanly.
        XCTAssertTrue(guardState.shouldOpenOnStatusClick(eventNumber: 201, at: 30.120))

        // A dismissal with nil eventNumber after the fallback window elapses allows opening.
        guardState.recordDismissal(eventNumber: nil, at: 40.0)
        XCTAssertTrue(guardState.shouldOpenOnStatusClick(eventNumber: 202, at: 40.300))

        // A secondary resign-active notification (nil eventNumber) right after a mouse
        // dismissal must keep the concrete eventNumber so a distinct next click opens immediately.
        guardState.recordDismissal(eventNumber: 300, at: 50.0)
        guardState.recordDismissal(eventNumber: nil, at: 50.010)
        XCTAssertEqual(guardState.lastDismissal?.eventNumber, 300)
        XCTAssertTrue(guardState.shouldOpenOnStatusClick(eventNumber: 301, at: 50.080))
    }
}
