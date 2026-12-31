import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import XCTest
@testable import Qipli

private final class NativeMetadataClient: CorrectionAXClient, @unchecked Sendable {
    var role = "AXTextArea"
    var subrole: String?
    var subroleStatus: AXError = .attributeUnsupported
    var rangeStatus: AXError = .attributeUnsupported
    var selectedRange: CFRange?
    var focusedStatus: AXError = .success
    var editableStatus: AXError = .attributeUnsupported
    var editable: Bool?
    var elementPID: pid_t = 77
    var focusedElement = AXUIElementCreateApplication(77)
    var requested: [String] = []
    func copyAttribute(_ element: AXUIElement, _ name: CFString) -> (AXError, CFTypeRef?) {
        let name = name as String; requested.append(name)
        switch name {
        case kAXFocusedUIElementAttribute: return (focusedStatus, focusedStatus == .success ? focusedElement : nil)
        case kAXRoleAttribute: return (.success, role as CFString)
        case kAXSubroleAttribute: return (subroleStatus, subrole.map { $0 as CFString })
        case "AXEditable": return editable.map { (.success, $0 as CFBoolean) } ?? (editableStatus, nil)
        case kAXSelectedTextRangeAttribute:
            guard var range = selectedRange else { return (rangeStatus, nil) }
            return (.success, AXValueCreate(.cfRange, &range))
        default: XCTFail("Unexpected metadata read"); return (.failure, nil)
        }
    }
    func parameterNames(_ element: AXUIElement) -> (AXError, CFTypeRef?) { XCTFail(); return (.failure, nil) }
    func stringForRange(_ element: AXUIElement, _ range: AXValue) -> (AXError, CFTypeRef?) { XCTFail(); return (.failure, nil) }
    func pid(_ element: AXUIElement) -> (AXError, pid_t) { (.success, elementPID) }
    func timeout(_ element: AXUIElement, _ seconds: Float) -> AXError { .success }
    func settable(_ element: AXUIElement, _ name: CFString) -> (AXError, Bool) { XCTFail(); return (.failure, false) }
    func setSelection(_ element: AXUIElement, _ range: AXValue) -> AXError { XCTFail(); return .failure }
    func isTrusted() -> Bool { true }
    func isSecureInput() -> Bool { false }
}

@MainActor
private final class FakeNativeCorrection: LayoutCorrectionTransport {
    var mutationBegan = false
    var selectionEmpty: Bool? = true
    var copied: String?
    var prepareError: Error?
    var copyError: Error?
    var onPrepare: (() -> Void)?
    var onCopy: (() -> Void)?
    var onReplay: (() -> Void)?
    var onFinish: (() -> Void)?
    var onDispatchReturn: (() -> Void)?
    var onConfirm: (() -> Void)?
    var prepared = 0, copies = 0, finishes = 0
    var pastes: [String] = []
    var replays: [(Int, String, String)] = []
    var confirmation: CorrectionPasteConfirmation = .confirmed
    var confirmations = 0
    func confirmPaste(pid: pid_t, isFresh: () -> Bool) async throws -> CorrectionPasteConfirmation {
        guard isFresh() else { throw CorrectionAXError.stale }
        confirmations += 1; onConfirm?()
        return confirmation
    }
    func setTrace(_ trace: CorrectionDiagnosticTrace?) {}
    func prepare(pid: pid_t) async throws -> Bool? {
        mutationBegan = false; prepared += 1; onPrepare?()
        if let prepareError { throw prepareError }
        return selectionEmpty
    }
    func copySelection(pid: pid_t, isFresh: () -> Bool) async throws -> String? {
        copies += 1; onCopy?()
        if let copyError { throw copyError }
        return copied
    }
    func pasteSelection(_ text: String, pid: pid_t, isFresh: () -> Bool) async throws {
        guard isFresh() else { throw CorrectionAXError.stale }
        mutationBegan = true; pastes.append(text)
        onDispatchReturn?()
    }
    func replay(originalText: String, text: String, pid: pid_t, isFresh: () -> Bool) async throws {
        guard isFresh() else { throw CorrectionAXError.stale }
        mutationBegan = true; replays.append((originalText.count, text, originalText)); onReplay?()
        guard isFresh() else { throw CorrectionAXError.stale }
        onDispatchReturn?()
    }
    func finish() async { onFinish?(); finishes += 1 }
}

@MainActor
final class LayoutCorrectionCoordinatorTests: XCTestCase {
    private let key = CorrectionPhysicalKey(keyCode: 0, level: 0)
    private var sources: [CorrectionSource] {
        let shifted = CorrectionPhysicalKey(keyCode: 0, level: 1)
        return [CorrectionSource(id: "A", name: "A", isCurrent: true, keyMap: [key: "a", shifted: "A"]),
                CorrectionSource(id: "B", name: "B", isCurrent: false, keyMap: [key: "b", shifted: "B"]),
                CorrectionSource(id: "C", name: "C", isCurrent: false, keyMap: [key: "c", shifted: "C"])]
    }
    private func typed(_ ledger: CorrectionInputLedger, spaces: Int = 0, pid: pid_t = 77, source: String = "A") {
        let now = DispatchTime.now().uptimeNanoseconds - 100
        ledger.noteKeyDown(timestamp: now, sourceID: source, targetPID: pid,
            expectedUTF16Units: 1, isSpace: false, isExternal: true, physicalKey: key)
        for _ in 0..<spaces {
            ledger.noteKeyDown(timestamp: now, sourceID: source, targetPID: pid,
                expectedUTF16Units: 1, isSpace: true, isExternal: true)
        }
    }
    private func trigger(_ coordinator: LayoutCorrectionCoordinator, current: String = "A", mayRun: Bool = true,
                         context: DiagnosticDetails? = nil) async -> LayoutCorrectionOutcome {
        await withCheckedContinuation { continuation in
            coordinator.handleTrigger(targetPID: 77, sources: sources, currentSourceID: current, mayRun: mayRun, context: context) {
                continuation.resume(returning: $0)
            }
        }
    }

    func testNativePreflightAdmitsTextFieldWithoutAXValueRangeOrSettableCapabilities() throws {
        for rangeStatus in [AXError.attributeUnsupported, .cannotComplete] {
            let client = NativeMetadataClient(); client.rangeStatus = rangeStatus; client.editableStatus = rangeStatus
            XCTAssertNil(try NativeLayoutCorrectionTransport.textFieldMetadata(pid: 77, client: client))
            XCTAssertFalse(client.requested.contains(kAXValueAttribute))
            XCTAssertFalse(client.requested.contains(kAXNumberOfCharactersAttribute))
        }
    }

    func testNativePreflightRejectsSecureReadonlyAndTimelineBeforeCopy() {
        for kind in 0..<3 {
            let client = NativeMetadataClient()
            if kind == 0 { client.subrole = kAXSecureTextFieldSubrole; client.subroleStatus = .success }
            if kind == 1 { client.editable = false }
            if kind == 2 { client.role = "AXLayoutArea" }
            XCTAssertThrowsError(try NativeLayoutCorrectionTransport.textFieldMetadata(pid: 77, client: client))
        }
    }

    func testNativeMutationRefusesAnotherFieldWithinSameApplication() throws {
        let client = NativeMetadataClient()
        let admitted = client.focusedElement
        XCTAssertNoThrow(try NativeLayoutCorrectionTransport.validateFocusedElement(admitted, pid: 77, client: client))
        client.focusedElement = AXUIElementCreateSystemWide()
        XCTAssertThrowsError(try NativeLayoutCorrectionTransport.validateFocusedElement(admitted, pid: 77, client: client)) {
            XCTAssertEqual($0 as? CorrectionAXError, .stale)
        }
        XCTAssertFalse(client.requested.contains(kAXValueAttribute))
    }

    func testNativePreflightDoesNotIgnoreFailedPasswordCheckOrWrongPID() {
        let failedSubrole = NativeMetadataClient(); failedSubrole.subroleStatus = .cannotComplete
        XCTAssertThrowsError(try NativeLayoutCorrectionTransport.textFieldMetadata(pid: 77, client: failedSubrole))
        let wrongPID = NativeMetadataClient(); wrongPID.elementPID = 99
        XCTAssertThrowsError(try NativeLayoutCorrectionTransport.textFieldMetadata(pid: 77, client: wrongPID))
    }

    func testWordMappingUsesPhysicalKeysAndPassesTrailingSpacesToTransport() async {
        for spaces in [0, 1, 3, 8] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger, spaces: spaces)
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
            let result = await trigger(coordinator)
            XCTAssertEqual(result, .completed(sourceID: "B"))
            XCTAssertEqual(native.copies, 0)
            XCTAssertEqual(native.pastes, [])
            XCTAssertEqual(native.replays.first?.0, 1 + spaces)
            XCTAssertEqual(native.replays.first?.1, "b" + String(repeating: " ", count: spaces))
        }
    }

    func testSelectionCopyHasPriorityOverWordWhenRangeUnavailable() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        native.selectionEmpty = nil; native.copied = "a a"
        typed(ledger)
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        let result = await trigger(coordinator)
        XCTAssertEqual(result, .completed(sourceID: "B"))
        XCTAssertEqual(native.copies, 1)
        XCTAssertEqual(native.pastes, ["b b"])
        XCTAssertTrue(native.replays.isEmpty)
    }

    func testCopyTimeoutWithKnownOrUnknownSelectionNeverDeletesBufferedWord() async {
        for empty: Bool? in [false, nil] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            native.selectionEmpty = empty
            typed(ledger)
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
            if case .failed = await trigger(coordinator) {} else { XCTFail("Copy timeout must refuse") }
            XCTAssertEqual(native.copies, 1)
            XCTAssertTrue(native.replays.isEmpty)
            XCTAssertTrue(native.pastes.isEmpty)
        }
    }

    func testOldOrPastedWordIsRejectedWithoutMutation() async {
        let native = FakeNativeCorrection()
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: CorrectionInputLedger(), selectSource: { _ in true })
        if case .failed = await trigger(coordinator) {} else { XCTFail("Old text admitted") }
        XCTAssertTrue(native.pastes.isEmpty); XCTAssertTrue(native.replays.isEmpty)
    }

    func testSecureOrNontextPreflightFailureNeverCopiesOrDeletes() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger); native.prepareError = CorrectionAXError.unsupported
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        _ = await trigger(coordinator)
        XCTAssertEqual(native.copies, 0); XCTAssertTrue(native.replays.isEmpty)
        XCTAssertEqual(native.finishes, 1)
    }

    func testInputDuringPreflightCancelsBeforeCopyOrReplay() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger); native.onPrepare = { ledger.invalidate() }
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        _ = await trigger(coordinator)
        XCTAssertEqual(native.copies, 0); XCTAssertTrue(native.replays.isEmpty)
    }

    func testNewCopyOrFocusChangeDuringCopyPreventsPaste() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        native.selectionEmpty = false; native.copied = "a"; native.onCopy = { ledger.invalidate() }
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        _ = await trigger(coordinator)
        XCTAssertTrue(native.pastes.isEmpty); XCTAssertTrue(native.replays.isEmpty)
    }

    func testUnsupportedOrOversizedCopyNeverFallsBackToReplacingWord() async {
        for error in [CorrectionAXError.unsupported, .limit, .stale] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger); native.selectionEmpty = nil; native.copyError = error
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
            _ = await trigger(coordinator)
            XCTAssertTrue(native.pastes.isEmpty); XCTAssertTrue(native.replays.isEmpty)
        }
    }

    func testWordCyclePassesThePreviousResultToTransport() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger, spaces: 3)
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        for current in ["A", "B", "C"] { _ = await trigger(coordinator, current: current) }
        XCTAssertEqual(native.replays.map { $0.1 }, ["b   ", "c   ", "a   "])
        XCTAssertEqual(native.replays.map { $0.0 }, [4, 4, 4])
        XCTAssertEqual(native.replays.map { $0.2 }, ["a   ", "b   ", "c   "])
        XCTAssertEqual(native.copies, 0)
    }

    func testSelectionCycleReplaysTheOriginalSeedAndPreservesSpaces() async {
        let native = FakeNativeCorrection()
        native.selectionEmpty = false; native.copied = "a a"
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: CorrectionInputLedger(), selectSource: { _ in true })
        for current in ["A", "B", "C"] { _ = await trigger(coordinator, current: current) }
        XCTAssertEqual(native.pastes, ["b b"])
        XCTAssertEqual(native.replays.map { $0.1 }, ["c c", "a a"])
        XCTAssertEqual(native.replays.map { $0.2 }, ["b b", "c c"])
        XCTAssertEqual(native.copies, 1)
    }

    func testMixedSelectionIsSwappedBothWaysAndCyclesBackToTheSeed() async {
        let native = FakeNativeCorrection()
        native.selectionEmpty = false; native.copied = "a y"
        let other = CorrectionPhysicalKey(keyCode: 1, level: 0)
        let pair = [CorrectionSource(id: "A", name: "A", isCurrent: true, keyMap: [key: "a", other: "x"]),
                    CorrectionSource(id: "B", name: "B", isCurrent: false, keyMap: [key: "b", other: "y"])]
        var switched: [String] = []
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: CorrectionInputLedger(),
            selectSource: { switched.append($0); return true })
        for current in ["A", "B"] {
            let result = await withCheckedContinuation { continuation in
                coordinator.handleTrigger(targetPID: 77, sources: pair, currentSourceID: current, mayRun: true) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertEqual(result, .completed(sourceID: current == "A" ? "B" : "A"))
        }
        XCTAssertEqual(native.pastes, ["b x"])
        XCTAssertEqual(native.replays.map { $0.1 }, ["a y"])
        XCTAssertEqual(switched, ["B", "A"])
        XCTAssertEqual(native.copies, 1)
    }

    func testPhysicalKeyMappingAvoidsReverseMappingAmbiguity() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger)
        let ambiguous = [CorrectionSource(id: "A", name: "A", isCurrent: true,
            keyMap: [key: "a", CorrectionPhysicalKey(keyCode: 1, level: 0): "a"]), sources[1]]
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        let result = await withCheckedContinuation { continuation in
            coordinator.handleTrigger(targetPID: 77, sources: ambiguous, currentSourceID: "A", mayRun: true) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(result, .completed(sourceID: "B")); XCTAssertEqual(native.replays.first?.1, "b")
    }

    func testWrongPIDOrSourceDoesNotReplay() async {
        for mismatchPID in [true, false] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger, pid: mismatchPID ? 99 : 77, source: mismatchPID ? "A" : "B")
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
            _ = await trigger(coordinator)
            XCTAssertTrue(native.replays.isEmpty)
        }
    }

    func testPartialReplayIsNeverRetriedAndDoesNotSwitchLayout() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger); native.onReplay = { ledger.invalidate() }; var switches = 0
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in switches += 1; return true })
        let result = await trigger(coordinator)
        if case let .failed(message) = result { XCTAssertTrue(message.contains("after sending")) } else { XCTFail() }
        XCTAssertEqual(native.replays.count, 1); XCTAssertEqual(switches, 0); XCTAssertFalse(coordinator.hasCycle)
    }

    func testLayoutSwitchPrecedesClipboardGraceAndLaterInputDoesNotFailCompletedPaste() async {
        for selection in [false, true] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger)
            native.selectionEmpty = !selection; native.copied = selection ? "a" : nil
            var switches = 0
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
                selectSource: { _ in switches += 1; return true })
            native.onFinish = {
                XCTAssertEqual(switches, 1, "Switch must precede clipboard grace")
                XCTAssertTrue(coordinator.isOperationActive, "No overlapping clipboard leases during grace")
                coordinator.handleTrigger(targetPID: 77, sources: self.sources, currentSourceID: "B", mayRun: true) {
                    if case .denied = $0 {} else { XCTFail("A second correction must wait for restoration") }
                }
                // Real input during grace invalidates cycling, not the dispatched result.
                ledger.invalidate()
                coordinator.invalidateCyclePreservingWordBaseline()
            }
            let result = await trigger(coordinator)
            XCTAssertEqual(result, .completed(sourceID: "B"))
            XCTAssertFalse(coordinator.hasCycle)
            XCTAssertFalse(coordinator.isOperationActive)
            XCTAssertEqual(native.pastes.count + native.replays.count, 1)
            XCTAssertEqual(native.finishes, 1)
        }
    }

    func testStaleDiagnosticsDistinguishInputModifierAndCoordinatorEpochs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QipliEpochTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: LocalDiagnostics.preferenceKey)
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let logger = LocalDiagnostics(defaults: defaults, directory: root)
        // Input stops the operation only before Paste; a changed context stops it afterwards too.
        for (phase, checks) in [(DiagnosticStep.admission, [DiagnosticCheck.inputEpoch, .modifierEpoch, .gateEpoch]),
                                (.postDispatchValidation, [.contextChanged])] {
            for check in checks {
                let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
                typed(ledger)
                let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
                    selectSource: { _ in XCTFail("Stale operation must never switch"); return true }, diagnostics: logger)
                let invalidate = {
                    switch check {
                    case .inputEpoch: ledger.invalidate()
                    case .modifierEpoch: ledger.noteModifierChange()
                    case .contextChanged: coordinator.invalidate(reason: .applicationChanged)
                    default: coordinator.invalidateCyclePreservingWordBaseline()
                    }
                }
                if phase == .admission { native.onPrepare = invalidate }
                else { native.onDispatchReturn = invalidate }
                _ = await trigger(coordinator)
                logger.flush()
                let rows = try Data(contentsOf: root.appendingPathComponent("diagnostics-0.jsonl")).split(separator: 10)
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
                let records = try rows.map { try decoder.decode(DiagnosticRecord.self, from: Data($0)) }
                let cause = try XCTUnwrap(records.last { $0.stage == .finished }?.details?.lastFailure)
                XCTAssertEqual(cause.stage, .validation)
                XCTAssertEqual(cause.reason, .stale)
                XCTAssertEqual(cause.step, phase)
                XCTAssertEqual(cause.check, check)
                XCTAssertNotEqual(cause.expected, cause.observed)
                XCTAssertEqual(native.replays.count, phase == .admission ? 0 : 1)
            }
        }
    }

    func testInputAfterDispatchedPasteStillSwitchesLayout() async {
        enum Input: CaseIterable { case typing, modifier, click }
        for input in Input.allCases {
            for selection in [false, true] {
                for duringConfirmation in [false, true] {
                    let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
                    if selection { native.selectionEmpty = false; native.copied = "a" } else { typed(ledger) }
                    var switched: [String] = []
                    let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
                        selectSource: { switched.append($0); return true })
                    let interrupt = {
                        switch input {
                        case .typing: self.typed(ledger); coordinator.invalidateCyclePreservingWordBaseline()
                        case .modifier: ledger.noteModifierChange()
                        case .click: ledger.resetWordMetadata(reason: .mouseDown); coordinator.invalidateCyclePreservingWordBaseline()
                        }
                    }
                    if duringConfirmation { native.onConfirm = interrupt } else { native.onDispatchReturn = interrupt }
                    let result = await trigger(coordinator)
                    XCTAssertEqual(result, .completed(sourceID: "B"), "\(input)")
                    XCTAssertEqual(switched, ["B"])
                    XCTAssertEqual(native.pastes.count + native.replays.count, 1)
                    // New text ends the cycle; a bare modifier does not.
                    XCTAssertEqual(coordinator.hasCycle, input == .modifier)
                }
            }
        }
    }

    func testChangedContextAfterDispatchedPasteNeverSwitchesLayout() async {
        for duringConfirmation in [false, true] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger)
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
                selectSource: { _ in XCTFail("Changed context must not switch"); return true })
            let change = { coordinator.invalidate(reason: .applicationChanged) }
            if duringConfirmation { native.onConfirm = change } else { native.onDispatchReturn = change }
            if case .failed = await trigger(coordinator) {} else { XCTFail() }
            XCTAssertFalse(coordinator.hasCycle)
        }
    }

    func testTerminalTargetIsDeniedBeforeAnyInput() async {
        for bundleID in ["com.googlecode.iterm2", "com.apple.Terminal", "com.mitchellh.ghostty", "dev.warp.Warp-Stable"] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger)
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
                selectSource: { _ in XCTFail("Terminal must not switch"); return true })
            let result = await withCheckedContinuation { continuation in
                coordinator.handleTrigger(targetPID: 77, targetBundleID: bundleID, sources: sources,
                    currentSourceID: "A", mayRun: true) { continuation.resume(returning: $0) }
            }
            XCTAssertEqual(result, .denied("Layout correction isn't available in terminal apps."))
            XCTAssertEqual(native.prepared + native.copies + native.pastes.count + native.replays.count, 0)
            XCTAssertFalse(coordinator.isOperationActive)
        }
        XCTAssertFalse(CorrectionTerminalPolicy.isTerminal(bundleIdentifier: "com.openai.codex"))
        XCTAssertFalse(CorrectionTerminalPolicy.isTerminal(bundleIdentifier: nil))
    }

    func testPasteConfirmationSettlesEarlyOnlyForAStableCaretPastTheSelectionStart() async throws {
        enum Caret: CaseIterable { case oneShort, lateExact, backAtStart }
        for behavior in Caret.allCases {
            let board = NSPasteboard(name: .init("QipliSettledPasteTests.\(UUID())"))
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.setString("synthetic original clipboard", forType: .string))
            let client = NativeMetadataClient()
            client.selectedRange = CFRange(location: 7, length: 6)
            let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
                frontmostPID: { 77 }, postEvent: { event, _, _ in
                    guard event.type == .keyUp else { return }
                    switch event.getIntegerValueField(.keyboardEventKeycode) {
                    case Int64(kVK_ANSI_C):
                        board.clearContents(); XCTAssertTrue(board.setString("ghbdtn", forType: .string))
                    default:
                        client.selectedRange = CFRange(location: behavior == .backAtStart ? 7 : 12, length: 0)
                        if behavior == .lateExact {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                                client.selectedRange = CFRange(location: 13, length: 0)
                            }
                        }
                    }
                })
            native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
            _ = try await native.prepare(pid: 77)
            _ = try await native.copySelection(pid: 77, isFresh: { true })
            try await native.pasteSelection("привет", pid: 77, isFresh: { true })
            let began = ContinuousClock.now
            let confirmation = try await native.confirmPaste(pid: 77, isFresh: { true })
            let elapsed = ContinuousClock.now - began
            XCTAssertEqual(confirmation, behavior == .lateExact ? .confirmed : .moved)
            if behavior == .backAtStart {
                XCTAssertGreaterThanOrEqual(elapsed, NativeLayoutCorrectionTransport.pasteConfirmationDeadline)
            } else if behavior == .oneShort {
                XCTAssertGreaterThanOrEqual(elapsed, NativeLayoutCorrectionTransport.pasteSettleQuiet)
                XCTAssertLessThan(elapsed, NativeLayoutCorrectionTransport.pasteConfirmationDeadline)
            }
            await native.finish()
        }
    }

    func testSourceSwitchFailureDoesNotRepeatInput() async {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger)
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in false })
        _ = await trigger(coordinator)
        XCTAssertEqual(native.replays.count, 1); XCTAssertFalse(coordinator.hasCycle)
    }

    func testLayoutSwitchesOnlyWhenPasteIsNotRefuted() async {
        let cases: [(CorrectionPasteConfirmation, Bool)] = [
            (.confirmed, true), (.moved, true), (.unverifiable, true), (.notApplied, false)
        ]
        for (confirmation, switches) in cases {
            for selection in [false, true] {
                let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
                if selection { native.selectionEmpty = false; native.copied = "a" } else { typed(ledger) }
                native.confirmation = confirmation
                var switched: [String] = []
                let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
                    selectSource: { switched.append($0); return true })
                let result = await trigger(coordinator)
                XCTAssertEqual(native.confirmations, 1)
                XCTAssertEqual(native.pastes.count + native.replays.count, 1, "Paste is never retried")
                XCTAssertEqual(switched, switches ? ["B"] : [])
                XCTAssertEqual(coordinator.hasCycle, switches)
                XCTAssertEqual(native.finishes, 1)
                if switches { XCTAssertEqual(result, .completed(sourceID: "B")) }
                else { XCTAssertEqual(result, .failed("The app didn't accept the corrected text. Text and layout are unchanged.")) }
            }
        }
    }

    func testFreshSelectionRejectsRangeChangesButAllowsEditorsWithoutRanges() async throws {
        enum Scenario: CaseIterable { case beforeCopy, duringCopy, beforePaste, unsupported }
        for scenario in Scenario.allCases {
            let board = NSPasteboard(name: .init("QipliFreshRangeTests.\(UUID())"))
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.setString("original", forType: .string))
            let client = NativeMetadataClient()
            if scenario != .unsupported { client.selectedRange = CFRange(location: 1, length: 3) }
            let moved = CFRange(location: 4, length: 3)
            var copies = 0
            var pastes = 0
            let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
                frontmostPID: { 77 }, postEvent: { event, _, _ in
                    guard event.type == .keyUp else { return }
                    switch event.getIntegerValueField(.keyboardEventKeycode) {
                    case Int64(kVK_ANSI_C):
                        copies += 1
                        board.clearContents()
                        XCTAssertTrue(board.setString("abc", forType: .string))
                        if scenario == .duringCopy { client.selectedRange = moved }
                    case Int64(kVK_ANSI_V): pastes += 1
                    default: XCTFail("Unexpected event")
                    }
                })
            native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
            _ = try await native.prepare(pid: 77)
            if scenario == .beforeCopy { client.selectedRange = moved }
            do {
                let copied = try await native.copySelection(pid: 77, isFresh: { true })
                XCTAssertEqual(copied, "abc")
                if scenario == .beforePaste { client.selectedRange = moved }
                try await native.pasteSelection("xyz", pid: 77, isFresh: { true })
                XCTAssertEqual(scenario, .unsupported)
            } catch {
                XCTAssertNotEqual(scenario, .unsupported)
                XCTAssertEqual(error as? CorrectionAXError, .verification)
            }
            XCTAssertEqual(copies, scenario == .beforeCopy ? 0 : 1)
            XCTAssertEqual(pastes, scenario == .unsupported ? 1 : 0)
            await native.finish()
            XCTAssertEqual(board.string(forType: .string), "original")
        }
    }

    func testNativePasteConfirmationObservesTheCaretAfterInsertedText() async throws {
        enum Editor { case applies, ignoresPaste, hidesRange, losesFocusAccess, inputChanges }
        for behavior in [Editor.applies, .ignoresPaste, .hidesRange, .losesFocusAccess, .inputChanges] {
            let board = NSPasteboard(name: .init("QipliPasteConfirmationTests.\(UUID())"))
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.setString("synthetic original clipboard", forType: .string))
            let editor = NSTextView()
            editor.string = "before ghbdtn after"
            editor.setSelectedRange(NSRange(location: 7, length: 6))
            let client = NativeMetadataClient()
            client.selectedRange = CFRange(location: 7, length: 6)
            var fresh = true
            let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
                frontmostPID: { 77 }, postEvent: { event, _, delivery in
                    guard event.type == .keyUp else { return }
                    switch event.getIntegerValueField(.keyboardEventKeycode) {
                    case Int64(kVK_ANSI_C):
                        XCTAssertEqual(delivery, .process)
                        board.clearContents()
                        XCTAssertTrue(board.setString((editor.string as NSString).substring(with: editor.selectedRange()), forType: .string))
                    case Int64(kVK_ANSI_V):
                        XCTAssertEqual(delivery, .inputStream)
                        switch behavior {
                        case .ignoresPaste: break
                        case .hidesRange: client.selectedRange = nil
                        case .losesFocusAccess: client.focusedStatus = .cannotComplete
                        case .inputChanges: fresh = false
                        case .applies:
                            editor.insertText(board.string(forType: .string)!, replacementRange: editor.selectedRange())
                            client.selectedRange = CFRange(location: editor.selectedRange().location, length: editor.selectedRange().length)
                        }
                    default: XCTFail("Unexpected input")
                    }
                })
            native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
            _ = try await native.prepare(pid: 77)
            let copied = try await native.copySelection(pid: 77, isFresh: { true })
            XCTAssertEqual(copied, "ghbdtn")
            try await native.pasteSelection("привет", pid: 77, isFresh: { fresh })
            let began = ContinuousClock.now
            do {
                let confirmation = try await native.confirmPaste(pid: 77, isFresh: { fresh })
                switch behavior {
                case .applies:
                    XCTAssertEqual(confirmation, .confirmed)
                    XCTAssertEqual(editor.string, "before привет after")
                case .ignoresPaste:
                    XCTAssertEqual(confirmation, .notApplied)
                    XCTAssertGreaterThanOrEqual(ContinuousClock.now - began, NativeLayoutCorrectionTransport.pasteConfirmationDeadline)
                case .hidesRange, .losesFocusAccess: XCTAssertEqual(confirmation, .unverifiable)
                case .inputChanges: XCTFail("A changed input context must stay stale")
                }
            } catch {
                XCTAssertEqual(behavior, .inputChanges)
                XCTAssertEqual(error as? CorrectionAXError, .stale)
            }
            await native.finish()
            XCTAssertEqual(board.string(forType: .string), "synthetic original clipboard")
        }
    }

    func testPanelTargetUsesTheFrontmostLedgerForTheTypedWord() async {
        for (wordPID, replays) in [(pid_t?(50), 1), (nil, 0)] {
            let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
            typed(ledger, pid: 50) // recorded while the panel owner was not frontmost
            let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
            let result = await withCheckedContinuation { continuation in
                coordinator.handleTrigger(targetPID: 77, wordPID: wordPID, sources: sources, currentSourceID: "A", mayRun: true) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertEqual(native.replays.count, replays)
            if replays == 1 { XCTAssertEqual(result, .completed(sourceID: "B")) }
        }
    }

    func testWordSelectionIsProvedByCopiedTextWhenTheEditorReportsOtherRanges() async throws {
        enum Editor: CaseIterable { case offsetRanges, lateKeys, pausesMidSelection, dropsKeys }
        for behavior in Editor.allCases {
            let board = NSPasteboard(name: .init("QipliSettledSelectionTests.\(UUID())"))
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.setString("synthetic original clipboard", forType: .string))
            let original = "ghbdtn", replacement = "привет"
            let editor = NSTextView()
            editor.string = "before " + original
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            let client = NativeMetadataClient()
            client.selectedRange = CFRange(location: editor.selectedRange().location, length: 0)
            var arrows = 0
            let observations = OSAllocatedUnfairLock(initialState: [DiagnosticDetails]())
            func report() {
                let range = editor.selectedRange()
                // An editor whose AX offsets differ from the UTF-16 selection but keep its length.
                client.selectedRange = behavior == .offsetRanges && range.length > 0
                    ? CFRange(location: range.location + 1, length: range.length)
                    : CFRange(location: range.location, length: range.length)
            }
            let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
                frontmostPID: { 77 }, postEvent: { event, _, _ in
                    guard event.type == .keyUp else { return }
                    switch event.getIntegerValueField(.keyboardEventKeycode) {
                    case Int64(kVK_LeftArrow):
                        arrows += 1
                        if behavior == .dropsKeys && arrows > original.count - 2 { return }
                        if behavior == .pausesMidSelection && arrows > original.count / 2 {
                            // Notion after a paste: half the keys, then a pause longer than the quiet period.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                editor.moveLeftAndModifySelection(nil); report()
                            }
                        } else if behavior == .lateKeys {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                                editor.moveLeftAndModifySelection(nil); report()
                            }
                        } else { editor.moveLeftAndModifySelection(nil); report() }
                    case Int64(kVK_ANSI_C):
                        board.clearContents()
                        XCTAssertTrue(board.setString((editor.string as NSString).substring(with: editor.selectedRange()), forType: .string))
                    case Int64(kVK_ANSI_V):
                        editor.insertText(board.string(forType: .string)!, replacementRange: editor.selectedRange())
                        report()
                    default: XCTFail("Unexpected input")
                    }
                })
            native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
            native.setTrace(CorrectionDiagnosticTrace { stage, reason, details in
                if stage == .selection, reason == .observed, let details {
                    observations.withLock { $0.append(details) }
                }
            })
            _ = try await native.prepare(pid: 77)
            do {
                try await native.replay(originalText: original, text: replacement, pid: 77, isFresh: { true })
                XCTAssertNotEqual(behavior, .dropsKeys)
                XCTAssertEqual(editor.string, "before " + replacement)
            } catch {
                XCTAssertEqual(behavior, .dropsKeys, "Unexpected failure: \(error)")
                XCTAssertEqual(error as? CorrectionAXError, .verification)
                XCTAssertEqual(editor.string, "before " + original)
            }
            let trail = observations.withLock { $0 }
            XCTAssertFalse(trail.isEmpty)
            XCTAssertTrue(trail.allSatisfy { $0.rangeLocation == 7 && $0.rangeLength == original.utf16.count })
            if behavior == .offsetRanges { XCTAssertEqual(trail.last?.matches, false) }
            await native.finish()
            XCTAssertEqual(board.string(forType: .string), "synthetic original clipboard")
        }
    }

    func testTerminalDiagnosticsIdentifyTargetApplication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QipliTargetIdentityTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: LocalDiagnostics.preferenceKey)
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let logger = LocalDiagnostics(defaults: defaults, directory: root)
        let context = DiagnosticDetails(targetKind: .other, targetBundleID: "com.example.editor")
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger)
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger,
            selectSource: { _ in true }, diagnostics: logger)
        let result = await trigger(coordinator, context: context)
        XCTAssertEqual(result, .completed(sourceID: "B"))
        let emptyLedgerCoordinator = LayoutCorrectionCoordinator(transport: FakeNativeCorrection(),
            ledger: CorrectionInputLedger(), selectSource: { _ in true }, diagnostics: logger)
        if case .failed = await trigger(emptyLedgerCoordinator, context: context) {} else { XCTFail() }
        logger.flush()
        let rows = try Data(contentsOf: root.appendingPathComponent("diagnostics-0.jsonl")).split(separator: 10)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = try rows.map { try decoder.decode(DiagnosticRecord.self, from: Data($0)) }
        let triggerRecord = try XCTUnwrap(records.first { $0.stage == .trigger })
        XCTAssertEqual(triggerRecord.details?.targetBundleID, "com.example.editor")
        let word = try XCTUnwrap(records.first { $0.stage == .wordProof && $0.reason == .started }?.details)
        XCTAssertEqual(word.wordUnits, 1)
        XCTAssertEqual(word.trailingSpaces, 0)
        XCTAssertNotNil(word.wordAgeMilliseconds)
        let mapping = try XCTUnwrap(records.first { $0.stage == .mapping && $0.reason == .passed }?.details)
        XCTAssertEqual(mapping.sourceCount, 3)
        XCTAssertEqual(mapping.sourceIndex, 0)
        XCTAssertEqual(mapping.destinationIndex, 1)
        let terminals = records.filter { $0.stage == .finished }
        XCTAssertEqual(terminals.count, 2)
        for terminal in terminals {
            XCTAssertEqual(terminal.details?.targetKind, .other)
            XCTAssertEqual(terminal.details?.targetBundleID, "com.example.editor")
        }
        XCTAssertEqual(terminals.first?.reason, .completed)
        XCTAssertEqual(terminals.last?.reason, .unavailable)
        XCTAssertEqual(terminals.last?.details?.lastFailure?.stage, .wordProof)
    }

    func testTerminalRecordKeepsWordLossCause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QipliWordLossTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: LocalDiagnostics.preferenceKey)
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let logger = LocalDiagnostics(defaults: defaults, directory: root)
        let ledger = CorrectionInputLedger()
        typed(ledger)
        ledger.resetWordMetadata(reason: .mouseDown)
        let coordinator = LayoutCorrectionCoordinator(transport: FakeNativeCorrection(), ledger: ledger,
            selectSource: { _ in true }, diagnostics: logger)
        if case .failed = await trigger(coordinator) {} else { XCTFail("Lost word admitted") }
        logger.flush()
        let rows = try Data(contentsOf: root.appendingPathComponent("diagnostics-0.jsonl")).split(separator: 10)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = try rows.map { try decoder.decode(DiagnosticRecord.self, from: Data($0)) }
        let proof = try XCTUnwrap(records.first { $0.stage == .wordProof && $0.reason == .wordMissing })
        XCTAssertEqual(proof.details?.wordReset, .mouseDown)
        XCTAssertNotNil(proof.details?.wordResetAgeMilliseconds)
        let failure = try XCTUnwrap(records.last { $0.stage == .finished }?.details?.lastFailure)
        XCTAssertEqual(failure.stage, .wordProof)
        XCTAssertEqual(failure.wordReset, .mouseDown)
        XCTAssertNotNil(failure.wordResetAgeMilliseconds)
    }

    func testCompetingOwnerDeniesBeforeNativeService() async {
        let native = FakeNativeCorrection()
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: CorrectionInputLedger())
        if case .denied = await trigger(coordinator, mayRun: false) {} else { XCTFail() }
        XCTAssertEqual(native.prepared, 0)
    }

    func testCycleIsReleasedAutomaticallyAtIdleTTL() async throws {
        let native = FakeNativeCorrection(), ledger = CorrectionInputLedger()
        typed(ledger)
        let coordinator = LayoutCorrectionCoordinator(transport: native, ledger: ledger, selectSource: { _ in true })
        _ = await trigger(coordinator); XCTAssertTrue(coordinator.hasCycle)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while coordinator.hasCycle && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(coordinator.hasCycle)
    }

    private func nativeTransport(_ board: NSPasteboard, selection: Bool = false,
                                 onPaste: @escaping () -> Void = {}) -> NativeLayoutCorrectionTransport {
        let client = NativeMetadataClient()
        let editor = NSTextView()
        editor.string = "synthetic selection"
        editor.setSelectedRange(selection ? NSRange(location: 0, length: editor.string.utf16.count)
                                          : NSRange(location: editor.string.utf16.count, length: 0))
        client.selectedRange = CFRange(location: editor.selectedRange().location, length: editor.selectedRange().length)
        let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
            frontmostPID: { 77 }, postEvent: { event, pid, delivery in
                XCTAssertEqual(pid, 77)
                XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), SyntheticEventMarker.sourceUserData)
                XCTAssertEqual(delivery, event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_V)
                    ? .inputStream : .process)
                guard event.type == .keyUp else { return }
                switch event.getIntegerValueField(.keyboardEventKeycode) {
                case Int64(kVK_LeftArrow):
                    XCTAssertEqual(event.flags, .maskShift)
                    editor.moveLeftAndModifySelection(nil)
                    client.selectedRange = CFRange(location: editor.selectedRange().location, length: editor.selectedRange().length)
                case Int64(kVK_ANSI_C):
                    board.clearContents()
                    XCTAssertTrue(board.setString((editor.string as NSString).substring(with: editor.selectedRange()), forType: .string))
                case Int64(kVK_ANSI_V): onPaste()
                default: break
                }
            })
        native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
        return native
    }

    private func dispatchNativePaste(_ native: NativeLayoutCorrectionTransport, selection: Bool) async throws {
        _ = try await native.prepare(pid: 77)
        if selection {
            let copied = try await native.copySelection(pid: 77, isFresh: { true })
            XCTAssertEqual(copied, "synthetic selection")
            try await native.pasteSelection("synthetic replacement", pid: 77, isFresh: { true })
        } else {
            try await native.replay(originalText: "synthetic selection", text: "synthetic replacement", pid: 77, isFresh: { true })
        }
    }

    func testNativeSelectionAndWordPasteReturnBeforeGraceAndRestoreOriginalRepresentations() async throws {
        for selection in [false, true] {
            let board = NSPasteboard(name: .init("QipliNativeGraceTests.\(UUID())"))
            defer { board.releaseGlobally() }
            let first = NSPasteboardItem(), second = NSPasteboardItem()
            first.setString("synthetic original", forType: .string)
            first.setData(Data([1, 2, 3]), forType: .init("org.qipli.synthetic-test"))
            second.setString("synthetic second", forType: .string)
            XCTAssertTrue(board.writeObjects([first, second]))
            var returnedFromPaste = false, finished = false
            let returnedBeforeQueuedWork = expectation(description: "dispatch returns without clipboard grace")
            let native = nativeTransport(board, selection: selection) {
                DispatchQueue.main.async {
                    XCTAssertTrue(returnedFromPaste, "Paste must return before yielding for clipboard grace")
                    returnedBeforeQueuedWork.fulfill()
                }
            }
            let held = expectation(description: "temporary clipboard retained while finish is suspended")
            let observeGrace: @MainActor @Sendable () -> Void = {
                XCTAssertFalse(finished)
                XCTAssertEqual(board.string(forType: .string), "synthetic replacement")
                held.fulfill()
            }
            native.setTrace(CorrectionDiagnosticTrace { stage, reason, _ in
                if stage == .clipboardLease && reason == .restoreDeferred {
                    DispatchQueue.main.async(execute: observeGrace)
                }
            })
            try await dispatchNativePaste(native, selection: selection)
            returnedFromPaste = true
            let began = DispatchTime.now().uptimeNanoseconds
            await native.finish()
            finished = true
            XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - began, 250_000_000)
            await fulfillment(of: [returnedBeforeQueuedWork, held], timeout: 2)
            let restored = try XCTUnwrap(board.pasteboardItems)
            XCTAssertEqual(restored.count, 2)
            XCTAssertEqual(restored.first?.string(forType: .string), "synthetic original")
            XCTAssertEqual(restored.first?.data(forType: .init("org.qipli.synthetic-test")), Data([1, 2, 3]))
            XCTAssertEqual(restored.last?.string(forType: .string), "synthetic second")
            let restoredCount = board.changeCount
            await native.finish()
            XCTAssertEqual(board.changeCount, restoredCount, "Repeated cleanup must not write again")
        }
    }

    func testNativeFinishCancellationDoesNotShortenGraceOrOverwriteExternalCopy() async throws {
        for cancelBeforeStart in [false, true] {
            for externalCopy in [false, true] {
                let board = NSPasteboard(name: .init("QipliNativeCancellationTests.\(UUID())"))
                defer { board.releaseGlobally() }
                XCTAssertTrue(board.setString("synthetic original", forType: .string))
                let native = nativeTransport(board)
                try await dispatchNativePaste(native, selection: false)
                var finished = false, finishTask: Task<Void, Never>?
                var externalCount: Int?
                let observed = expectation(description: "observe and cancel suspended real finish")
                let observeGrace: @MainActor @Sendable () -> Void = {
                    XCTAssertFalse(finished)
                    XCTAssertEqual(board.string(forType: .string), "synthetic replacement")
                    if !cancelBeforeStart { finishTask?.cancel() }
                    if externalCopy {
                        board.clearContents()
                        XCTAssertTrue(board.setString("synthetic newer copy", forType: .string))
                        externalCount = board.changeCount
                    }
                    observed.fulfill()
                }
                native.setTrace(CorrectionDiagnosticTrace { stage, reason, _ in
                    if stage == .clipboardLease && reason == .restoreDeferred {
                        DispatchQueue.main.async(execute: observeGrace)
                    }
                })
                let completed = expectation(description: "cleanup completed despite cancellation")
                finishTask = Task {
                    let began = DispatchTime.now().uptimeNanoseconds
                    await native.finish()
                    XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - began, 250_000_000)
                    finished = true
                    completed.fulfill()
                }
                if cancelBeforeStart { finishTask?.cancel() }
                await fulfillment(of: [observed, completed], timeout: 3)
                XCTAssertTrue(finishTask?.isCancelled == true)
                XCTAssertTrue(finished)
                XCTAssertEqual(board.string(forType: .string), externalCopy ? "synthetic newer copy" : "synthetic original")
                if let externalCount { XCTAssertEqual(board.changeCount, externalCount) }
            }
        }
    }

    func testPreviousTextReplacementPreservesTextUntilOneVerifiedPaste() async throws {
        enum Failure: CaseIterable {
            case none, accessLostAfterSelection, copyMismatch, rangeChangedAfterCopy
            case focusChangedAfterCopy, externalCopy, inputChanged, copyTimeout
        }
        for failure in Failure.allCases {
            let board = NSPasteboard(name: .init("QipliNativeReplacementTests.\(UUID())"))
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.setString("synthetic original clipboard", forType: .string))
            let original = "ghbdtn   ", replacement = "привет   "
            let editor = NSTextView()
            let seed = "before " + original + " after"
            editor.string = seed
            editor.setSelectedRange(NSRange(location: 7 + original.utf16.count, length: 0))
            let client = NativeMetadataClient()
            client.selectedRange = CFRange(location: editor.selectedRange().location, length: 0)
            var keys: [Int64] = [], fresh = true
            let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
                frontmostPID: { 77 }, postEvent: { event, _, _ in
                    XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), SyntheticEventMarker.sourceUserData)
                    guard event.type == .keyUp else { return }
                    let key = event.getIntegerValueField(.keyboardEventKeycode)
                    keys.append(key)
                    switch key {
                    case Int64(kVK_LeftArrow):
                        XCTAssertEqual(event.flags, .maskShift)
                        editor.moveLeftAndModifySelection(nil)
                        client.selectedRange = CFRange(location: editor.selectedRange().location, length: editor.selectedRange().length)
                        if editor.selectedRange().length == original.utf16.count {
                            if failure == .accessLostAfterSelection { client.focusedStatus = .cannotComplete }
                            if failure == .inputChanged { fresh = false }
                        }
                    case Int64(kVK_ANSI_C):
                        if failure == .copyTimeout { break }
                        let copied = (editor.string as NSString).substring(with: editor.selectedRange())
                        board.clearContents()
                        XCTAssertTrue(board.setString(failure == .copyMismatch ? "different" : copied, forType: .string))
                        if failure == .rangeChangedAfterCopy { client.selectedRange = CFRange(location: 0, length: original.utf16.count) }
                        if failure == .focusChangedAfterCopy { client.focusedElement = AXUIElementCreateSystemWide() }
                    case Int64(kVK_ANSI_V):
                        editor.insertText(board.string(forType: .string)!, replacementRange: editor.selectedRange())
                    default: XCTFail("Unexpected input during replacement")
                    }
                })
            native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
            let publishExternalCopy: @MainActor @Sendable () -> Void = {
                board.clearContents()
                XCTAssertTrue(board.setString("synthetic newer copy", forType: .string))
            }
            native.setTrace(CorrectionDiagnosticTrace { stage, reason, details in
                if failure == .externalCopy, stage == .validation, reason == .passed,
                   details?.check == .expectedTextMatches {
                    MainActor.assumeIsolated { publishExternalCopy() }
                }
            })
            _ = try await native.prepare(pid: 77)
            do {
                try await native.replay(originalText: original, text: replacement, pid: 77, isFresh: { fresh })
                XCTAssertEqual(failure, .none)
            } catch {
                XCTAssertNotEqual(failure, .none, "Unexpected replacement failure: \(error)")
            }
            XCTAssertFalse(keys.contains(Int64(kVK_Delete)))
            XCTAssertEqual(keys.filter { $0 == Int64(kVK_ANSI_V) }.count, failure == .none ? 1 : 0)
            XCTAssertEqual(native.mutationBegan, failure == .none)
            XCTAssertEqual(editor.string, failure == .none ? "before " + replacement + " after" : seed)
            await native.finish()
            XCTAssertEqual(board.string(forType: .string),
                           failure == .externalCopy ? "synthetic newer copy" : "synthetic original clipboard")
        }
    }

    func testPreviousTextReplacementUsesUTF16RangesAndNativeGraphemeSelection() async throws {
        let original = "A👨‍👩‍👧‍👦e\u{301}  "
        let replacement = "B👩🏽‍💻é  "
        let board = NSPasteboard(name: .init("QipliNativeGraphemeTests.\(UUID())"))
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("synthetic clipboard", forType: .string))
        let editor = NSTextView()
        editor.string = "prefix " + original + " suffix"
        editor.setSelectedRange(NSRange(location: 7 + original.utf16.count, length: 0))
        let client = NativeMetadataClient()
        client.selectedRange = CFRange(location: editor.selectedRange().location, length: 0)
        var pastes = 0
        let native = NativeLayoutCorrectionTransport(pasteboard: board, axClient: client,
            frontmostPID: { 77 }, postEvent: { event, _, _ in
                guard event.type == .keyUp else { return }
                switch event.getIntegerValueField(.keyboardEventKeycode) {
                case Int64(kVK_LeftArrow):
                    editor.moveLeftAndModifySelection(nil)
                    client.selectedRange = CFRange(location: editor.selectedRange().location, length: editor.selectedRange().length)
                case Int64(kVK_ANSI_C):
                    board.clearContents()
                    XCTAssertTrue(board.setString((editor.string as NSString).substring(with: editor.selectedRange()), forType: .string))
                case Int64(kVK_ANSI_V):
                    pastes += 1
                    editor.insertText(board.string(forType: .string)!, replacementRange: editor.selectedRange())
                default: XCTFail("Unexpected input")
                }
            })
        native.configurePasteboard(registerSelfWrite: { _ in }, beginCopy: {}, endCopy: {})
        _ = try await native.prepare(pid: 77)
        try await native.replay(originalText: original, text: replacement, pid: 77, isFresh: { true })
        XCTAssertEqual(editor.string, "prefix " + replacement + " suffix")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 7 + replacement.utf16.count, length: 0))
        XCTAssertEqual(pastes, 1)
        await native.finish()
        XCTAssertEqual(board.string(forType: .string), "synthetic clipboard")
    }

    func testUnicodeChunksPreserveSurrogatesAndCombiningCharacters() {
        let text = String(repeating: "a😀e\u{301}", count: 30)
        let chunks = NativeLayoutCorrectionTransport.unicodeChunks(text)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.utf16.count <= 20 })
        XCTAssertTrue(chunks.allSatisfy { !$0.hasPrefix("\u{301}") })
    }
}
