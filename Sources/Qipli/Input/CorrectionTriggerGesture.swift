import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Pure metadata-only state machine for the standalone physical left-Option gesture.
struct CorrectionTriggerGesture {
    private(set) var leftOptionHeld = false
    private var leftOptionClean = false
    private var startedNeutral = false
    private(set) var neutralArmed = true
    /// Keys pressed before Option. Fast typing releases the last letter after Option goes down.
    private var pressedKeys: Set<Int64> = []
    /// First event that spoiled the current or last Option press; `nil` when it was clean.
    private(set) var cancellation: DiagnosticGestureCancel?

    mutating func flagsChanged(keyCode: Int64, flags: CGEventFlags,
                               trigger: CorrectionTrigger, enabled: Bool) -> Bool {
        var shouldTrigger = false
        if keyCode == Int64(kVK_Option) {
            let down = flags.contains(.maskAlternate)
            if down, !leftOptionHeld {
                startedNeutral = neutralArmed
                leftOptionClean = neutralArmed
                cancellation = neutralArmed ? nil : .modifierAlreadyHeld
            }
            if !down, leftOptionHeld, leftOptionClean, startedNeutral,
               enabled, trigger == .leftOption {
                shouldTrigger = true
            }
            leftOptionHeld = down
        } else if leftOptionHeld {
            cancel(.otherModifier)
        }
        neutralArmed = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        return shouldTrigger
    }

    mutating func keyDown(keyCode: Int64) -> Bool {
        guard leftOptionHeld else { pressedKeys.insert(keyCode); return false }
        cancel(.keyDown)
        return true
    }

    /// Releasing a key pressed before Option is ordinary rollover. A release without an
    /// observed press means another tap consumed an Option chord, so it still cancels.
    mutating func keyUp(keyCode: Int64) {
        let pressedBefore = pressedKeys.remove(keyCode) != nil
        if leftOptionHeld, !pressedBefore { cancel(.keyUp) }
    }

    mutating func mouseDown() {
        if leftOptionHeld { cancel(.mouseDown) }
    }

    private mutating func cancel(_ reason: DiagnosticGestureCancel) {
        leftOptionClean = false
        cancellation = cancellation ?? reason
    }

    mutating func reset(flags: CGEventFlags) {
        leftOptionHeld = false
        leftOptionClean = false
        startedNeutral = false
        pressedKeys.removeAll()
        cancellation = nil
        neutralArmed = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }
}
