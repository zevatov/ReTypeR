import Foundation
import AppKit
import ApplicationServices

/// Reads and replaces the selected text of the frontmost application.
///
/// Primary path: Accessibility API (AXSelectedText / AXSelectedTextRange).
/// Fallback path: clipboard round-trip with save/restore of the previous
/// pasteboard contents (used by apps that expose no AX text attributes).
class TextService {
    static let shared = TextService()

    private let systemWideElement = AXUIElementCreateSystemWide()
    private let operationTimeout: TimeInterval = 1.0
    /// Text captured during the last successful AX read; used to verify
    /// the selection has not changed before replacing it.
    private var lastAXSelectedText: String?
    /// Monotonic token used to cancel stale pasteboard polling loops or
    /// delayed restores when a newer clipboard operation begins.
    private var clipboardSessionToken: UInt64 = 0

    // MARK: - Public API

    func selectAllText(completion: @escaping () -> Void) {
        simulateKeyPress(.selectAll) // Cmd+A
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            completion()
        }
    }

    func getSelectedText(completion: @escaping (String?) -> Void) {
        if let text = getSelectedTextViaAccessibility() {
            lastAXSelectedText = text
            completion(text)
            return
        }
        // Selection was not readable via AX; the re-check in
        // replaceSelectedText is skipped for this round.
        lastAXSelectedText = nil
        getSelectedTextViaClipboard(completion: completion)
    }

    func replaceSelectedText(
        with newText: String,
        onCommitted: ((_ usedPaste: Bool) -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) {
        // Silent guard: if the selection changed since it was read,
        // cancel the replacement without dialogs to keep the focus.
        if let expected = lastAXSelectedText,
           let current = getSelectedTextViaAccessibility(),
           current != expected {
            lastAXSelectedText = nil
            onFinished?()
            return
        }

        // Only attempt AX replacement when AX read actually worked for this element.
        if let expected = lastAXSelectedText, let element = focusedElement() {
            lastAXSelectedText = nil
            if isAXAttributeSettable(element, attribute: kAXSelectedTextAttribute as CFString) {
                let preValue = getAXStringAttribute(element, attribute: kAXValueAttribute as CFString)
                if setAXSelectedText(newText, on: element) {
                    onCommitted?(false)
                    onFinished?()
                    return
                }
                // Guard against apps (Electron/Chromium/WebKit) that mutate the
                // field and collapse selection yet return an AX error or timeout.
                // Falling through to Cmd+V in that state would paste twice.
                let postValue = getAXStringAttribute(element, attribute: kAXValueAttribute as CFString)
                let postSelected = getSelectedTextViaAccessibility()
                if Self.axMutationAlreadyApplied(
                    expectedSelection: expected,
                    preValue: preValue,
                    postValue: postValue,
                    postSelected: postSelected
                ) {
                    onCommitted?(false)
                    onFinished?()
                    return
                }
            }
        } else {
            lastAXSelectedText = nil
        }

        pasteText(newText, onCommitted: onCommitted, onFinished: onFinished)
    }

    /// Pure predicate deciding whether a failed `AXUIElementSetAttributeValue`
    /// actually mutated the target field (making a Cmd+V fallback unsafe).
    static func axMutationAlreadyApplied(
        expectedSelection: String,
        preValue: String?,
        postValue: String?,
        postSelected: String?
    ) -> Bool {
        if let pre = preValue, let post = postValue, post != pre {
            return true
        }
        if let postSelected = postSelected, postSelected != expectedSelection {
            return true
        }
        return false
    }

    // MARK: - Accessibility path

    /// MED-5: bounds the synchronous AX messaging of a specific element to
    /// `operationTimeout` seconds (the system default is 6 s). Applied right
    /// before every Copy/Set round-trip so a hung target app can never stall
    /// the main thread longer than the pasteboard polling budget.
    @discardableResult
    private func applyMessagingTimeout(to element: AXUIElement) -> AXError {
        AXUIElementSetMessagingTimeout(element, Float(operationTimeout))
    }

    private func focusedElement() -> AXUIElement? {
        applyMessagingTimeout(to: systemWideElement)
        var element: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedApplicationAttribute as CFString, &element)
        guard result == .success, let app = element else { return nil }

        let appElement = app as! AXUIElement
        applyMessagingTimeout(to: appElement)
        var focused: CFTypeRef?
        let focusedResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        guard focusedResult == .success, let focusedElement = focused else { return nil }
        let resolvedElement = focusedElement as! AXUIElement
        applyMessagingTimeout(to: resolvedElement)
        return resolvedElement
    }

    private func getAXStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let str = value as? String else { return nil }
        return str
    }

    private func isAXAttributeSettable(_ element: AXUIElement, attribute: CFString) -> Bool {
        var settable: DarwinBoolean = false
        let result = AXUIElementIsAttributeSettable(element, attribute, &settable)
        return result == .success && settable.boolValue
    }

    private func getSelectedTextViaAccessibility() -> String? {
        guard let element = focusedElement() else { return nil }
        return getAXStringAttribute(element, attribute: kAXSelectedTextAttribute as CFString)
    }

    private func setAXSelectedText(_ text: String, on element: AXUIElement) -> Bool {
        let result = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        return result == .success
    }

    // MARK: - Clipboard fallback

    private func capturePasteboardSnapshot(_ pasteboard: NSPasteboard) -> (items: [[NSPasteboard.PasteboardType: Data]], stringFallback: String?) {
        let previousContents = pasteboard.string(forType: .string)
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = pasteboard.pasteboardItems?.compactMap { item in
            var entry: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    entry[type] = data
                }
            }
            return entry.isEmpty ? nil : entry
        } ?? []
        return (savedItems, previousContents)
    }

    private func getSelectedTextViaClipboard(completion: @escaping (String?) -> Void) {
        let pasteboard = NSPasteboard.general
        let snapshot = capturePasteboardSnapshot(pasteboard)

        clipboardSessionToken &+= 1
        let sessionToken = clipboardSessionToken

        pasteboard.clearContents()
        pasteboard.setString("", forType: .string)

        // Baseline AFTER our own clearContents so the poll below detects
        // the app's copy writing to the pasteboard, not our clear (C-03).
        let baselineCount = pasteboard.changeCount

        simulateKeyPress(.copy) // Cmd+C

        // Poll for the copy to land instead of a fixed delay (C-03/FUN-3).
        waitForPasteboardChange(
            originalCount: baselineCount,
            pasteboard: pasteboard,
            sessionToken: sessionToken
        ) { [weak self] landed in
            guard let self = self, self.clipboardSessionToken == sessionToken else {
                completion(nil)
                return
            }
            // Landed → read the copied text: "" = empty selection,
            // nil would mean the app wrote nothing readable (C-07).
            // Timed out → the copy never landed: treat as failure (nil).
            let copied = landed ? pasteboard.string(forType: .string) : nil
            self.restorePasteboard(
                pasteboard,
                savedItems: snapshot.items,
                previousContents: snapshot.stringFallback
            )
            completion(copied)
        }
    }

    private func pasteText(
        _ text: String,
        onCommitted: ((_ usedPaste: Bool) -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) {
        let pasteboard = NSPasteboard.general
        let snapshot = capturePasteboardSnapshot(pasteboard)

        clipboardSessionToken &+= 1
        let sessionToken = clipboardSessionToken

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let pasteChangeCount = pasteboard.changeCount

        simulateKeyPress(.paste) // Cmd+V
        onCommitted?(true)

        // MED-6 fix: Cmd+V makes the target app READ the pasteboard — it
        // almost never writes, so `changeCount` never moves and polling it
        // would skip the restore forever (converted text left in clipboard).
        // A grace delay is the reliable trigger: the app processes the
        // synthetic keypress within milliseconds, then the original
        // clipboard state is restored (only if no newer clipboard change occurred).
        let pasteGraceDelay: TimeInterval = 0.35
        DispatchQueue.main.asyncAfter(deadline: .now() + pasteGraceDelay) { [weak self] in
            if let self = self,
               self.clipboardSessionToken == sessionToken,
               pasteboard.changeCount == pasteChangeCount {
                self.restorePasteboard(
                    pasteboard,
                    savedItems: snapshot.items,
                    previousContents: snapshot.stringFallback
                )
            }
            onFinished?()
        }
    }

    // MARK: - Pasteboard polling

    /// Polls `pasteboard.changeCount` every ~25 ms until it changes or
    /// `operationTimeout` elapses. Reschedules itself on the main queue via
    /// `asyncAfter` — never blocks the thread with a sleep.
    private func waitForPasteboardChange(
        originalCount: Int,
        pasteboard: NSPasteboard,
        sessionToken: UInt64,
        elapsed: TimeInterval = 0,
        pollResult: @escaping (Bool) -> Void
    ) {
        guard clipboardSessionToken == sessionToken else {
            pollResult(false)
            return
        }
        if pasteboard.changeCount != originalCount {
            pollResult(true)
            return
        }
        if elapsed >= operationTimeout {
            pollResult(false)
            return
        }
        let step: TimeInterval = 0.025
        DispatchQueue.main.asyncAfter(deadline: .now() + step) { [weak self] in
            self?.waitForPasteboardChange(
                originalCount: originalCount,
                pasteboard: pasteboard,
                sessionToken: sessionToken,
                elapsed: elapsed + step,
                pollResult: pollResult
            )
        }
    }

    /// Restores the previously saved pasteboard state. When the pasteboard
    /// had no items and no string before the operation, `clearContents()`
    /// restores that emptiness so the converted text is not left in the
    /// clipboard forever (MED-6).
    private func restorePasteboard(
        _ pasteboard: NSPasteboard,
        savedItems: [[NSPasteboard.PasteboardType: Data]],
        previousContents: String?
    ) {
        pasteboard.clearContents()
        if !savedItems.isEmpty {
            let pbItems: [NSPasteboardItem] = savedItems.map { savedEntry in
                let pbItem = NSPasteboardItem()
                for (type, data) in savedEntry {
                    pbItem.setData(data, forType: type)
                }
                return pbItem
            }
            pasteboard.writeObjects(pbItems)
        } else if let previousContents = previousContents {
            pasteboard.setString(previousContents, forType: .string)
        } else {
            // The pasteboard was empty before the operation: keep it empty.
            pasteboard.clearContents()
        }
    }

    // MARK: - Key events

    /// HID virtual key codes + modifier flags for the synthetic system
    /// shortcuts. Values are pinned to HIToolbox `Events.h`:
    /// `kVK_ANSI_A = 0x00`, `kVK_ANSI_C = 0x08`, `kVK_ANSI_V = 0x09`.
    /// Internal and pure so unit tests can verify the mapping without
    /// posting real events (regression guard for the v1.3 "bare v" bug:
    /// the clipboard-fallback copy posted kVK_ANSI_V with no modifiers).
    enum SyntheticKey {
        case selectAll
        case copy
        case paste

        var virtualKey: UInt16 {
            switch self {
            case .selectAll: return 0x00 // kVK_ANSI_A
            case .copy: return 0x08      // kVK_ANSI_C
            case .paste: return 0x09     // kVK_ANSI_V
            }
        }

        var flags: CGEventFlags {
            .maskCommand
        }
    }

    private func simulateKeyPress(_ key: SyntheticKey) {
        // Isolate synthetic keystrokes from physical modifier keys (Ctrl/Shift)
        // that may still be held down when KeyboardShortcuts.onKeyUp fires.
        let source = CGEventSource(stateID: .privateState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: key.virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: key.virtualKey, keyDown: false) else {
            return
        }
        keyDown.flags = key.flags
        keyUp.flags = key.flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
