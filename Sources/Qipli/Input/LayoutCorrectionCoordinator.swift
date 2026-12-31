import Foundation

enum LayoutCorrectionOutcome: Equatable, Sendable {
    /// Paste dispatched, not refuted by the AX caret check (D-065), and the input source was confirmed.
    case completed(sourceID: String)
    case denied(String)
    case failed(String)
}

@MainActor
final class LayoutCorrectionCoordinator {
    private enum SelectionCopyError: Error { case unavailable }
    private struct Cycle {
        let pid: pid_t
        let seed: String
        let keys: [CorrectionPhysicalKey]?
        let origin: String
        let sourceIDs: [String]
        let began: UInt64
        var current: String
        var inserted: String
        var lastUsed: UInt64
    }
    private let transport: LayoutCorrectionTransport
    private let ledger: CorrectionInputLedger
    private let diagnostics: LocalDiagnostics?
    private let selectSource: ((String) -> Bool)?
    private var cycle: Cycle?
    private var generation: UInt64 = 0
    /// Changes only when the target, source, settings or listener changes, not on user input.
    private var contextGeneration: UInt64 = 0
    private var operationID: UUID?
    private var observedIDs: [String] = []
    private var observedSource: String?
    weak var sourceCatalog: LayoutCorrectionSourceCatalog?

    init(transport: LayoutCorrectionTransport, ledger: CorrectionInputLedger,
         selectSource: ((String) -> Bool)? = nil, diagnostics: LocalDiagnostics? = nil) {
        self.transport = transport; self.ledger = ledger; self.selectSource = selectSource; self.diagnostics = diagnostics
    }
    var hasCycle: Bool { cycle != nil }
    var isOperationActive: Bool { operationID != nil }
    func invalidate(reason: DiagnosticWordReset) {
        generation &+= 1; contextGeneration &+= 1; cycle = nil; ledger.reset(reason: reason)
    }
    func invalidateCyclePreservingWordBaseline() { generation &+= 1; cycle = nil }
    func sourceContextDidChange(sources: [CorrectionSource], currentSourceID: String?) {
        let ids = sources.filter(\.isEligible).map(\.id).sorted()
        guard ids != observedIDs || currentSourceID != observedSource else { return }
        observedIDs = ids; observedSource = currentSourceID
        if let cycle, cycle.sourceIDs == ids, cycle.current == currentSourceID { return }
        invalidate(reason: .sourceChanged)
    }

    /// `targetPID` owns keyboard focus. `wordPID` is the application the typed-word
    /// ledger was recorded for (the frontmost one); it differs while a non-activating
    /// panel such as Raycast is key. Shift+← and native Copy still verify the text.
    func handleTrigger(targetPID: pid_t, wordPID: pid_t? = nil, targetBundleID: String? = nil, sources: [CorrectionSource], currentSourceID: String?, mayRun: Bool,
                       trigger: CorrectionTrigger? = nil, context: DiagnosticDetails? = nil,
                       completion: @escaping (LayoutCorrectionOutcome) -> Void) {
        let id = UUID(), began = DispatchTime.now().uptimeNanoseconds
        let logger = diagnostics
        let trace = CorrectionDiagnosticTrace(context: context) { stage, reason, details in
            logger?.record(operation: id, stage: stage, reason: reason,
                elapsedMilliseconds: (DispatchTime.now().uptimeNanoseconds &- began) / 1_000_000, details: details)
        }
        trace(.trigger, trigger == .leftOption ? .leftOptionTrigger : .shortcutTrigger, context)
        guard mayRun, operationID == nil else {
            trace(.finished, .inputBusy); completion(.denied("Another Qipli input action is active.")); return
        }
        guard !CorrectionTerminalPolicy.isTerminal(bundleIdentifier: targetBundleID) else {
            trace(.admission, .unsupported, DiagnosticDetails(step: .admission, check: .terminalTarget, matches: false))
            trace(.finished, .unsupported, DiagnosticDetails(dispatched: false, confirmed: false))
            completion(.denied("Layout correction isn't available in terminal apps.")); return
        }
        let eligible = sources.filter(\.isEligible).sorted { $0.id < $1.id }
        guard eligible.count >= 2, let current = currentSourceID, eligible.contains(where: { $0.id == current }) else {
            trace(.finished, .unsupportedSources); completion(.denied("Use at least two supported static keyboard layouts.")); return
        }
        operationID = id
        let initialInput = ledger.snapshot(), revision = generation
        let epoch = initialInput.generation
        var validationStep = DiagnosticStep.admission
        let fresh = { [weak self] in
            guard let self else { return false }
            let input = self.ledger.snapshot()
            let inputEpoch = input.generation
            let check: DiagnosticCheck = self.generation != revision ? .gateEpoch :
                input.inputGeneration != initialInput.inputGeneration ? .inputEpoch : .modifierEpoch
            let expected = check == .gateEpoch ? revision : epoch
            let observed = check == .gateEpoch ? self.generation : inputEpoch
            guard expected == observed else {
                trace(.validation, .stale, DiagnosticDetails(step: validationStep, check: check,
                    expected: Int(clamping: expected), observed: Int(clamping: observed), matches: false,
                    inputGeneration: input.inputGeneration, gateGeneration: self.generation))
                return false
            }
            return true
        }
        // After Paste is dispatched the text is already replaced, so further typing, clicks
        // or modifiers must not leave it in the old layout (D-068). Only a changed target,
        // source, settings or listener stops the operation.
        let contextRevision = contextGeneration
        let contextFresh = { [weak self] in
            guard let self else { return false }
            guard self.contextGeneration == contextRevision else {
                trace(.validation, .stale, DiagnosticDetails(step: validationStep, check: .contextChanged,
                    expected: Int(clamping: contextRevision), observed: Int(clamping: self.contextGeneration), matches: false))
                return false
            }
            return true
        }
        Task { [self] in
            transport.setTrace(trace)
            let outcome: LayoutCorrectionOutcome
            do {
                trace(.admission, .started)
                let selectionEmpty = try await transport.prepare(pid: targetPID)
                guard fresh() else { throw CorrectionAXError.stale }
                trace(.admission, .passed)
                let now = DispatchTime.now().uptimeNanoseconds
                var next: Cycle
                let continuing: Bool
                if let prior = cycle, prior.pid == targetPID, prior.current == current,
                   prior.sourceIDs == eligible.map(\.id), now &- prior.lastUsed < 5_000_000_000,
                   now &- prior.began < 30_000_000_000 {
                    next = prior
                    continuing = true
                    trace(.cycle, .started)
                } else {
                    continuing = false
                    let copied: String?
                    if selectionEmpty == true { copied = nil }
                    else {
                        validationStep = .selectedText
                        copied = try await transport.copySelection(pid: targetPID, isFresh: fresh)
                    }
                    guard fresh() else { throw CorrectionAXError.stale }
                    if let copied {
                        trace(.selection, .passed)
                        let origin = try LayoutCorrectionMapper.selectionOrigin(for: copied, from: eligible, activeSourceID: current)
                        next = Cycle(pid: targetPID, seed: copied, keys: nil, origin: origin.id,
                            sourceIDs: eligible.map(\.id), began: now, current: origin.id, inserted: copied, lastUsed: now)
                    } else {
                        guard selectionEmpty == true else {
                            trace(.nativeCopy, .unavailable)
                            throw SelectionCopyError.unavailable
                        }
                        let metadata = ledger.snapshot(), keys = ledger.recentKeys()
                        let age = metadata.timestamp > 0 && now >= metadata.timestamp ? now - metadata.timestamp : nil
                        trace(.wordProof, .started, DiagnosticDetails(wordUnits: metadata.wordUTF16Units,
                            trailingSpaces: metadata.trailingSpaces, wordAgeMilliseconds: age.map { $0 / 1_000_000 }))
                        // Event class and age of the last buffer loss only; no keys or text.
                        var lossDetails = DiagnosticDetails()
                        if let loss = ledger.lastWordLoss() {
                            lossDetails.wordReset = loss.reason
                            lossDetails.wordResetAgeMilliseconds = loss.ageMilliseconds
                        }
                        if keys.isEmpty {
                            let expired = (age ?? 0) >= CorrectionInputLedger.wordLifetimeNanoseconds
                            trace(.wordProof, ledger.isBlocked() || ledger.isCompositionUncertain() ? .wordBlocked : expired ? .wordExpired : .wordMissing,
                                lossDetails)
                            throw CorrectionAXError.unavailable
                        }
                        guard metadata.targetPID == (wordPID ?? targetPID), metadata.sourceID == current,
                              let source = eligible.first(where: { $0.id == current }) else {
                            lossDetails.check = metadata.targetPID != (wordPID ?? targetPID) ? .targetChanged : .sourceChanged
                            lossDetails.matches = false
                            trace(.wordProof, .wordMissing, lossDetails); throw CorrectionAXError.unavailable
                        }
                        let seed = try Self.render(keys, source: source) + String(repeating: " ", count: Int(metadata.trailingSpaces))
                        next = Cycle(pid: targetPID, seed: seed, keys: keys, origin: current,
                            sourceIDs: eligible.map(\.id), began: now, current: current, inserted: seed, lastUsed: now)
                    }
                    cycle = nil
                }
                guard fresh(), let index = next.sourceIDs.firstIndex(of: next.current) else { throw CorrectionAXError.stale }
                let destinationIndex = (index + 1) % eligible.count
                let destination = eligible[destinationIndex]
                let mapped: String
                if let keys = next.keys {
                    let spaces = String(next.seed.reversed().prefix(while: { $0 == " " }).reversed())
                    mapped = try Self.render(keys, source: destination) + spaces
                } else if destination.id == next.origin { mapped = next.seed }
                else { mapped = try LayoutCorrectionMapper.map(next.seed, from: eligible,
                    activeSourceID: next.origin, to: destination.id).text }
                guard mapped != next.inserted else { throw CorrectionMappingError.unchanged }
                trace(.mapping, .passed, DiagnosticDetails(sourceCount: eligible.count,
                    sourceIndex: index, destinationIndex: destinationIndex))
                trace(.replacement, .started)
                validationStep = .preDispatchValidation
                // A fresh selection is already selected. A cycle/word replaces the immediately preceding insertion.
                if next.keys == nil, !continuing {
                    try await transport.pasteSelection(mapped, pid: targetPID, isFresh: fresh)
                } else {
                    try await transport.replay(originalText: next.inserted, text: mapped, pid: targetPID, isFresh: fresh)
                }
                validationStep = .postDispatchValidation
                guard contextFresh() else { throw CorrectionAXError.stale }
                // The layout follows the text: it changes only after the target
                // shows the paste or when the result cannot be observed (D-065).
                let confirmation = try await transport.confirmPaste(pid: targetPID, isFresh: contextFresh)
                guard contextFresh() else { throw CorrectionAXError.stale }
                // Text typed since the trigger ends the cycle: Shift+← would no longer select the insertion.
                let interrupted = self.generation != revision || ledger.snapshot().inputGeneration != initialInput.inputGeneration
                if interrupted {
                    trace(.validation, .observed, DiagnosticDetails(step: .postDispatchValidation, check: .inputEpoch, matches: false))
                }
                if confirmation == .notApplied {
                    invalidate(reason: .correctionFinished)
                    trace(.finished, .unchanged, DiagnosticDetails(dispatched: true, confirmed: false))
                    outcome = .failed("The app didn't accept the corrected text. Text and layout are unchanged.")
                } else {
                    next.current = destination.id; next.inserted = mapped; next.lastUsed = DispatchTime.now().uptimeNanoseconds
                    cycle = next // recognize our own synchronous source-change callback
                    trace(.layoutSwitch, .started)
                    let switched = selectSource?(destination.id) ?? sourceCatalog?.select(destination.id, trace: trace) ?? false
                    if !switched {
                        invalidate(reason: .correctionFinished); trace(.finished, .switchFailed)
                        outcome = .failed("Text input was sent, but the keyboard layout could not be switched.")
                    } else {
                        if interrupted { cycle = nil }
                        let expiryID = next.lastUsed
                        let expiryDelay = min(5_000_000_000, 30_000_000_000 - min(30_000_000_000, expiryID &- next.began))
                        Task { [weak self] in
                            try? await Task.sleep(nanoseconds: expiryDelay)
                            if self?.cycle?.lastUsed == expiryID { self?.cycle = nil }
                        }
                        trace(.finished, .completed, DiagnosticDetails(dispatched: true, confirmed: confirmation == .confirmed))
                        outcome = .completed(sourceID: destination.id)
                    }
                }
            } catch {
                let mutated = transport.mutationBegan
                invalidate(reason: .correctionFinished)
                let reason: DiagnosticReason
                if let ax = error as? CorrectionAXError { reason = DiagnosticReason(ax: ax) }
                else if error is SelectionCopyError { reason = .unavailable }
                else if let mapping = error as? CorrectionMappingError { reason = DiagnosticReason(mapping: mapping) }
                else { reason = .unexpected }
                trace(.finished, reason, DiagnosticDetails(dispatched: mutated, confirmed: false))
                outcome = .failed(mutated ? "Correction stopped after sending input; check the text before trying again." : Self.message(error))
            }
            // Completion and ownership release follow clipboard settlement, but
            // the source switch above never waits for the pasteboard grace.
            await transport.finish()
            operationID = nil
            completion(outcome)
        }
    }

    private static func render(_ keys: [CorrectionPhysicalKey], source: CorrectionSource) throws -> String {
        try keys.map { key in
            guard let value = source.keyMap[key], value.count == 1 else { throw CorrectionMappingError.unsupportedCharacter }
            return value
        }.joined()
    }
    private static func message(_ error: Error) -> String {
        switch error {
        case is SelectionCopyError: "The text selection could not be copied. Select the text and try again; no text was deleted."
        case CorrectionAXError.unsupported: "Focus an editable text field outside Secure Input."
        case CorrectionAXError.stale: "The input context changed; correction stopped."
        case CorrectionAXError.limit: "Select up to 12,288 characters for layout correction."
        case CorrectionAXError.verification: "The expected text could not be safely selected. Select the text and try again."
        case CorrectionMappingError.unchanged: "The text already matches that keyboard layout."
        case is CorrectionMappingError: "This text cannot be mapped to the next keyboard layout."
        default: "No selection or recent typed word is available for correction."
        }
    }
}
