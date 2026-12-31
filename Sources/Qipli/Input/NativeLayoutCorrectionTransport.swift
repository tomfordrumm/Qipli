import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// The application that owns keyboard focus (D-066). Non-activating panels such as
/// Raycast or Spotlight take key focus without becoming the frontmost application,
/// so the frontmost application alone names the wrong correction target.
enum CorrectionTargetResolver {
    struct Target: Equatable {
        let pid: pid_t
        let bundleIdentifier: String?
        /// The frontmost application; the typed-word ledger is keyed by it.
        let frontmostPID: pid_t
        var isPanelOwner: Bool { pid != frontmostPID }
    }

    static func current() -> Target {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontmost?.processIdentifier ?? 0
        guard let focused = focusedApplicationPID(), focused != frontmostPID else {
            return Target(pid: frontmostPID, bundleIdentifier: frontmost?.bundleIdentifier, frontmostPID: frontmostPID)
        }
        return Target(pid: focused, bundleIdentifier: NSRunningApplication(processIdentifier: focused)?.bundleIdentifier,
                      frontmostPID: frontmostPID)
    }

    /// System-wide AX focused application, bounded by a short messaging timeout.
    /// Any failure falls back to the frontmost application.
    static func focusedApplicationPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(system, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(unsafeBitCast(value, to: AXUIElement.self), &pid) == .success, pid > 0 else { return nil }
        return pid
    }
}

/// How a synthetic key reaches the target. Copy and selection keys go straight
/// to the target process; Paste enters the ordinary input stream like a
/// keyboard, the same way History paste does (D-065).
enum CorrectionEventDelivery: Equatable { case process, inputStream }

/// Observed effect of the dispatched Paste on the AX selected range.
enum CorrectionPasteConfirmation: Equatable {
    case confirmed     // caret right after the inserted text
    case notApplied    // the replaced selection is still selected
    case moved         // the range changed, but not to the expected caret
    case unverifiable  // no readable range, so the result cannot be observed
}

/// Native replacement verifies selection metadata and native Copy before inserting.
@MainActor
protocol LayoutCorrectionTransport: AnyObject {
    var mutationBegan: Bool { get }
    func prepare(pid: pid_t) async throws -> Bool? // true only when AX reports an empty selection
    func copySelection(pid: pid_t, isFresh: () -> Bool) async throws -> String?
    func pasteSelection(_ text: String, pid: pid_t, isFresh: () -> Bool) async throws
    func replay(originalText: String, text: String, pid: pid_t, isFresh: () -> Bool) async throws
    /// Waits for the dispatched Paste to show in the AX selected range. Throws only
    /// when the target or correction context changed; unreadable AX is `unverifiable`.
    func confirmPaste(pid: pid_t, isFresh: () -> Bool) async throws -> CorrectionPasteConfirmation
    func finish() async
    func setTrace(_ trace: CorrectionDiagnosticTrace?)
}

@MainActor
final class NativeLayoutCorrectionTransport: LayoutCorrectionTransport {
    enum ReplayMethod { case unicode, paste }
    private let replayMethod: ReplayMethod
    private let axClient: any CorrectionAXClient
    private let frontmostPID: () -> pid_t?
    private let postEvent: (CGEvent, pid_t, CorrectionEventDelivery) -> Void
    private struct PendingPaste { let before: CFRange; let caret: Int }
    private var pendingPaste: PendingPaste?
    static let pasteConfirmationDeadline: Duration = .milliseconds(500)
    static let pasteSettleQuiet: Duration = .milliseconds(60)
    private struct Focus: @unchecked Sendable {
        let element: AXUIElement
        let selection: CFRange?
        var selectionEmpty: Bool? { selection.map { $0.length == 0 } }
    }
    private var focus: Focus?
    private var copiedRange: CFRange?
    private let pasteboard: NSPasteboard
    private var registerSelfWrite: ((Int) -> Void)?
    private var beginCopyObservation: (() -> Void)?
    private var endCopyObservation: (() -> Void)?
    private var lease: CorrectionClipboardLease?
    private var trace: CorrectionDiagnosticTrace?
    private var pasteDispatched = false
    private(set) var mutationBegan = false

    init(pasteboard: NSPasteboard = .general, replayMethod: ReplayMethod = .paste,
         axClient: any CorrectionAXClient = SystemCorrectionAXClient(),
         frontmostPID: @escaping () -> pid_t? = { CorrectionTargetResolver.current().pid },
         postEvent: @escaping (CGEvent, pid_t, CorrectionEventDelivery) -> Void = { event, pid, delivery in
             switch delivery {
             case .process: event.postToPid(pid)
             case .inputStream: event.post(tap: .cghidEventTap)
             }
         }) {
        self.pasteboard = pasteboard; self.replayMethod = replayMethod
        self.axClient = axClient; self.frontmostPID = frontmostPID; self.postEvent = postEvent
    }

    func configurePasteboard(registerSelfWrite: @escaping (Int) -> Void,
                             beginCopy: @escaping () -> Void, endCopy: @escaping () -> Void) {
        self.registerSelfWrite = registerSelfWrite
        beginCopyObservation = beginCopy; endCopyObservation = endCopy
    }
    func setTrace(_ trace: CorrectionDiagnosticTrace?) { self.trace = trace }

    func prepare(pid: pid_t) async throws -> Bool? {
        mutationBegan = false; pendingPaste = nil; copiedRange = nil
        try check(pid: pid, isFresh: { true }, step: .admission)
        // A single metadata preflight on the AX worker. No text reads or settable checks.
        let diagnosticTrace = trace, client = axClient
        let context: Focus = try await withCheckedThrowingContinuation { continuation in
            CorrectionAXWorker.queue.async {
                do { continuation.resume(returning: try Self.textFieldContext(pid: pid, client: client, trace: diagnosticTrace)) }
                catch { continuation.resume(throwing: error) }
            }
        }
        focus = context
        return context.selectionEmpty
    }

    nonisolated static func textFieldMetadata(pid: pid_t, client: any CorrectionAXClient = SystemCorrectionAXClient(),
                                               trace: CorrectionDiagnosticTrace? = nil) throws -> Bool? {
        try textFieldContext(pid: pid, client: client, trace: trace).selectionEmpty
    }

    nonisolated private static func textFieldContext(pid: pid_t, client: any CorrectionAXClient = SystemCorrectionAXClient(),
                                               trace: CorrectionDiagnosticTrace? = nil, step: DiagnosticStep = .admission) throws -> Focus {
        let app = AXUIElementCreateApplication(pid)
        _ = client.timeout(app, 0.15)
        func attribute(_ element: AXUIElement, _ name: String, _ diagnostic: DiagnosticAXAttribute) throws -> CFTypeRef? {
            let began = DispatchTime.now().uptimeNanoseconds
            let (status, value) = client.copyAttribute(element, name as CFString)
            trace?(.ax, [.success, .attributeUnsupported, .noValue].contains(status) ? .passed : .axFailure,
                DiagnosticDetails(step: step, api: .copyAttribute, attribute: diagnostic,
                    axError: status.rawValue, callMicroseconds: (DispatchTime.now().uptimeNanoseconds &- began) / 1_000))
            if status == .attributeUnsupported || status == .noValue { return nil }
            guard status == .success else { throw CorrectionAXError.unavailable }
            return value
        }
        guard let raw = try attribute(app, kAXFocusedUIElementAttribute, .focusedElement),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw CorrectionAXError.unavailable }
        let element = unsafeBitCast(raw, to: AXUIElement.self)
        _ = client.timeout(element, 0.15)
        let (pidStatus, elementPID) = client.pid(element)
        guard pidStatus == .success, elementPID == pid else {
            trace?(.admission, .stale, DiagnosticDetails(step: step, api: .getPID,
                check: .targetProcess, axError: pidStatus.rawValue, matches: false))
            throw CorrectionAXError.stale
        }
        guard let role = try attribute(element, kAXRoleAttribute, .role) as? String else { throw CorrectionAXError.unsupported }
        let subrole = try attribute(element, kAXSubroleAttribute, .subrole) as? String
        guard role != kAXSecureTextFieldSubrole as String, subrole != kAXSecureTextFieldSubrole as String else {
            trace?(.admission, .secureInput); throw CorrectionAXError.unsupported
        }
        // AXEditable is optional for known text roles. Its absence/timeout must
        // not reintroduce a capability prerequisite; an explicit false still refuses.
        let editableValue = (try? attribute(element, "AXEditable", .editable)) as? Bool
        if editableValue == false {
            trace?(.admission, .unsupported, DiagnosticDetails(step: step, check: .fieldEnabled, matches: false))
            throw CorrectionAXError.unsupported
        }
        let textRoles = [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String, "AXSearchField"]
        guard textRoles.contains(role) || editableValue == true else {
            trace?(.admission, .unsupported, DiagnosticDetails(step: step, check: .roleSupported, matches: false))
            throw CorrectionAXError.unsupported
        }
        // Missing selected-range support is allowed. Copy supplies the selection.
        // A timeout is also optional here: no text mutation relies on this metadata.
        let (rangeStatus, rangeValue) = client.copyAttribute(element, kAXSelectedTextRangeAttribute as CFString)
        guard rangeStatus == .success, let value = rangeValue, CFGetTypeID(value) == AXValueGetTypeID() else { return Focus(element: element, selection: nil) }
        var range = CFRange()
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range), range.location >= 0, range.length >= 0 else { return Focus(element: element, selection: nil) }
        return Focus(element: element, selection: range)
    }

    func copySelection(pid: pid_t, isFresh: () -> Bool) async throws -> String? {
        copiedRange = nil
        let before = try await verifyFocus(pid: pid, isFresh: isFresh)
        // A fresh selection must still be the one admitted at preflight.
        // Replay starts at a caret and intentionally selects the preceding word.
        if let admitted = focus?.selection, admitted.length > 0 {
            try verifySelection(before, equals: admitted)
        }
        try check(pid: pid, isFresh: isFresh)
        guard let registerSelfWrite, let beginCopyObservation, let endCopyObservation else { throw CorrectionAXError.unavailable }
        let transaction = try lease ?? CorrectionClipboardLease(pasteboard: pasteboard,
            registerSelfWrite: registerSelfWrite, trace: trace)
        lease = transaction
        beginCopyObservation()
        defer { endCopyObservation() }
        let emptyCount = try transaction.beginCopy()
        trace?(.nativeCopy, .started)
        try send(key: CGKeyCode(kVK_ANSI_C), flags: .maskCommand, pid: pid, isFresh: isFresh)
        let began = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - began < 200_000_000 {
            try check(pid: pid, isFresh: isFresh)
            let accepted: String?
            do { accepted = try transaction.acceptCopy(after: emptyCount) } catch CorrectionAXError.stale {
                // Another writer changed the clipboard; it is left untouched. Structure only.
                let shape = transaction.copyShape
                trace?(.nativeCopy, .stale, DiagnosticDetails(step: .selectedText, check: .clipboardOwned,
                    observedType: shape.hasText ? .string : .missing, expected: 1, observed: shape.items,
                    matches: false, iteration: shape.changes))
                throw CorrectionAXError.stale
            }
            if let text = accepted {
                let after = try await verifyFocus(pid: pid, isFresh: isFresh)
                // Copy works without AX ranges. When observable, the selection must stay put.
                if let before { try verifySelection(after, equals: before) }
                copiedRange = after
                trace?(.nativeCopy, .passed)
                return text
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Structure only: change/item counts and whether plain text existed.
        let shape = transaction.copyShape
        trace?(.nativeCopy, .unavailable, DiagnosticDetails(step: .selectedText, check: .clipboardReadable,
            observedType: shape.hasText ? .string : .missing, expected: 1, observed: shape.items,
            matches: false, iteration: shape.changes))
        transaction.restore(); lease = nil
        return nil
    }

    func pasteSelection(_ text: String, pid: pid_t, isFresh: () -> Bool) async throws {
        try await pasteSelection(text, pid: pid, requiredRange: copiedRange, isFresh: isFresh)
    }

    /// `requiredRange` is the selection that native Copy proved; it must not move before Paste.
    private func pasteSelection(_ text: String, pid: pid_t, requiredRange: CFRange?, isFresh: () -> Bool) async throws {
        let selection = try await verifyFocus(pid: pid, isFresh: isFresh)
        if let requiredRange { try verifySelection(selection, equals: requiredRange) }
        try check(pid: pid, isFresh: isFresh)
        guard let lease else { throw CorrectionAXError.unavailable }
        try lease.write(text)
        trace?(.nativePaste, .started)
        // Only a known, non-empty selection gives an observable expected caret.
        pendingPaste = selection.flatMap { before in
            before.length > 0 ? PendingPaste(before: before, caret: before.location + text.utf16.count) : nil
        }
        try send(key: CGKeyCode(kVK_ANSI_V), flags: .maskCommand, pid: pid, isFresh: isFresh,
                 mutating: true, delivery: .inputStream)
        trace?(.nativePaste, .passed, DiagnosticDetails(dispatched: true, confirmed: false))
        pasteDispatched = true
    }

    func confirmPaste(pid: pid_t, isFresh: () -> Bool) async throws -> CorrectionPasteConfirmation {
        try check(pid: pid, isFresh: isFresh, step: .waitPaste)
        guard let pending = pendingPaste else {
            trace?(.postcondition, .unavailable, DiagnosticDetails(step: .waitPaste, check: .pasteCaret))
            return .unverifiable
        }
        pendingPaste = nil
        let deadline = ContinuousClock.now.advanced(by: Self.pasteConfirmationDeadline)
        var polls = 0, last: CFRange?, lastChange = ContinuousClock.now
        func details(_ observed: CFRange?, matches: Bool) -> DiagnosticDetails {
            DiagnosticDetails(step: .waitPaste, check: .pasteCaret, rangeLocation: pending.caret, rangeLength: 0,
                selectionLocation: observed?.location, selectionLength: observed?.length, matches: matches, iteration: polls)
        }
        while true {
            polls += 1
            let observed: CFRange?
            do { observed = try await verifyFocus(pid: pid, isFresh: isFresh) }
            catch {
                // A changed target or input context stays a stale operation;
                // an AX read failure only means the paste cannot be observed.
                try check(pid: pid, isFresh: isFresh, step: .waitPaste)
                trace?(.postcondition, .unavailable, details(nil, matches: false))
                return .unverifiable
            }
            guard let current = observed else {
                trace?(.postcondition, .unavailable, details(nil, matches: false))
                return .unverifiable
            }
            if current.location == pending.caret && current.length == 0 {
                trace?(.postcondition, .passed, details(current, matches: true))
                return .confirmed
            }
            let now = ContinuousClock.now
            if current.location != last?.location || current.length != last?.length { last = current; lastChange = now }
            // Chrome and Slack can report a caret next to the expected one. A collapsed caret past
            // the start of the replaced selection that stays put is the final result; waiting
            // longer only delays the layout switch (D-068).
            if current.length == 0, current.location > pending.before.location, now - lastChange >= Self.pasteSettleQuiet {
                trace?(.postcondition, .mismatch, details(current, matches: false))
                return .moved
            }
            if now >= deadline {
                let unchanged = current.location == pending.before.location && current.length == pending.before.length
                trace?(.postcondition, unchanged ? .unchanged : .mismatch, details(current, matches: false))
                return unchanged ? .notApplied : .moved
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func replay(originalText: String, text: String, pid: pid_t, isFresh: () -> Bool) async throws {
        guard !originalText.isEmpty, originalText.utf16.count <= LayoutCorrectionLimits.maximumTextUTF16Units,
              !text.isEmpty, text.utf16.count <= LayoutCorrectionLimits.maximumTextUTF16Units else { throw CorrectionAXError.limit }
        let selectPrevious = try events(key: CGKeyCode(kVK_LeftArrow), flags: .maskShift)
        let chunks: [[CGEvent]]
        if replayMethod == .unicode {
            let unicodeChunks = Self.unicodeChunks(text)
            guard unicodeChunks.allSatisfy({ $0.utf16.count <= 20 }) else { throw CorrectionAXError.limit }
            chunks = try unicodeChunks.map { chunk in
                let pair = try events(key: 0, flags: [])
                let units = Array(chunk.utf16)
                units.withUnsafeBufferPointer { buffer in
                    for event in pair { event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress!) }
                }
                return pair
            }
        } else { chunks = [] }
        // Preserve the original clipboard once, including across the verification Copy.
        if lease == nil {
            guard let registerSelfWrite else { throw CorrectionAXError.unavailable }
            lease = try CorrectionClipboardLease(pasteboard: pasteboard,
                registerSelfWrite: registerSelfWrite, trace: trace)
        }
        let selection = try await verifyFocus(pid: pid, isFresh: isFresh)
        guard let caret = selection, caret.length == 0,
              caret.location >= originalText.utf16.count else { throw CorrectionAXError.verification }
        let expectedRange = CFRange(location: caret.location - originalText.utf16.count,
                                    length: originalText.utf16.count)
        try check(pid: pid, isFresh: isFresh)
        trace?(.selection, .started, DiagnosticDetails(step: .selectReplacement))
        for _ in originalText {
            try check(pid: pid, isFresh: isFresh)
            guard lease?.isOwned() == true else { throw CorrectionAXError.stale }
            for event in selectPrevious {
                postEvent(event, pid, .process)
                try await Task.sleep(nanoseconds: 1_500_000)
            }
        }
        // The copied text, not the AX range, proves what is selected (D-067): editors such as
        // Notion settle Shift+← late or report ranges that differ from the UTF-16 text.
        let settled = try await waitForSelection(expectedRange, pid: pid, isFresh: isFresh)
        guard let copied = try await copySelection(pid: pid, isFresh: isFresh) else {
            throw CorrectionAXError.unavailable
        }
        let matches = copied.utf16.elementsEqual(originalText.utf16)
        trace?(.validation, matches ? .passed : .mismatch,
            DiagnosticDetails(step: .selectedText, check: .expectedTextMatches, matches: matches))
        guard matches else { throw CorrectionAXError.verification }
        if replayMethod == .paste {
            try await pasteSelection(text, pid: pid, requiredRange: settled ?? copiedRange, isFresh: isFresh)
        } else {
            let selection = try await verifyFocus(pid: pid, isFresh: isFresh)
            if let required = settled ?? copiedRange { try verifySelection(selection, equals: required) }
            guard lease?.isOwned() == true else { throw CorrectionAXError.stale }
            for pair in chunks {
                try check(pid: pid, isFresh: isFresh)
                mutationBegan = true
                for event in pair { postEvent(event, pid, .process) }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            pasteDispatched = true
            trace?(.unicodePaste, .passed, DiagnosticDetails(dispatched: true, confirmed: false))
        }
    }

    static let selectionSettleDeadline: Duration = .milliseconds(500)
    static let selectionSettleQuiet: Duration = .milliseconds(60)

    /// Waits until Shift+← has settled and returns the observed range: the expected range
    /// at once; a range of the expected length that stayed unchanged for `selectionSettleQuiet`
    /// (an editor reporting other offsets); otherwise the last range at the deadline. A shorter
    /// range keeps waiting: Notion pauses mid-selection right after a paste. `nil` means the
    /// range is unreadable. Each distinct observation is traced as numbers only.
    private func waitForSelection(_ expected: CFRange, pid: pid_t, isFresh: () -> Bool) async throws -> CFRange? {
        let deadline = ContinuousClock.now.advanced(by: Self.selectionSettleDeadline)
        var polls = 0, last: CFRange?, lastChange = ContinuousClock.now, observedAny = false
        func record(_ selection: CFRange?) {
            let matches = selection?.location == expected.location && selection?.length == expected.length
            trace?(.selection, .observed, DiagnosticDetails(step: .waitSelection, check: .selectionMatches,
                rangeLocation: expected.location, rangeLength: expected.length,
                selectionLocation: selection?.location, selectionLength: selection?.length, matches: matches, iteration: polls))
        }
        while true {
            polls += 1
            let selection = try await verifyFocus(pid: pid, isFresh: isFresh)
            let changed = !observedAny || selection?.location != last?.location || selection?.length != last?.length
            if changed { record(selection); last = selection; lastChange = ContinuousClock.now; observedAny = true }
            guard let current = selection else { return nil }
            if current.location == expected.location && current.length == expected.length { return current }
            let now = ContinuousClock.now
            if now >= deadline || current.length == expected.length && now - lastChange >= Self.selectionSettleQuiet { return current }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func verifySelection(_ selection: CFRange?, equals expected: CFRange) throws {
        let matches = selection?.location == expected.location && selection?.length == expected.length
        trace?(.validation, matches ? .passed : .mismatch,
            DiagnosticDetails(step: .waitSelection, check: .selectionMatches,
                rangeLocation: expected.location, rangeLength: expected.length,
                selectionLocation: selection?.location, selectionLength: selection?.length, matches: matches))
        guard matches else { throw CorrectionAXError.verification }
    }

    nonisolated static func unicodeChunks(_ text: String) -> [String] {
        var chunks: [String] = [], chunk = ""
        // Preserve composed characters; CoreGraphics frameworks commonly accept short events best.
        for character in text {
            let next = String(character)
            if !chunk.isEmpty, chunk.utf16.count + next.utf16.count > 20 { chunks.append(chunk); chunk = "" }
            chunk += next
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    func finish() async {
        if pasteDispatched {
            trace?(.clipboardLease, .restoreDeferred, DiagnosticDetails(step: .clipboardRestore))
            // The layout is already switched. Keep the lease and operation owner
            // until the editor has had time to consume Paste. Cancellation must
            // not restore the clipboard early.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { continuation.resume() }
            }
        }
        lease?.restore(); lease = nil; focus = nil; copiedRange = nil; trace = nil; pasteDispatched = false; pendingPaste = nil
    }

    @discardableResult
    private func verifyFocus(pid: pid_t, isFresh: () -> Bool) async throws -> CFRange? {
        try check(pid: pid, isFresh: isFresh)
        guard let expected = focus else { throw CorrectionAXError.stale }
        let diagnosticTrace = trace, client = axClient
        let selection: CFRange? = try await withCheckedThrowingContinuation { continuation in
            CorrectionAXWorker.queue.async {
                do {
                    let selection = try Self.validateFocusedElement(expected.element, pid: pid, client: client, trace: diagnosticTrace)
                    continuation.resume(returning: selection)
                }
                catch { continuation.resume(throwing: error) }
            }
        }
        try check(pid: pid, isFresh: isFresh)
        return selection
    }

    @discardableResult
    nonisolated static func validateFocusedElement(_ expected: AXUIElement, pid: pid_t,
                                                   client: any CorrectionAXClient = SystemCorrectionAXClient(),
                                                   trace: CorrectionDiagnosticTrace? = nil) throws -> CFRange? {
        let current = try textFieldContext(pid: pid, client: client, trace: trace, step: .verifyContext)
        guard CFEqual(expected, current.element) else {
            trace?(.validation, .stale, DiagnosticDetails(step: .verifyContext, check: .elementMatches, matches: false))
            throw CorrectionAXError.stale
        }
        return current.selection
    }

    private func check(pid: pid_t, isFresh: () -> Bool, step: DiagnosticStep = .preDispatchValidation) throws {
        guard axClient.isTrusted() else {
            trace?(.validation, .permissionDenied, DiagnosticDetails(step: step, check: .permission, matches: false))
            throw CorrectionAXError.unsupported
        }
        guard !axClient.isSecureInput() else {
            trace?(.validation, .secureInput, DiagnosticDetails(step: step, check: .secureInput, matches: false))
            throw CorrectionAXError.unsupported
        }
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              frontmostPID() == pid else {
            trace?(.validation, .stale, DiagnosticDetails(step: step, check: .targetProcess, matches: false))
            throw CorrectionAXError.stale
        }
        guard isFresh() else { throw CorrectionAXError.stale }
    }
    private func events(key: CGKeyCode, flags: CGEventFlags) throws -> [CGEvent] {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { throw CorrectionAXError.unavailable }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventMarker.sourceUserData)
        }
        return [down, up]
    }
    private func send(key: CGKeyCode, flags: CGEventFlags, pid: pid_t, isFresh: () -> Bool,
                      mutating: Bool = false, delivery: CorrectionEventDelivery = .process) throws {
        let pair = try events(key: key, flags: flags)
        try check(pid: pid, isFresh: isFresh)
        if mutating { mutationBegan = true }
        for event in pair { postEvent(event, pid, delivery) }
    }
}
