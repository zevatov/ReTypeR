import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Reads and replaces the selected text of the frontmost application.
///
/// Primary path: Accessibility API (AXSelectedText / AXSelectedTextRange).
/// Fallback path: clipboard round-trip with save/restore of the previous
/// pasteboard contents (used by apps that expose no AX text attributes).
class TextService {
    static let shared = TextService()

    enum TargetEditability: Equatable {
        case editable
        case readOnly(reason: String)
        case unknown
    }

    enum AutoSelectOutcome: Equatable {
        /// User already had non-empty selection — Cmd+A was skipped.
        case skippedAlreadySelected(existingText: String?)
        /// Selected all inside the focused element via AXSelectedTextRange (scoped, no Cmd+A).
        case selectedViaAXRange
        /// Selected all via synthetic Cmd+A (for editable WebArea / non-AX inputs).
        case selectedViaCmdA
        /// Refused because target is read-only, secure input, or a terminal scrollback.
        case refused(userMessage: String, reason: String)
    }

    struct FocusedTargetSnapshot {
        let bundleID: String?
        let role: String?
        let editability: TargetEditability
        let selectedText: String?
        let selectedRangeLength: Int?
        let valueUTF16Length: Int?
        let canSetSelectedRange: Bool
        let axAPIDisabled: Bool
    }

    /// Bundle IDs of terminal emulators where synthetic Cmd+A selects the entire
    /// read-only scrollback buffer instead of the current prompt line.
    static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "org.alacritty",
        "com.mitchellh.ghostty",
        "co.zeit.hyper",
        "com.github.wez.wezterm"
    ]

    /// Roles that represent non-editable containers/views unless explicitly marked
    /// editable (`AXEditable == true` or `AXSelectedText` settable).
    private static let readOnlyRoles: Set<String> = [
        "AXStaticText",
        "AXScrollArea",
        "AXWindow",
        "AXApplication",
        "AXList",
        "AXTable",
        "AXOutline",
        "AXButton",
        "AXToolbar",
        "AXMenuBar",
        "AXMenu",
        "AXImage",
        "AXLink",
        "AXHeading",
        "AXRow",
        "AXCell",
        "AXSheet",
        "AXDrawer"
    ]

    private static let editableTextRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField"
    ]

    /// Max bounds for autoSelectAllText captures to prevent converting an entire
    /// chat log, web page, or terminal scrollback accidentally.
    static let autoSelectMaxChars = 4_000
    static let autoSelectMaxNewlines = 25

    private let systemWideElement = AXUIElementCreateSystemWide()
    private let operationTimeout: TimeInterval = 1.0
    /// Text captured during the last successful AX read; used to verify
    /// the selection has not changed before replacing it.
    private var lastAXSelectedText: String?
    /// Monotonic token used to cancel stale pasteboard polling loops or
    /// delayed restores when a newer clipboard operation begins.
    private var clipboardSessionToken: UInt64 = 0
    /// PIDs for which we already attempted lazy AX tree activation
    /// (`AXManualAccessibility` / `AXEnhancedUserInterface`).
    private var axActivationAttemptedPIDs: Set<pid_t> = []

    // MARK: - Pure Decision Helpers (unit-testable)

    static func isTerminalBundleID(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return terminalBundleIDs.contains(bundleID)
    }

    static func classifyEditability(
        role: String?,
        isValueSettable: Bool,
        isSelectedTextSettable: Bool,
        isEditableAttr: Bool?,
        hasSelectedRange: Bool
    ) -> TargetEditability {
        if isSelectedTextSettable || isValueSettable || isEditableAttr == true {
            return .editable
        }
        guard let role, !role.isEmpty else {
            return .unknown
        }
        if editableTextRoles.contains(role) {
            if isEditableAttr == false {
                return .readOnly(reason: "role=\(role)_editable_false")
            }
            return hasSelectedRange ? .editable : .unknown
        }
        if role == "AXWebArea" {
            // Read-only web views / Electron conversation logs expose AXWebArea
            // with AXEditable=false (or unset) and non-settable AXValue/AXSelectedText.
            if isEditableAttr == false {
                return .readOnly(reason: "role=AXWebArea_not_editable")
            }
            return .unknown
        }
        if readOnlyRoles.contains(role) {
            return .readOnly(reason: "role=\(role)")
        }
        if role == "AXGroup" && isEditableAttr == false {
            return .readOnly(reason: "role=AXGroup_not_editable")
        }
        return .unknown
    }

    static func isRunawayAutoSelection(
        _ text: String,
        maxChars: Int = TextService.autoSelectMaxChars,
        maxNewlines: Int = TextService.autoSelectMaxNewlines
    ) -> Bool {
        if text.count > maxChars {
            return true
        }
        var newlines = 0
        for ch in text where ch == "\n" || ch == "\r" {
            newlines += 1
            if newlines > maxNewlines {
                return true
            }
        }
        return false
    }

    static func decideAutoSelectAction(
        hasExistingSelection: Bool,
        existingText: String?,
        editability: TargetEditability,
        bundleID: String?,
        canUseScopedAXRange: Bool
    ) -> AutoSelectOutcome {
        if hasExistingSelection {
            return .skippedAlreadySelected(existingText: existingText)
        }
        if isTerminalBundleID(bundleID) {
            return .refused(
                userMessage: "В терминале выделите текст вручную (⌘A выделит всю историю)",
                reason: "terminal_app_\(bundleID ?? "unknown")"
            )
        }
        if case .readOnly(let reason) = editability {
            return .refused(
                userMessage: "Кликните в поле ввода — текущая область только для чтения",
                reason: reason
            )
        }
        if canUseScopedAXRange {
            return .selectedViaAXRange
        }
        return .selectedViaCmdA
    }

    /// Pure predicate: an AX read that returns nil or an empty string must fall
    /// back to the clipboard path (browsers like Firefox often lag updating
    /// `AXSelectedText` right after `setAXSelectedTextRange` / `Cmd+A` and
    /// return `""` instead of `nil`).
    static func usableAXSelectedText(_ rawText: String?) -> String? {
        guard let rawText, !rawText.isEmpty else { return nil }
        return rawText
    }

    // MARK: - Public API

    func inspectFocusedTarget() -> FocusedTargetSnapshot {
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let focus = focusedElementWithStatus()
        guard let element = focus.element else {
            return FocusedTargetSnapshot(
                bundleID: bundleID,
                role: nil,
                editability: .unknown,
                selectedText: nil,
                selectedRangeLength: nil,
                valueUTF16Length: nil,
                canSetSelectedRange: false,
                axAPIDisabled: focus.apiDisabled
            )
        }

        let role = getAXStringAttribute(element, attribute: kAXRoleAttribute as CFString)
        let isValueSettable = isAXAttributeSettable(element, attribute: kAXValueAttribute as CFString)
        let isSelectedTextSettable = isAXAttributeSettable(element, attribute: kAXSelectedTextAttribute as CFString)
        let isEditableAttr = getAXBoolAttribute(element, attribute: "AXEditable" as CFString)
        let selectedRange = getAXSelectedTextRange(element)
        let selectedText = getAXStringAttribute(element, attribute: kAXSelectedTextAttribute as CFString)
        let valueLength = getAXStringAttribute(element, attribute: kAXValueAttribute as CFString).map { ($0 as NSString).length }
        let canSetRange = isAXAttributeSettable(element, attribute: kAXSelectedTextRangeAttribute as CFString)

        let editability = Self.classifyEditability(
            role: role,
            isValueSettable: isValueSettable,
            isSelectedTextSettable: isSelectedTextSettable,
            isEditableAttr: isEditableAttr,
            hasSelectedRange: selectedRange != nil
        )

        return FocusedTargetSnapshot(
            bundleID: bundleID,
            role: role,
            editability: editability,
            selectedText: selectedText,
            selectedRangeLength: selectedRange?.length,
            valueUTF16Length: valueLength,
            canSetSelectedRange: canSetRange,
            axAPIDisabled: focus.apiDisabled
        )
    }

    /// Selects all text ONLY when there is no existing selection and the focused
    /// target is safe to select all in. Prefers scoped AXSelectedTextRange on
    /// native controls to prevent Cmd+A from leaking into parent chat/web panes.
    func selectAllIfNeeded(completion: @escaping (AutoSelectOutcome) -> Void) {
        let snapshot = inspectFocusedTarget()
        let hasNonEmptySelectedText = (snapshot.selectedText?.isEmpty == false)
        let hasPositiveRange = (snapshot.selectedRangeLength ?? 0) > 0
        let hasExisting = hasNonEmptySelectedText || hasPositiveRange

        let isNativeEditableRole = snapshot.role.map { Self.editableTextRoles.contains($0) } ?? false
        let canUseScopedAX = isNativeEditableRole
            && snapshot.canSetSelectedRange
            && (snapshot.valueUTF16Length ?? 0) > 0

        let decision = Self.decideAutoSelectAction(
            hasExistingSelection: hasExisting,
            existingText: snapshot.selectedText,
            editability: snapshot.editability,
            bundleID: snapshot.bundleID,
            canUseScopedAXRange: canUseScopedAX
        )

        switch decision {
        case .skippedAlreadySelected, .refused:
            completion(decision)
        case .selectedViaAXRange:
            if let element = focusedElement(),
               let utf16Len = snapshot.valueUTF16Length,
               utf16Len > 0,
               setAXSelectedTextRange(CFRange(location: 0, length: utf16Len), on: element) {
                // Some browsers (e.g. Firefox AXComboBox) acknowledge AXSelectedTextRange
                // asynchronously; give AXSelectedText 35 ms to settle if it still reads empty.
                if Self.usableAXSelectedText(getAXStringAttribute(element, attribute: kAXSelectedTextAttribute as CFString)) != nil {
                    completion(.selectedViaAXRange)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
                        completion(.selectedViaAXRange)
                    }
                }
                return
            }
            // Fallback to Cmd+A if scoped AX range set unexpectedly failed.
            selectAllText {
                completion(.selectedViaCmdA)
            }
        case .selectedViaCmdA:
            selectAllText {
                completion(.selectedViaCmdA)
            }
        }
    }

    func selectAllText(completion: @escaping () -> Void) {
        simulateKeyPress(.selectAll) // Cmd+A
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            completion()
        }
    }

    func getSelectedText(completion: @escaping (String?) -> Void) {
        if let text = Self.usableAXSelectedText(getSelectedTextViaAccessibility()) {
            lastAXSelectedText = text
            completion(text)
            return
        }
        // Selection was not readable (or still empty) via AX; fall back to
        // clipboard copy and skip the AX re-check in replaceSelectedText.
        lastAXSelectedText = nil
        getSelectedTextViaClipboard(completion: completion)
    }

    func replaceSelectedText(
        with newText: String,
        onCommitted: ((_ usedPaste: Bool) -> Void)? = nil,
        onRejected: ((_ userMessage: String, _ reason: String) -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) {
        if IsSecureEventInputEnabled() {
            lastAXSelectedText = nil
            onRejected?("Защищённый ввод (пароль) — замена отключена", "secure_input")
            onFinished?()
            return
        }

        // Silent guard: if the selection changed since it was read,
        // cancel the replacement without dialogs to keep the focus.
        if let expected = lastAXSelectedText,
           let current = getSelectedTextViaAccessibility(),
           current != expected {
            lastAXSelectedText = nil
            onFinished?()
            return
        }

        // Guard against pasting into a known read-only element (e.g. Electron
        // Conversation Log / AXStaticText / AXWindow).
        let targetSnapshot = inspectFocusedTarget()
        if case .readOnly(let reason) = targetSnapshot.editability {
            lastAXSelectedText = nil
            onRejected?("Область только для чтения — кликните в поле ввода", reason)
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
        focusedElementWithStatus().element
    }

    private func focusedElementWithStatus() -> (element: AXUIElement?, apiDisabled: Bool) {
        applyMessagingTimeout(to: systemWideElement)
        var element: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedApplicationAttribute as CFString, &element)
        guard result == .success, let app = element else {
            return (nil, result == .apiDisabled)
        }

        let appElement = app as! AXUIElement
        applyMessagingTimeout(to: appElement)
        var focused: CFTypeRef?
        let focusedResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        var resolvedElement: AXUIElement? = (focusedResult == .success) ? (focused as! AXUIElement) : nil
        let apiDisabled = (focusedResult == .apiDisabled)

        // Chromium/Electron and Firefox keep deep web/composer controls hidden
        // from AX until `AXManualAccessibility` / `AXEnhancedUserInterface` is enabled.
        // Only request this lazily on nil or opaque container focus, once per PID.
        let role = resolvedElement.flatMap {
            applyMessagingTimeout(to: $0)
            return getAXStringAttribute($0, attribute: kAXRoleAttribute as CFString)
        }
        if !apiDisabled && (resolvedElement == nil || role == "AXWindow" || role == "AXApplication") {
            var pid: pid_t = 0
            if AXUIElementGetPid(appElement, &pid) == .success,
               pid > 0,
               !axActivationAttemptedPIDs.contains(pid) {
                axActivationAttemptedPIDs.insert(pid)
                let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
                let attrName = bundleID.contains("firefox") ? "AXEnhancedUserInterface" : "AXManualAccessibility"
                let err = AXUIElementSetAttributeValue(appElement, attrName as CFString, kCFBooleanTrue)
                if err == .success {
                    var retried: CFTypeRef?
                    if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &retried) == .success,
                       let retriedElement = retried {
                        resolvedElement = (retriedElement as! AXUIElement)
                    }
                }
            }
        }

        if let resolvedElement {
            applyMessagingTimeout(to: resolvedElement)
        }
        return (resolvedElement, apiDisabled)
    }

    private func getAXStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let str = value as? String else { return nil }
        return str
    }

    private func getAXBoolAttribute(_ element: AXUIElement, attribute: CFString) -> Bool? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let num = value as? NSNumber else { return nil }
        return num.boolValue
    }

    private func getAXSelectedTextRange(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value)
        guard result == .success, let cfVal = value, CFGetTypeID(cfVal) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(cfVal as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    private func setAXSelectedTextRange(_ range: CFRange, on element: AXUIElement) -> Bool {
        var mutableRange = range
        guard let axRange = AXValueCreate(.cfRange, &mutableRange) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success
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

    private func isPasteboardAccessDenied(_ pasteboard: NSPasteboard) -> Bool {
        if #available(macOS 15.4, *) {
            let denied = (pasteboard.accessBehavior == .alwaysDeny)
            PermissionsManager.shared.checkPasteboardAccess()
            return denied
        }
        return false
    }

    private func getSelectedTextViaClipboard(completion: @escaping (String?) -> Void) {
        let pasteboard = NSPasteboard.general
        if isPasteboardAccessDenied(pasteboard) {
            let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
            AppLogger.shared.logPipeline(
                stage: "capture",
                code: "pasteboard_denied",
                action: "aborted",
                reason: "accessBehavior=alwaysDeny app=\(bundleID)"
            )
            if PreferencesManager.shared.isToastEnabled {
                Task { @MainActor in
                    WindowManager.shared.showInfoToast(
                        message: "Доступ к буферу запрещён — разрешите «Вставка из других приложений» в Настройках macOS",
                        isWarning: true
                    )
                }
            }
            completion(nil)
            return
        }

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
        let pasteboardReadDenied = isPasteboardAccessDenied(pasteboard)
        let snapshot = pasteboardReadDenied ? (items: [[NSPasteboard.PasteboardType: Data]](), stringFallback: nil as String?) : capturePasteboardSnapshot(pasteboard)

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
               !pasteboardReadDenied,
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
