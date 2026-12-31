import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Qipli

final class LayoutCorrectionModelTests: XCTestCase {
    private func source(_ id: String, _ entries: [(UInt16, UInt8, String)]) -> CorrectionSource {
        CorrectionSource(id: id, name: id, isCurrent: false, keyMap: Dictionary(
            uniqueKeysWithValues: entries.map {
                (CorrectionPhysicalKey(keyCode: $0.0, level: $0.1), $0.2)
            }
        ))
    }

    func testPhysicalBufferBoundExpiryAndInvalidation() {
        let ledger = CorrectionInputLedger(), key = CorrectionPhysicalKey(keyCode: 0, level: 1)
        let now = DispatchTime.now().uptimeNanoseconds
        func keyDown(_ time: UInt64 = now) {
            ledger.noteKeyDown(timestamp: time, sourceID: "A", targetPID: 42,
                expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
        }
        keyDown()
        XCTAssertEqual(ledger.recentKeys(now: now), [key])
        XCTAssertTrue(ledger.recentKeys(now: now + CorrectionInputLedger.wordLifetimeNanoseconds).isEmpty)
        ledger.reset()
        for _ in 0..<256 { keyDown() }
        XCTAssertEqual(ledger.recentKeys(now: now).count, 256)
        keyDown()
        XCTAssertTrue(ledger.recentKeys(now: now).isEmpty)
        XCTAssertTrue(ledger.isBlocked())
        ledger.reset(); keyDown(); ledger.invalidate()
        XCTAssertTrue(ledger.recentKeys(now: now).isEmpty)
        ledger.reset(); keyDown(); ledger.markCompositionUncertain()
        XCTAssertTrue(ledger.recentKeys(now: now).isEmpty)
        ledger.reset(); keyDown(); ledger.setActiveSourceID("B")
        XCTAssertTrue(ledger.recentKeys(now: now).isEmpty)
    }

    func testBufferKeepsOnlyLastWordAndIgnoresSyntheticInput() {
        let ledger = CorrectionInputLedger(), first = CorrectionPhysicalKey(keyCode: 0, level: 0)
        let second = CorrectionPhysicalKey(keyCode: 1, level: 0)
        let now = DispatchTime.now().uptimeNanoseconds
        for (key, space, external) in [(first, false, true), (first, true, true), (second, false, true), (first, false, false)] {
            ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42,
                expectedUTF16Units: 1, isSpace: space, isExternal: external, physicalKey: key)
        }
        XCTAssertEqual(ledger.recentKeys(now: now), [second])
        ledger.resetWordMetadata()
        XCTAssertTrue(ledger.recentKeys(now: now).isEmpty)
    }

    func testLedgerRecordsOnlyEventClassThatDiscardedBufferedWord() {
        let ledger = CorrectionInputLedger(), key = CorrectionPhysicalKey(keyCode: 0, level: 0)
        let now = DispatchTime.now().uptimeNanoseconds
        func type() {
            ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42,
                expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
        }
        XCTAssertNil(ledger.lastWordLoss())
        type(); ledger.resetWordMetadata(reason: .mouseDown)
        XCTAssertEqual(ledger.lastWordLoss()?.reason, .mouseDown)
        // A reset with nothing buffered keeps the cause of the actual loss.
        ledger.reset(reason: .correctionFinished)
        XCTAssertEqual(ledger.lastWordLoss()?.reason, .mouseDown)
        type()
        ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42, expectedUTF16Units: nil,
            isSpace: false, isExternal: true, nonTextReason: .deleteKey)
        XCTAssertEqual(ledger.lastWordLoss()?.reason, .deleteKey)
        ledger.resetWordMetadata(reason: .nonTextKey) // adapter follow-up; nothing buffered, cause kept
        XCTAssertEqual(ledger.lastWordLoss()?.reason, .deleteKey)
        type()
        ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 43, expectedUTF16Units: 1,
            isSpace: false, isExternal: true, physicalKey: key)
        XCTAssertEqual(ledger.lastWordLoss()?.reason, .targetChanged)
        ledger.reset(); type(); ledger.setActiveSourceID("B")
        XCTAssertEqual(ledger.lastWordLoss()?.reason, .sourceChanged)
        // A new word supersedes the older cause, so expiry is not misattributed.
        ledger.reset(); type()
        XCTAssertNil(ledger.lastWordLoss())

        XCTAssertEqual(CGEventTapAdapter.wordResetReason(keyCode: Int64(kVK_Delete)), .deleteKey)
        XCTAssertEqual(CGEventTapAdapter.wordResetReason(keyCode: Int64(kVK_LeftArrow)), .navigationKey)
        XCTAssertEqual(CGEventTapAdapter.wordResetReason(keyCode: Int64(kVK_F5)), .nonTextKey)
    }

    func testBackspaceAfterExpiryCountsOnlyTheNewWord() {
        for readExpiredWord in [false, true] {
            let ledger = CorrectionInputLedger()
            let key = CorrectionPhysicalKey(keyCode: 0, level: 0)
            func type(at time: UInt64) {
                ledger.noteKeyDown(timestamp: time, sourceID: "A", targetPID: 42,
                    expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
            }
            type(at: 1)
            let next = 1 + CorrectionInputLedger.wordLifetimeNanoseconds
            if readExpiredWord { XCTAssertTrue(ledger.recentKeys(now: next).isEmpty) }
            type(at: next)
            type(at: next + 1)
            XCTAssertTrue(ledger.deleteBackward(timestamp: next + 2, sourceID: "A", targetPID: 42))
            XCTAssertEqual(ledger.recentKeys(now: next + 3), [key])
            XCTAssertEqual(ledger.snapshot().wordUTF16Units, 1)
        }
    }

    func testBackspaceRemovesOneTypedUnitAndKeepsTheWord() {
        let ledger = CorrectionInputLedger()
        let keys = (0..<3).map { CorrectionPhysicalKey(keyCode: UInt16($0), level: 0) }
        let now = DispatchTime.now().uptimeNanoseconds
        func type(_ key: CorrectionPhysicalKey?, at time: UInt64? = nil) {
            ledger.noteKeyDown(timestamp: time ?? now, sourceID: "A", targetPID: 42,
                expectedUTF16Units: 1, isSpace: key == nil, isExternal: true, physicalKey: key)
        }
        func back(_ source: String = "A", pid: pid_t = 42, at time: UInt64? = nil) -> Bool {
            ledger.deleteBackward(timestamp: time ?? now, sourceID: source, targetPID: pid)
        }
        keys.forEach { type($0) }; type(nil)
        let generation = ledger.snapshot().inputGeneration
        XCTAssertTrue(back()) // the trailing space goes first
        XCTAssertEqual(ledger.snapshot().trailingSpaces, 0)
        XCTAssertEqual(ledger.recentKeys(now: now), keys)
        XCTAssertGreaterThan(ledger.snapshot().inputGeneration, generation)
        XCTAssertTrue(back())
        XCTAssertEqual(ledger.recentKeys(now: now), Array(keys.prefix(2)))
        XCTAssertNil(ledger.lastWordLoss())
        type(keys[0]) // retyping continues the same word
        XCTAssertEqual(ledger.recentKeys(now: now), [keys[0], keys[1], keys[0]])
        XCTAssertFalse(back("B")); XCTAssertFalse(back(pid: 43))
        XCTAssertFalse(back(at: now + CorrectionInputLedger.wordLifetimeNanoseconds))
        XCTAssertTrue(back()); XCTAssertTrue(back())
        // Deleting the whole word is a loss: text further left was never observed.
        XCTAssertFalse(back())
        ledger.reset(); XCTAssertFalse(back())
        type(keys[0]); type(keys[1]); ledger.markCompositionUncertain(); XCTAssertFalse(back())
    }

    @MainActor
    func testEventTapTrimsBackspaceAndLogsCancelledOptionGestures() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QipliGestureTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: LocalDiagnostics.preferenceKey)
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let logger = LocalDiagnostics(defaults: defaults, directory: root)
        let adapter = CGEventTapAdapter()
        adapter.diagnostics = logger
        adapter.installCorrectionSettings(enabled: true, trigger: .leftOption)
        adapter.updateCorrectionContext(source: source("A", [(0, 0, "a"), (1, 0, "s")]), targetPID: 42, sourceID: "A")
        func send(_ type: CGEventType, _ key: Int, _ flags: CGEventFlags = []) throws {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: type != .keyUp))
            event.type = type; event.flags = flags
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            adapter.observeCorrectionEvent(type: type, event: event)
        }
        func press(_ key: Int, _ flags: CGEventFlags = []) throws { try send(.keyDown, key, flags); try send(.keyUp, key, flags) }
        let a = CorrectionPhysicalKey(keyCode: 0, level: 0), s = CorrectionPhysicalKey(keyCode: 1, level: 0)
        try XCTSkipIf(IsSecureEventInputEnabled(), "Secure Input suppresses the observed stream")

        try press(0)
        XCTAssertEqual(adapter.correctionLedger.recentKeys(), [a])
        adapter.installCorrectionSettings(enabled: false, trigger: .leftOption)
        try press(1)
        XCTAssertTrue(adapter.correctionLedger.recentKeys().isEmpty)
        adapter.installCorrectionSettings(enabled: true, trigger: .leftOption)
        try press(0); try press(1); try press(1); try press(kVK_Delete)
        XCTAssertEqual(adapter.correctionLedger.recentKeys(), [a, s])
        try press(kVK_ForwardDelete)
        XCTAssertTrue(adapter.correctionLedger.recentKeys().isEmpty)
        try press(0); try press(1); try press(kVK_Delete, .maskShift)
        XCTAssertTrue(adapter.correctionLedger.recentKeys().isEmpty)

        // Rollover triggers silently; an Option chord is cancelled and leaves a key-free record.
        let triggered = expectation(description: "rollover triggers"); adapter.onCorrectionTrigger = { triggered.fulfill() }
        try send(.keyDown, 0); try send(.flagsChanged, kVK_Option, .maskAlternate)
        try send(.keyUp, 0, .maskAlternate); try send(.flagsChanged, kVK_Option)
        wait(for: [triggered], timeout: 1)
        adapter.onCorrectionTrigger = { XCTFail("Chord must not trigger") }
        try send(.flagsChanged, kVK_Option, .maskAlternate); try press(0, .maskAlternate); try send(.flagsChanged, kVK_Option)
        logger.flush()
        let rows = try Data(contentsOf: root.appendingPathComponent("diagnostics-0.jsonl")).split(separator: 10)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = try rows.map { try decoder.decode(DiagnosticRecord.self, from: Data($0)) }
        let cancelled = records.filter { $0.reason == .gestureCancelled }
        XCTAssertEqual(cancelled.map { $0.details?.gestureCancel }, [.keyDown])
        XCTAssertEqual(cancelled.first?.stage, .trigger)
    }

    @MainActor
    func testWordTypedAfterOptionSpaceLauncherIsAdmittedButDeadKeysStillBlock() throws {
        try XCTSkipIf(IsSecureEventInputEnabled(), "Secure Input suppresses the observed stream")
        func admitted(after chord: [Int]) throws -> [CorrectionPhysicalKey] {
            let adapter = CGEventTapAdapter()
            adapter.installCorrectionSettings(enabled: true, trigger: .leftOption)
            adapter.updateCorrectionContext(source: source("A", [(0, 0, "a"), (1, 0, "s"), (49, 0, " ")]),
                targetPID: 42, sourceID: "A")
            func send(_ type: CGEventType, _ key: Int, _ flags: CGEventFlags = []) throws {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: type != .keyUp))
                event.type = type; event.flags = flags
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                adapter.observeCorrectionEvent(type: type, event: event)
            }
            // Return empties the buffer, then the launcher chord opens a panel.
            try send(.keyDown, 0); try send(.keyUp, 0); try send(.keyDown, kVK_Return); try send(.keyUp, kVK_Return)
            try send(.flagsChanged, kVK_Option, .maskAlternate)
            for key in chord { try send(.keyDown, key, .maskAlternate); try send(.keyUp, key, .maskAlternate) }
            try send(.flagsChanged, kVK_Option)
            for key in [0, 1] { try send(.keyDown, key); try send(.keyUp, key) }
            return adapter.correctionLedger.recentKeys()
        }
        let word = [CorrectionPhysicalKey(keyCode: 0, level: 0), CorrectionPhysicalKey(keyCode: 1, level: 0)]
        XCTAssertEqual(try admitted(after: [kVK_Space]), word)
        XCTAssertEqual(try admitted(after: [kVK_ANSI_E]), [])
        XCTAssertEqual(try admitted(after: [kVK_ANSI_E, kVK_Space]), [], "A pending dead key stays uncertain")
    }

    func testMapperPreservesUnmappedUnicodeButRefusesCharactersOwnedByForeignSource() throws {
        let a = source("A", [(0, 0, "g"), (1, 0, "h"), (2, 0, "b")])
        let b = source("B", [(0, 0, "п"), (1, 0, "р"), (2, 0, "и")])
        let mapped = try LayoutCorrectionMapper.map("ghb🙂\ne\u{301}", from: [a, b],
            activeSourceID: "A", to: "B")
        XCTAssertEqual(mapped.text, "при🙂\ne\u{301}")

        // Mixed text is swapped both ways (D-064) instead of being refused.
        XCTAssertEqual(try LayoutCorrectionMapper.map("ghbп", from: [a, b],
            activeSourceID: "A", to: "B").text, "приg")
        let third = source("D", [(0, 0, "x")])
        XCTAssertThrowsError(try LayoutCorrectionMapper.map("ghbп", from: [a, b, third],
            activeSourceID: "A", to: "B"))

        let shared = source("C", [(0, 0, "g"), (1, 0, "h"), (2, 0, "b")])
        XCTAssertThrowsError(try LayoutCorrectionMapper.origin(for: "ghb",
            from: [a, shared], activeSourceID: "missing"))
    }

    func testDuplicateCandidatesResolveThroughCanonicalTierOnly() throws {
        let sourceA = source("A", [(0, 0, "a"), (0, 1, "A")])
        let destination = source("B", [(0, 0, "ф"), (0, 1, "Ф")])
        XCTAssertEqual(try LayoutCorrectionMapper.map("A", from: [sourceA, destination],
            activeSourceID: "A", to: "B").text, "Ф")

        // Caps Lock duplicates of punctuation keys and keypad keys never compete
        // with the plain main key.
        let decimal = UInt16(kVK_ANSI_KeypadDecimal)
        let origin = source("A", [(43, 0, ","), (43, 2, ","), (47, 0, "."), (47, 2, "."), (decimal, 0, ".")])
        let russian = source("B", [(43, 0, "б"), (43, 2, "Б"), (47, 0, "ю"), (47, 2, "Ю"), (decimal, 0, ",")])
        XCTAssertEqual(try LayoutCorrectionMapper.map(",.", from: [origin, russian],
            activeSourceID: "A", to: "B").text, "бю")

        // A tier without any destination output falls through to the next tier.
        let skipOrigin = source("A", [(10, 0, "§"), (50, 1, "§")])
        let skipDestination = source("B", [(50, 1, "Ё")])
        XCTAssertEqual(try LayoutCorrectionMapper.map("§", from: [skipOrigin, skipDestination],
            activeSourceID: "A", to: "B").text, "Ё")

        // Two main keys of the same tier with different outputs stay ambiguous.
        let collisionOrigin = source("A", [(0, 0, "a"), (1, 0, "a")])
        let collision = source("B", [(0, 0, "я"), (1, 0, "ч")])
        XCTAssertThrowsError(try LayoutCorrectionMapper.map("a", from: [collisionOrigin, collision],
            activeSourceID: "A", to: "B")) { XCTAssertEqual($0 as? CorrectionMappingError, .ambiguousDestination) }
    }

    func testSystemABCAndRussianPunctuationKeysMapBothWays() throws {
        func system(_ id: String) throws -> CorrectionSource {
            let list = TISCreateInputSourceList([kTISPropertyInputSourceID: id] as CFDictionary, true)?
                .takeRetainedValue() as? [TISInputSource] ?? []
            guard let input = list.first, let raw = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData),
                  let map = LayoutCorrectionSourceCatalog.buildMap(
                    data: unsafeBitCast(raw, to: CFData.self) as Data, keyboardType: UInt32(LMGetKbdType())) else {
                throw XCTSkip("\(id) keyboard layout is not installed")
            }
            return CorrectionSource(id: id, name: id, isCurrent: false, keyMap: map)
        }
        let abc = try system("com.apple.keylayout.ABC"), russian = try system("com.apple.keylayout.Russian")
        let sources = [abc, russian]
        XCTAssertEqual(try LayoutCorrectionMapper.map("j,sxyj ;bpym. 'nj [jhjij]", from: sources,
            activeSourceID: abc.id, to: russian.id).text, "обычно жизнью это хорошоъ")
        XCTAssertEqual(try LayoutCorrectionMapper.map("Ghbdtn, ,eltv", from: sources,
            activeSourceID: abc.id, to: russian.id).text, "Приветб будем")
        XCTAssertEqual(try LayoutCorrectionMapper.map("обычно жизнью", from: sources,
            activeSourceID: russian.id, to: abc.id).text, "j,sxyj ;bpym.")

        // Mixed selection: every word moves to the opposite layout;
        // shared-only tokens such as numbers stay unchanged.
        XCTAssertEqual(try LayoutCorrectionMapper.map("hello руддщ 42 - ghbdtn", from: sources,
            activeSourceID: russian.id, to: abc.id).text, "руддщ hello 42 - привет")
        XCTAssertEqual(try LayoutCorrectionMapper.map("руддщ hello 42 - привет", from: sources,
            activeSourceID: abc.id, to: russian.id).text, "hello руддщ 42 - ghbdtn")
        // Inside a mixed word only characters owned by one layout are swapped.
        XCTAssertEqual(try LayoutCorrectionMapper.map("helloмир", from: sources,
            activeSourceID: abc.id, to: russian.id).text, "руддщvbh")
        XCTAssertEqual(try LayoutCorrectionMapper.selectionOrigin(for: "hello руддщ", from: sources,
            activeSourceID: russian.id).id, russian.id)
    }

    func testMixedSelectionOriginFallsBackToActiveLayoutOnlyForTwoLayouts() throws {
        let a = source("A", [(0, 0, "g"), (1, 0, "h"), (5, 0, "1")])
        let b = source("B", [(0, 0, "п"), (1, 0, "р"), (5, 0, "1")])
        XCTAssertEqual(try LayoutCorrectionMapper.selectionOrigin(for: "g п", from: [a, b], activeSourceID: "B").id, "B")
        XCTAssertEqual(try LayoutCorrectionMapper.selectionOrigin(for: "gh", from: [a, b], activeSourceID: "B").id, "A")
        XCTAssertThrowsError(try LayoutCorrectionMapper.selectionOrigin(for: "g п", from: [a, b, source("C", [(0, 0, "x")])],
            activeSourceID: "B")) { XCTAssertEqual($0 as? CorrectionMappingError, .unsupportedCharacter) }
        XCTAssertEqual(try LayoutCorrectionMapper.map("g п 1", from: [a, b], activeSourceID: "B", to: "A").text, "п g 1")
    }

    func testClassifierDoesNotCountCommandPasteAndTreatsAlternateAsCompositionUncertain() {
        let layout = source("A", [(9, 0, "a")])
        let classifier = CorrectionInputClassifier()
        classifier.install(source: layout, targetPID: 42)

        let paste = classifier.metadata(keyCode: 9, flags: .maskCommand)
        XCTAssertNil(paste.units)
        XCTAssertFalse(paste.uncertain)
        let alternate = classifier.metadata(keyCode: 9, flags: .maskAlternate)
        XCTAssertNil(alternate.units)
        XCTAssertTrue(alternate.uncertain)
        let optionArrow = classifier.metadata(keyCode: Int64(kVK_LeftArrow), flags: .maskAlternate)
        XCTAssertNil(optionArrow.units)
        XCTAssertFalse(optionArrow.uncertain)
        let commandOptionShortcut = classifier.metadata(keyCode: 9, flags: [.maskCommand, .maskAlternate])
        XCTAssertFalse(commandOptionShortcut.uncertain)
        let plain = classifier.metadata(keyCode: 9, flags: [])
        XCTAssertEqual(plain.units, 1)
    }

    func testLedgerCapsTrailingSpacesAtEightAndModifierEpochPreservesCounts() {
        let ledger = CorrectionInputLedger()
        for index in 0..<9 {
            ledger.noteKeyDown(timestamp: UInt64(index + 1), sourceID: "A", targetPID: 42,
                expectedUTF16Units: 1, isSpace: true, isExternal: true)
        }
        XCTAssertEqual(ledger.snapshot().trailingSpaces, 8)
        XCTAssertTrue(ledger.isBlocked())
        ledger.reset()
        ledger.noteKeyDown(timestamp: 20, sourceID: "A", targetPID: 42,
            expectedUTF16Units: 1, isSpace: false, isExternal: true)
        let before = ledger.snapshot()
        ledger.noteModifierChange()
        let after = ledger.snapshot()
        XCTAssertEqual(after.totalUTF16Units, before.totalUTF16Units)
        XCTAssertEqual(after.wordUTF16Units, before.wordUTF16Units)
        XCTAssertEqual(after.inputGeneration, before.inputGeneration)
        XCTAssertGreaterThan(after.generation, before.generation)
        ledger.noteKeyDown(timestamp: 21, sourceID: "A", targetPID: 42,
            expectedUTF16Units: 1, isSpace: false, isExternal: true)
        XCTAssertGreaterThan(ledger.snapshot().inputGeneration, after.inputGeneration)
    }

    func testWordResetDoesNotClearCompositionUncertainty() {
        let ledger = CorrectionInputLedger()
        ledger.markCompositionUncertain()
        ledger.resetWordMetadata()
        XCTAssertTrue(ledger.isCompositionUncertain())
        ledger.reset()
        XCTAssertFalse(ledger.isCompositionUncertain())
    }

    func testCompositionRefusesCurrentWordButRecoversAfterPlainSpace() {
        let ledger = CorrectionInputLedger(), key = CorrectionPhysicalKey(keyCode: 0, level: 0)
        let now = DispatchTime.now().uptimeNanoseconds
        ledger.markCompositionUncertain()
        ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42,
            expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
        XCTAssertTrue(ledger.recentKeys(now: now).isEmpty)
        ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42,
            expectedUTF16Units: 1, isSpace: true, isExternal: true)
        ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42,
            expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
        XCTAssertEqual(ledger.recentKeys(now: now), [key])
        XCTAssertFalse(ledger.isCompositionUncertain())
    }

    func testWordRemainsAvailableAfterThinkingPauseButExpiresAtThirtySeconds() {
        let ledger = CorrectionInputLedger(), key = CorrectionPhysicalKey(keyCode: 0, level: 0)
        let now = DispatchTime.now().uptimeNanoseconds
        ledger.noteKeyDown(timestamp: now, sourceID: "A", targetPID: 42,
            expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
        XCTAssertEqual(ledger.recentKeys(now: now + 6_000_000_000), [key])
        XCTAssertTrue(ledger.recentKeys(now: now + 30_000_000_000).isEmpty)
    }

    func testStandaloneLeftOptionTriggersExactlyOnceOnRelease() {
        var gesture = CorrectionTriggerGesture()
        XCTAssertFalse(gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: true))
        XCTAssertTrue(gesture.leftOptionHeld)
        XCTAssertTrue(gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: .leftOption, enabled: true))
        XCTAssertFalse(gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: .leftOption, enabled: true))
    }

    func testDelayedNativeSpaceKeepsPreinputBaselineButCaretNavigationDoesNot() {
        let pid: pid_t = 42
        let element = AXUIElementCreateApplication(pid)
        func target(_ caret: Int, _ count: Int) -> CorrectionAXTarget {
            CorrectionAXTarget(pid: pid, element: element,
                               selection: CFRange(location: caret, length: 0), characterCount: count)
        }
        let baseline = FreshWordBaseline(target: target(0, 0), sampledAt: 1,
            inputGeneration: 0, observerGeneration: 0, sourceID: "A")
        let ledger = CorrectionInputLedger()
        for time in 1...7 {
            ledger.noteKeyDown(timestamp: UInt64(time), sourceID: "A", targetPID: pid,
                expectedUTF16Units: 1, isSpace: time == 7, isExternal: true)
        }
        let metadata = ledger.snapshot()
        // The tap saw Space, but AX initially still showed six characters.
        XCTAssertTrue(CorrectionWordProgress.preservesBaseline(baseline, previous: target(6, 6),
            current: target(7, 7), metadata: metadata))
        XCTAssertFalse(CorrectionWordProgress.preservesBaseline(baseline, previous: target(7, 7),
            current: target(6, 7), metadata: metadata))
        XCTAssertFalse(CorrectionWordProgress.preservesBaseline(baseline, previous: target(6, 6),
            current: target(8, 8), metadata: metadata))
        XCTAssertFalse(CorrectionWordProgress.preservesBaseline(nil, previous: target(6, 6),
            current: target(7, 7), metadata: metadata))
    }

    func testTypedSelectionReplacementKeepsBaselineThroughPendingAndAppliedAXUpdates() {
        let pid: pid_t = 42
        let element = AXUIElementCreateApplication(pid)
        func target(_ location: Int, _ length: Int, _ count: Int) -> CorrectionAXTarget {
            CorrectionAXTarget(pid: pid, element: element,
                selection: CFRange(location: location, length: length), characterCount: count)
        }
        let initial = target(2, 7, 11)
        let baseline = FreshWordBaseline(target: initial, sampledAt: 1, inputGeneration: 0,
            observerGeneration: 0, sourceID: "A")
        let ledger = CorrectionInputLedger()
        ledger.noteKeyDown(timestamp: 2, sourceID: "A", targetPID: pid,
            expectedUTF16Units: 1, isSpace: false, isExternal: true)
        XCTAssertTrue(CorrectionWordProgress.preservesBaseline(baseline, previous: initial,
            current: initial, metadata: ledger.snapshot()))
        let applied = target(3, 0, 5)
        XCTAssertTrue(CorrectionWordProgress.preservesBaseline(baseline, previous: initial,
            current: applied, metadata: ledger.snapshot()))
        // A selection/caret change or more growth than the tap observed remains unsafe.
        XCTAssertFalse(CorrectionWordProgress.preservesBaseline(baseline, previous: applied,
            current: target(2, 1, 5), metadata: ledger.snapshot()))
        XCTAssertFalse(CorrectionWordProgress.preservesBaseline(baseline, previous: applied,
            current: target(2, 0, 5), metadata: ledger.snapshot()))
        XCTAssertFalse(CorrectionWordProgress.preservesBaseline(baseline, previous: applied,
            current: target(4, 0, 6), metadata: ledger.snapshot()))
    }

    @MainActor
    func testInputResetClearsMetadataImmediatelyAndDeferredCallbackPreservesNewAttempt() async {
        let adapter = CGEventTapAdapter()
        let monitor = CorrectionFreshWordMonitor(adapter: LayoutCorrectionAXAdapter(),
            metadataProvider: { adapter.correctionLedger.snapshot() })
        adapter.correctionFreshWordMonitor = monitor
        let callback = expectation(description: "coalesced cycle invalidation")
        var callbacks = 0
        adapter.onCorrectionInputInvalidation = {
            callbacks += 1
            // Later typing has already attempted to establish a new baseline.
            // The queued callback must not clear its metadata status again.
            XCTAssertEqual(monitor.diagnostics().baseline, .notificationsUnavailable)
            callback.fulfill()
        }
        adapter.scheduleCorrectionInvalidation(preserveWordBaseline: false)
        XCTAssertEqual(monitor.diagnostics().baseline, .inputReset)
        XCTAssertEqual(callbacks, 0)
        _ = monitor.beginInput(generation: 0, timestamp: 1, pid: 77)
        adapter.scheduleCorrectionInvalidation(preserveWordBaseline: true)
        await fulfillment(of: [callback], timeout: 1)
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(monitor.diagnostics().baseline, .notificationsUnavailable)
    }

    func testOptionChordKeyMouseAndPreheldRightOptionCancelGesture() {
        var key = CorrectionTriggerGesture()
        _ = key.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: true)
        XCTAssertTrue(key.keyDown(keyCode: 0))
        key.keyUp(keyCode: 0)
        XCTAssertFalse(key.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: .leftOption, enabled: true))

        var mouse = CorrectionTriggerGesture()
        _ = mouse.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: true)
        mouse.mouseDown()
        XCTAssertFalse(mouse.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: .leftOption, enabled: true))

        var rightFirst = CorrectionTriggerGesture()
        _ = rightFirst.flagsChanged(keyCode: Int64(kVK_RightOption), flags: .maskAlternate,
            trigger: .leftOption, enabled: true)
        XCTAssertFalse(rightFirst.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: true))
        XCTAssertFalse(rightFirst.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: .leftOption, enabled: true))
    }

    func testReleasingAKeyPressedBeforeOptionDoesNotCancelGesture() {
        func release(_ events: (inout CorrectionTriggerGesture) -> Void, before: Int64? = nil) -> (Bool, DiagnosticGestureCancel?) {
            var gesture = CorrectionTriggerGesture()
            if let before { XCTAssertFalse(gesture.keyDown(keyCode: before)) }
            _ = gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate, trigger: .leftOption, enabled: true)
            events(&gesture)
            let fired = gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: [], trigger: .leftOption, enabled: true)
            return (fired, gesture.cancellation)
        }
        let rollover = release({ $0.keyUp(keyCode: 1) }, before: 1)
        XCTAssertTrue(rollover.0); XCTAssertNil(rollover.1)
        // A release whose press was never seen belongs to a chord consumed by another tap.
        let orphan = release({ $0.keyUp(keyCode: 2) }, before: 1)
        XCTAssertFalse(orphan.0); XCTAssertEqual(orphan.1, .keyUp)
        let repeated = release({ $0.keyUp(keyCode: 1); $0.keyUp(keyCode: 1) }, before: 1)
        XCTAssertFalse(repeated.0)
        let chord = release({ _ = $0.keyDown(keyCode: 3); $0.keyUp(keyCode: 3) })
        XCTAssertFalse(chord.0); XCTAssertEqual(chord.1, .keyDown)
    }

    func testPreexistingCapsLockAllowsStandaloneOptionButModifierTransitionCancelsIt() {
        var caps = CorrectionTriggerGesture()
        _ = caps.flagsChanged(keyCode: Int64(kVK_Option), flags: [.maskAlternate, .maskAlphaShift],
            trigger: .leftOption, enabled: true)
        XCTAssertTrue(caps.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlphaShift,
            trigger: .leftOption, enabled: true))

        var capsTransition = CorrectionTriggerGesture()
        _ = capsTransition.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: true)
        _ = capsTransition.flagsChanged(keyCode: Int64(kVK_CapsLock), flags: [.maskAlternate, .maskAlphaShift],
            trigger: .leftOption, enabled: true)
        XCTAssertFalse(capsTransition.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlphaShift,
            trigger: .leftOption, enabled: true))

        var shift = CorrectionTriggerGesture()
        _ = shift.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: true)
        _ = shift.flagsChanged(keyCode: Int64(kVK_Shift), flags: [.maskAlternate, .maskShift],
            trigger: .leftOption, enabled: true)
        XCTAssertFalse(shift.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskShift,
            trigger: .leftOption, enabled: true))
    }

    func testAlternativeTriggerAndDisabledLeftOptionDoNotFire() {
        let shortcut = CorrectionTrigger.shortcut(ShortcutBinding(keyCode: 40,
            keyRepresentation: "K", modifiers: [.command, .option]))
        var gesture = CorrectionTriggerGesture()
        _ = gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: shortcut, enabled: true)
        XCTAssertFalse(gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: shortcut, enabled: true))

        _ = gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: .maskAlternate,
            trigger: .leftOption, enabled: false)
        XCTAssertFalse(gesture.flagsChanged(keyCode: Int64(kVK_Option), flags: [],
            trigger: .leftOption, enabled: false))
    }
}
