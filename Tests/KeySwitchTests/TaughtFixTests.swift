import Carbon
import XCTest
import CoreGraphics
@testable import KeySwitch

/// Right ⌥ fixes are remembered: the same word is fixed by itself the next time.
final class TaughtFixTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeEngine(store: UserStore, settings: Settings = .shared,
                            eventSink: @escaping (CGEvent) -> Void = { _ in }) throws -> (SwitchEngine, DispatchQueue) {
        let queue = DispatchQueue(label: "test.taught.\(UUID().uuidString)")
        let typer = Typer(queue: queue, eventSink: eventSink)
        let engine = SwitchEngine(layouts: KeyboardLayouts(), store: store, typer: typer, settings: settings,
                                  frontmostPID: { 123 })
        engine.classifier = try Classifier.load(dictionaryDir: root.appendingPathComponent("Resources/Dictionaries"),
                                                userDir: nil, learned: [:])
        return (engine, queue)
    }

    private func fix(_ word: String, _ lang: Lang, _ result: String, _ resultLang: Lang) -> TaughtFix {
        TaughtFix(word: word, lang: lang, result: result, resultLang: resultLang, modified: Date())
    }

    // MARK: - Matching

    func testLayoutFixKeepsPunctuationAndTypedCapitals() {
        let fixes = [fix("ghbdtn", .en, "привет", .ru)].reduce(into: [String: TaughtFix]()) { $0[$1.id] = $1 }
        let readings = ["Ghbdtn,": "Привет,", "ghbdtn": "привет"]
        for (typed, expected) in readings {
            let flipped: [Character] = Array(expected)
            let r = TaughtFixes.replacement(for: typed, lang: .en, lookup: { fixes[$0] },
                                            flip: { range, _ in String(flipped[range]) })
            XCTAssertEqual(r?.text, expected, typed)
            XCTAssertEqual(r?.isLayoutFlip, true)
        }
        XCTAssertNil(TaughtFixes.replacement(for: "ghbdtn", lang: .ru, lookup: { fixes[$0] }, flip: { _, _ in nil }),
                     "A fix belongs to the layout the word was typed in")
        XCTAssertNil(TaughtFixes.replacement(for: "ghbdtns", lang: .en, lookup: { fixes[$0] }, flip: { _, _ in nil }),
                     "Only the exact word, never a longer one")
    }

    func testPunctuationKeysThatAreLettersStayPartOfTheWord() {
        let fixes = [fix("k.,k.", .en, "люблю", .ru)].reduce(into: [String: TaughtFix]()) { $0[$1.id] = $1 }
        let r = TaughtFixes.replacement(for: "k.,k.", lang: .en, lookup: { fixes[$0] },
                                        flip: { range, _ in String(Array("люблю")[range]) })
        XCTAssertEqual(r?.text, "люблю")
    }

    func testSpellingFixFollowsTheTypedCase() {
        let fixes = [fix("превет", .ru, "привет", .ru)].reduce(into: [String: TaughtFix]()) { $0[$1.id] = $1 }
        for (typed, expected) in ["превет": "привет", "Превет.": "Привет.", "ПРЕВЕТ": "ПРИВЕТ"] {
            let r = TaughtFixes.replacement(for: typed, lang: .ru, lookup: { fixes[$0] }, flip: { _, _ in nil })
            XCTAssertEqual(r?.text, expected, typed)
            XCTAssertEqual(r?.isLayoutFlip, false)
        }
        XCTAssertNil(TaughtFixes.replacement(for: "пРеВеТ", lang: .ru, lookup: { fixes[$0] }, flip: { _, _ in nil }))
    }

    // MARK: - Storage

    func testTaughtFixesSurviveRelaunchAndCanBeForgotten() {
        let directory = makeDirectory()
        let store = UserStore(directory: directory, bundledRulesURL: nil)
        store.addTaughtFix(fix("Ghbdtn", .en, "привет", .ru))
        store.flushPendingWrites()
        let reopened = UserStore(directory: directory, bundledRulesURL: nil)
        XCTAssertEqual(reopened.taughtFix("ghbdtn", lang: .en)?.result, "привет")
        reopened.removeTaughtFix("GHBDTN", lang: .en)
        reopened.flushPendingWrites()
        XCTAssertNil(UserStore(directory: directory, bundledRulesURL: nil).taughtFix("ghbdtn", lang: .en))
    }

    func testOlderFilesWithoutTaughtFixesStillLoad() throws {
        let directory = makeDirectory()
        let legacy = #"{"learned":{"ru":["созвон"]},"pinned":[],"rules":[],"localFormat":"referenceDate-v1"}"#
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("learned.json"))
        let store = UserStore(directory: directory, bundledRulesURL: nil)
        XCTAssertNil(store.saveError)
        XCTAssertEqual(store.learned[.ru], ["созвон"])
        XCTAssertTrue(store.taughtFixes.isEmpty)
    }

    // MARK: - Teaching

    func testManualLayoutFixIsRememberedAndAnAccidentalFlipIsNot() throws {
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        let (engine, _) = try makeEngine(store: store)
        XCTAssertTrue(engine.teach(typed: "ghbdtn,", lang: .en, result: "привет,", resultLang: .ru))
        XCTAssertEqual(store.taughtFix("ghbdtn", lang: .en)?.result, "привет", "Edge punctuation is not part of the word")

        // Tapping on a real word by accident must not teach its gibberish reading.
        XCTAssertFalse(engine.teach(typed: "привет", lang: .ru, result: "ghbdtn", resultLang: .en))
        // ...but switching it back forgets the earlier fix.
        XCTAssertNil(store.taughtFix("ghbdtn", lang: .en))
    }

    func testTeachingReplacesAnEarlierUndoException() throws {
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        let (engine, _) = try makeEngine(store: store)
        store.addRule("ghbdtn", lang: .en, kind: .layout, source: .undo)
        XCTAssertTrue(store.rules.blocks("ghbdtn", lang: .en, kind: .layout))
        XCTAssertTrue(engine.teach(typed: "ghbdtn", lang: .en, result: "привет", resultLang: .ru))
        XCTAssertFalse(store.rules.blocks("ghbdtn", lang: .en, kind: .layout), "Your latest decision wins")
    }

    func testRevertingAFixForgetsIt() throws {
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        let (engine, _) = try makeEngine(store: store)
        XCTAssertTrue(engine.teach(typed: "ghbdtn", lang: .en, result: "привет", resultLang: .ru))
        let record = CorrectionRecord(replacement: "привет", original: "ghbdtn", lang: .en, originalWord: "ghbdtn",
                                      kind: .layout, automatic: true, date: Date())
        engine.remember(record, source: .undo)
        XCTAssertNil(store.taughtFix("ghbdtn", lang: .en))
        XCTAssertTrue(store.rules.blocks("ghbdtn", lang: .en, kind: .layout))
    }

    /// The whole loop on the keyboard: the word is fixed by itself after it was taught once.
    func testTaughtWordIsFixedAutomaticallyAfterSpace() throws {
        let layouts = KeyboardLayouts()
        let source = layouts.current()
        let language = try XCTUnwrap(source.lang)
        let typedWord = language == .en ? "kswtyped" : "ксвнабор"
        let taughtWord = language == .en ? "keyswitch" : "переключатель"
        let codes = try typedWord.map { letter in
            try XCTUnwrap((UInt16(0)...50).first {
                layouts.character(Stroke(keyCode: $0, shift: false, caps: false), layout: source.layout) == String(letter)
            })
        }
        let suite = "test.taught.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        // The runner may have one layout only: let the word be checked at all through the
        // spelling switch. The word is unknown to the typo corrector, so the fix is the taught one.
        settings.autoEnabled = false
        settings.spellEnabled = true

        var typed = ""
        var backspaces = 0
        let done = expectation(description: "taught replacement typed")
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        let (engine, queue) = try makeEngine(store: store, settings: settings, eventSink: { event in
            guard event.type == .keyDown else { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 51 { backspaces += 1; return }
            if code == 49 { done.fulfill(); return }
            var units = [UniChar](repeating: 0, count: 32)
            var length = 0
            event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
            typed += String(decoding: units.prefix(length), as: UTF16.self)
        })
        XCTAssertTrue(engine.teach(typed: typedWord, lang: language, result: taughtWord, resultLang: language))

        queue.suspend()
        for code in codes {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            XCTAssertNotNil(engine.handle(type: .keyDown, event: event), "Letters pass through")
        }
        let space = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true)!
        XCTAssertNil(engine.handle(type: .keyDown, event: space), "Space is held until the word is fixed")
        queue.resume()
        wait(for: [done], timeout: 3)

        let common = zip(typedWord, taughtWord).prefix { $0.0 == $0.1 }.count
        XCTAssertEqual(backspaces, typedWord.count - common)
        XCTAssertEqual(typed, String(taughtWord.dropFirst(common)))
        XCTAssertEqual(engine.recentCorrection(producing: taughtWord)?.original, typedWord)
    }

    private func sources() throws -> (en: KeyboardLayouts.Source, ru: KeyboardLayouts.Source) {
        let properties = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String]
        let refs = TISCreateInputSourceList(properties as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource] ?? []
        let supportedIDs: Set<String> = ["com.apple.keylayout.US", "com.apple.keylayout.ABC", "com.apple.keylayout.Russian"]
        let list = refs.compactMap { ref -> KeyboardLayouts.Source? in
            guard let ptr = TISGetInputSourceProperty(ref, kTISPropertyInputSourceID),
                  let id = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? String,
                  supportedIDs.contains(id) else { return nil }
            return KeyboardLayouts.makeSource(ref)
        }
        return (
            try XCTUnwrap(list.first { ["com.apple.keylayout.US", "com.apple.keylayout.ABC"].contains($0.id) && $0.layout != nil }),
            try XCTUnwrap(list.first { $0.id == "com.apple.keylayout.Russian" && $0.layout != nil })
        )
    }

    private func key(_ code: UInt16, text: String = "") -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        let units = Array(text.utf16)
        units.withUnsafeBufferPointer {
            event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
        }
        return event
    }

    private func passes(_ event: CGEvent, through engine: SwitchEngine) -> Bool {
        engine.handle(type: .keyDown, event: event) != nil
    }

    func testEndOfWordRightOptionWithoutSpaceStillTeachesAndDoubleTapCancels() throws {
        let (en, ru) = try sources()
        var current = en
        let layouts = KeyboardLayouts(sources: [.en: en, .ru: ru], readSource: { current }, requestSource: { _ in
            current = current.id == en.id ? ru : en
            return noErr
        })
        let suite = "test.taught.endword.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        let typer = Typer(queue: DispatchQueue(label: "test.taught.endword"), eventSink: { _ in })
        let engine = SwitchEngine(layouts: layouts, store: store, typer: typer, settings: settings, frontmostPID: { 123 })
        engine.classifier = try Classifier.load(dictionaryDir: root.appendingPathComponent("Resources/Dictionaries"),
                                                userDir: nil, learned: [:])

        // Type "ghbdtn" -> tap Right Option -> click mouse (no Space!).
        for code: UInt16 in [5, 4, 11, 2, 17, 45] {
            XCTAssertTrue(passes(key(code), through: engine))
        }
        engine.manualFix()
        let settled = expectation(description: "manual flip finished")
        engine.afterTyping { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
        let clickResult1 = engine.handle(type: .leftMouseDown, event: click)
        XCTAssertNotNil(clickResult1)
        XCTAssertEqual(store.taughtFix("ghbdtn", lang: .en)?.result, "привет")

        // Double Right Option flips back and must NOT teach.
        current = en
        store.removeTaughtFix("ghbdtn", lang: .en)
        for code: UInt16 in [5, 4, 11, 2, 17, 45] {
            XCTAssertTrue(passes(key(code), through: engine))
        }
        engine.manualFix()
        let firstFlip = expectation(description: "first flip")
        engine.afterTyping { firstFlip.fulfill() }
        wait(for: [firstFlip], timeout: 2)
        engine.manualFix()
        let secondFlip = expectation(description: "second flip")
        engine.afterTyping { secondFlip.fulfill() }
        wait(for: [secondFlip], timeout: 2)
        let clickResult2 = engine.handle(type: .leftMouseDown, event: click)
        XCTAssertNotNil(clickResult2)
        XCTAssertNil(store.taughtFix("ghbdtn", lang: .en))
    }

    func testTeachingPunctuatedAndNonDictWordsAndRuleOverrides() throws {
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        let (engine, _) = try makeEngine(store: store)

        XCTAssertTrue(engine.teach(typed: ",fub", lang: .en, result: "баги", resultLang: .ru))
        XCTAssertEqual(store.taughtFix(",fub", lang: .en)?.result, "баги")
        XCTAssertTrue(engine.teach(typed: "[jnabrc", lang: .en, result: "хотфикс", resultLang: .ru))
        XCTAssertEqual(store.taughtFix("[jnabrc", lang: .en)?.result, "хотфикс")

        // Adding a blanket rule overrides taught fix; typing with settings disabled respects flags.
        let (en, ru) = try sources()
        let suite = "test.taught.rules.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.autoEnabled = false
        settings.spellEnabled = false
        let layouts = KeyboardLayouts(sources: [.en: en, .ru: ru], readSource: { en })
        let e2 = SwitchEngine(layouts: layouts, store: store, typer: Typer(eventSink: { _ in }),
                              settings: settings, frontmostPID: { 123 })
        e2.classifier = try Classifier.load(dictionaryDir: root.appendingPathComponent("Resources/Dictionaries"),
                                            userDir: nil, learned: [:])
        XCTAssertTrue(e2.teach(typed: "ghbdtn", lang: .en, result: "привет", resultLang: .ru))
        XCTAssertTrue(e2.teach(typed: "превет", lang: .ru, result: "привет", resultLang: .ru))
        // autoEnabled = false blocks taught layout flip.
        for code: UInt16 in [5, 4, 11, 2, 17, 45] {
            XCTAssertTrue(passes(key(code), through: e2))
        }
        XCTAssertTrue(passes(key(49), through: e2))

        // autoEnabled = true, spellEnabled = false still runs taught typo fix unless blocked by store.rules.
        settings.autoEnabled = true
        let ruLayouts = KeyboardLayouts(sources: [.en: en, .ru: ru], readSource: { ru })
        let e3 = SwitchEngine(layouts: ruLayouts, store: store, typer: Typer(eventSink: { _ in }),
                              settings: settings, frontmostPID: { 123 })
        e3.classifier = e2.classifier
        let ruCodes = try "превет".map { letter in
            try XCTUnwrap((UInt16(0)...50).first {
                ruLayouts.character(Stroke(keyCode: $0, shift: false, caps: false), layout: ru.layout) == String(letter)
            })
        }
        for code in ruCodes {
            XCTAssertTrue(passes(key(code), through: e3))
        }
        XCTAssertFalse(passes(key(49), through: e3))
        let done = expectation(description: "taught typo fixed")
        e3.afterTyping { done.fulfill() }
        wait(for: [done], timeout: 2)

        store.addRule("превет", lang: .ru, kind: .spell)
        for code in ruCodes {
            XCTAssertTrue(passes(key(code), through: e3))
        }
        XCTAssertTrue(passes(key(49), through: e3),
                      "Explicit rule must block even a taught fix")
    }

    func testEndOfWordRightOptionFixesTypoAndTeachesItForNextSpace() throws {
        let (en, ru) = try sources()
        let suite = "test.taught.typo.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.autoEnabled = true
        settings.spellEnabled = false
        let layouts = KeyboardLayouts(sources: [.en: en, .ru: ru], readSource: { ru })
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        var typed = ""
        let typer = Typer(queue: DispatchQueue(label: "test.taught.typo"), eventSink: { event in
            guard event.type == .keyDown else { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 51 || code == 49 { return }
            var units = [UniChar](repeating: 0, count: 16)
            var length = 0
            event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
            typed += String(decoding: units.prefix(length), as: UTF16.self)
        })
        let engine = SwitchEngine(layouts: layouts, store: store, typer: typer, settings: settings, frontmostPID: { 123 })
        engine.classifier = try Classifier.load(dictionaryDir: root.appendingPathComponent("Resources/Dictionaries"),
                                                userDir: nil, learned: [:])
        let ruCodes = try "превет".map { letter in
            try XCTUnwrap((UInt16(0)...50).first {
                layouts.character(Stroke(keyCode: $0, shift: false, caps: false), layout: ru.layout) == String(letter)
            })
        }
        for code in ruCodes {
            XCTAssertTrue(passes(key(code), through: engine))
        }
        engine.manualFix()
        let first = expectation(description: "end-of-word typo fixed")
        engine.afterTyping { first.fulfill() }
        wait(for: [first], timeout: 2)
        XCTAssertEqual(typed, "ивет")
        XCTAssertEqual(store.taughtFix("превет", lang: .ru)?.result, "привет")

        typed = ""
        for code in ruCodes {
            XCTAssertTrue(passes(key(code), through: engine))
        }
        XCTAssertFalse(passes(key(49), through: engine))
        let second = expectation(description: "taught typo auto-fixes on space")
        engine.afterTyping { second.fulfill() }
        wait(for: [second], timeout: 2)
        XCTAssertEqual(typed, "ивет")
    }

    func testAfterSpaceRightOptionFixesTypoAndForceUserChoiceTeachesBrandWords() throws {
        let (en, ru) = try sources()
        let suite = "test.taught.afterspace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.autoEnabled = true
        settings.spellEnabled = false
        let layouts = KeyboardLayouts(sources: [.en: en, .ru: ru], readSource: { ru })
        let store = UserStore(directory: makeDirectory(), bundledRulesURL: nil)
        var typed = ""
        let typer = Typer(queue: DispatchQueue(label: "test.taught.afterspace"), eventSink: { event in
            guard event.type == .keyDown else { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 51 || code == 49 { return }
            var units = [UniChar](repeating: 0, count: 16)
            var length = 0
            event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
            typed += String(decoding: units.prefix(length), as: UTF16.self)
        })
        let engine = SwitchEngine(layouts: layouts, store: store, typer: typer, settings: settings, frontmostPID: { 123 })
        engine.classifier = try Classifier.load(dictionaryDir: root.appendingPathComponent("Resources/Dictionaries"),
                                                userDir: nil, learned: [:])
        let ruCodes = try "превет".map { letter in
            try XCTUnwrap((UInt16(0)...50).first {
                layouts.character(Stroke(keyCode: $0, shift: false, caps: false), layout: ru.layout) == String(letter)
            })
        }
        for code in ruCodes { XCTAssertTrue(passes(key(code), through: engine)) }
        XCTAssertTrue(passes(key(49), through: engine))
        engine.manualFix()
        let done = expectation(description: "after-space typo fixed")
        engine.afterTyping { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(typed, "ивет")
        XCTAssertEqual(store.taughtFix("превет", lang: .ru)?.result, "привет")

        XCTAssertTrue(engine.teach(typed: "маптше", lang: .ru, result: "vfgnit", resultLang: .en, forceUserChoice: true))
        XCTAssertEqual(store.taughtFix("маптше", lang: .ru)?.result, "vfgnit")
        XCTAssertFalse(engine.teach(typed: "привет", lang: .ru, result: "ghbdtn", resultLang: .en, forceUserChoice: true))
    }
}
