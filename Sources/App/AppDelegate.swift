import Cocoa
import Combine
import SwiftUI

enum StatusIconState: Equatable {
    case active
    case missingPermissions
    case paused

    static func resolve(isEnabled: Bool, isAccessibilityGranted: Bool) -> StatusIconState {
        if !isEnabled {
            return .paused
        }
        return isAccessibilityGranted ? .active : .missingPermissions
    }

    var dotColor: NSColor {
        switch self {
        case .active: return .systemGreen
        case .missingPermissions: return .systemOrange
        case .paused: return .systemRed
        }
    }

    var toolTip: String {
        switch self {
        case .active: return "ReTypeR: Работает"
        case .missingPermissions: return "ReTypeR: Требуются разрешения"
        case .paused: return "ReTypeR: На паузе"
        }
    }
}

/// Prevents a single click on the menu-bar status item from both closing an open
/// `.transient` `NSPopover` (via AppKit's transient dismissal or the global mouse
/// monitor) and immediately re-opening it when the status button action runs for
/// that same click.
struct PopoverToggleGuard {
    struct Dismissal: Equatable {
        let eventNumber: Int?
        let timestamp: TimeInterval
    }

    static let fallbackSuppressionWindow: TimeInterval = 0.25

    private(set) var lastDismissal: Dismissal?

    static func normalizedEventNumber(_ event: NSEvent?) -> Int? {
        guard let event else { return nil }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return event.eventNumber != 0 ? event.eventNumber : nil
        default:
            return nil
        }
    }

    mutating func recordDismissal(eventNumber: Int?, at now: TimeInterval) {
        // Preserve a concrete mouse eventNumber if a secondary notification
        // (e.g. didResignActive with nil eventNumber) arrives in the same burst.
        if let existing = lastDismissal,
           existing.eventNumber != nil,
           eventNumber == nil,
           (now - existing.timestamp) < Self.fallbackSuppressionWindow {
            return
        }
        lastDismissal = Dismissal(eventNumber: eventNumber, timestamp: now)
    }

    mutating func shouldOpenOnStatusClick(eventNumber: Int?, at now: TimeInterval) -> Bool {
        defer { lastDismissal = nil }
        guard let dismissed = lastDismissal else {
            return true
        }

        if let dismissedEvent = dismissed.eventNumber, let currentEvent = eventNumber {
            return dismissedEvent != currentEvent
        }

        return (now - dismissed.timestamp) >= Self.fallbackSuppressionWindow
    }

    mutating func reset() {
        lastDismissal = nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var cancellables = Set<AnyCancellable>()
    private var eventMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var lastStatusIconState: StatusIconState?
    private var popoverToggleGuard = PopoverToggleGuard()
    
    var statusItem: NSStatusItem!
    private var popover: NSPopover?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as accessory app (menu-bar only, no Dock icon)
        NSApp.setActivationPolicy(.accessory)
        _ = AppLogger.shared

        // Build initial keyboard layout mapping and warm up frequency/bigram caches
        PreferencesManager.shared.updateMapping()
        if !AppLogger.isRunningTests {
            DispatchQueue.global(qos: .utility).async {
                SmartScorer.shared.prewarm()
            }
        }
        
        // Setup status item in system menu bar
        setupStatusItem()
        
        // Check Accessibility permission on startup
        PermissionsManager.shared.checkAccessibility()
        
        if !AppLogger.isRunningTests {
            // If not granted, present the Onboarding View to guide the user
            if !PermissionsManager.shared.isAccessibilityGranted {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    WindowManager.shared.showOnboarding()
                }
            } else {
                // Show brief welcoming toast so user immediately sees that ReTypeR has launched in the menu bar
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.5"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    WindowManager.shared.showInfoToast(message: "ReTypeR \(version) запущен в строке меню")
                }
            }
        }
        
        // Setup hotkey listener when accessibility permission is granted
        PermissionsManager.shared.$isAccessibilityGranted
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { isGranted in
                if isGranted && !AppLogger.isRunningTests {
                    HotkeyManager.shared.setup()
                }
            }
            .store(in: &cancellables)
        
        // Subscribe to conversion events to present the overlay Toast
        ConversionEngine.shared.conversionCompletedPublisher
            .receive(on: DispatchQueue.main)
            .sink { original, converted in
                WindowManager.shared.showToast(original: original, converted: converted)
            }
            .store(in: &cancellables)
            
        // Event-driven menu bar icon refresh (zero idle CPU polling):
        // react to permission changes, app enable/pause toggle, appearance changes, and wake.
        PermissionsManager.shared.$isAccessibilityGranted
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)

        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.statusItem?.button?.needsDisplay = true
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                PermissionsManager.shared.checkAccessibility()
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        togglePopover(from: statusItem?.button, event: nil)
        return true
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
        }
    }
    
    func setupStatusItem() {
        // Clean up stale position artifacts from old releases
        UserDefaults.standard.removeObject(forKey: "NSStatusItem Preferred Position ReTypeRStatusItem")
        UserDefaults.standard.removeObject(forKey: "NSStatusItem Path ReTypeRStatusItem")
        UserDefaults.standard.removeObject(forKey: "NSStatusItem Preferred Position ReTypeR")

        // Guarantee placement in safe third-party status bar area (to the left of system Clock/Control Center)
        let prefKey = "NSStatusItem Preferred Position Item-0"
        let currentPos = UserDefaults.standard.double(forKey: prefKey)
        // System items (Clock, Control Center, Battery, WiFi) take up the rightmost ~380pt.
        // Positions < 400 collide with the Clock; positions > 1800 are stale absolute coordinates from multi-monitor setups.
        if currentPos < 400 || currentPos > 1800 {
            UserDefaults.standard.set(620.0, forKey: prefKey)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            // Fire on mouseDown (matching native macOS menu bar items) so opening/closing
            // happens immediately and shares the exact same mouseDown event with transient
            // popover dismissal — eliminating the mouseDown-close -> mouseUp-reopen flicker.
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            // Do NOT KVO-observe `button.effectiveAppearance` to reassign `button.image`:
            // AppKit temporarily mutates `button.appearance` inside
            // `NSStatusItem._redrawReplicantSnapshot:sourceView:` when rendering secondary-display /
            // Liquid Glass replicants, creating a 60–100% CPU infinite feedback loop
            // (`setImage:` -> `_updateReplicants` -> `setAppearance:` -> KVO -> `setImage:`).
            // Instead, `makeStatusIconImage(for:)` resolves `NSAppearance.currentDrawing()` at draw time.
        }
        
        updateStatusIcon()
    }
    
    @objc func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let button = (sender as? NSStatusBarButton) ?? statusItem?.button
        if event?.type == .rightMouseDown || event?.type == .rightMouseUp {
            closePopover(triggerEvent: event)
            showRightClickMenu(from: button)
        } else {
            togglePopover(from: button, event: event)
        }
    }
    
    func togglePopover(from sender: NSStatusBarButton? = nil, event: NSEvent? = nil) {
        if let popover, popover.isShown {
            closePopover(triggerEvent: event)
            return
        }

        let eventNumber = PopoverToggleGuard.normalizedEventNumber(event)
        guard popoverToggleGuard.shouldOpenOnStatusClick(
            eventNumber: eventNumber,
            at: CFAbsoluteTimeGetCurrent()
        ) else {
            return
        }

        if let button = sender ?? statusItem?.button {
            showPopover(button, triggerEvent: event)
        }
    }

    func showPopover(_ sender: NSStatusBarButton, triggerEvent: NSEvent? = nil) {
        teardownPopoverMonitors()
        if let existing = popover {
            self.popover = nil
            existing.performClose(nil)
        }
        popoverToggleGuard.reset()

        let pop = NSPopover()
        // SingAR compact width: 290pt
        pop.contentSize = NSSize(width: 290, height: 380)
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        pop.contentViewController = NSHostingController(rootView: MenuBarView())
        self.popover = pop

        let openEventNumber = PopoverToggleGuard.normalizedEventNumber(triggerEvent)

        NSApp.activate()
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()

        // Install dismissal observers after the current click finishes dispatching so
        // the opening click itself can never immediately trigger a global dismissal.
        DispatchQueue.main.async { [weak self, weak pop] in
            guard let self, let pop, self.popover === pop, pop.isShown else { return }

            self.eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if let openEventNumber,
                   PopoverToggleGuard.normalizedEventNumber(event) == openEventNumber {
                    return
                }
                self?.closePopover(triggerEvent: event)
            }

            self.resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.closePopover(triggerEvent: nil)
                }
            }
        }
    }

    func closePopover(triggerEvent: NSEvent? = nil) {
        teardownPopoverMonitors()
        guard let currentPopover = popover else { return }
        popoverToggleGuard.recordDismissal(
            eventNumber: PopoverToggleGuard.normalizedEventNumber(triggerEvent),
            at: CFAbsoluteTimeGetCurrent()
        )
        self.popover = nil
        currentPopover.performClose(nil)
    }

    private func teardownPopoverMonitors() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    // MARK: - NSPopoverDelegate

    func popoverWillClose(_ notification: Notification) {
        guard let closingPopover = notification.object as? NSPopover,
              closingPopover === self.popover else { return }
        popoverToggleGuard.recordDismissal(
            eventNumber: PopoverToggleGuard.normalizedEventNumber(NSApp.currentEvent),
            at: CFAbsoluteTimeGetCurrent()
        )
        teardownPopoverMonitors()
        self.popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closedPopover = notification.object as? NSPopover,
              closedPopover === self.popover else { return }
        teardownPopoverMonitors()
        self.popover = nil
    }
    
    func showRightClickMenu(from anchor: NSStatusBarButton? = nil) {
        let menu = NSMenu()
        
        let settingsItem = NSMenuItem(title: "Настройки...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        
        menu.addItem(NSMenuItem.separator())
        
        let quitItem = NSMenuItem(title: "Выйти", action: #selector(terminateApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        if let button = anchor ?? statusItem?.button {
            let pt = NSPoint(x: 0, y: button.bounds.height)
            menu.popUp(positioning: nil, at: pt, in: button)
        }
    }
    
    @objc func openSettings() {
        Task { @MainActor in
            WindowManager.shared.showSettings()
        }
    }
    
    @objc func terminateApp() {
        confirmExit()
    }
    
    func confirmExit() {
        let alert = NSAlert()
        alert.messageText = "Выход"
        alert.informativeText = "Вы действительно хотите выйти из ReTypeR?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Выйти")
        alert.addButton(withTitle: "Отмена")
        
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            NSApplication.shared.terminate(nil)
        }
    }
    
    func updateStatusIcon() {
        guard let button = statusItem?.button else { return }

        let newState = StatusIconState.resolve(
            isEnabled: PreferencesManager.shared.isAppEnabled,
            isAccessibilityGranted: PermissionsManager.shared.isAccessibilityGranted
        )
        guard newState != lastStatusIconState else { return }

        lastStatusIconState = newState
        button.image = Self.makeStatusIconImage(for: newState)
        button.toolTip = newState.toolTip
    }

    /// Builds an appearance-aware status bar image whose keyboard glyph resolves
    /// `NSAppearance.currentDrawing()` on demand (adapting seamlessly to macOS 26/27
    /// transparent Liquid Glass menu bars and mixed light/dark multi-monitor setups
    /// without reassigning `button.image`).
    static func makeStatusIconImage(for state: StatusIconState) -> NSImage {
        let baseConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        let makeGlyph: (NSColor) -> NSImage? = { color in
            let finalConfig = baseConfig.applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            return NSImage(systemSymbolName: "keyboard", accessibilityDescription: "ReTypeR")?
                .withSymbolConfiguration(finalConfig)
        }

        let darkGlyph: NSImage?
        let lightGlyph: NSImage?
        if state == .paused {
            let pausedGlyph = makeGlyph(NSColor(white: 0.5, alpha: 1.0))
            darkGlyph = pausedGlyph
            lightGlyph = pausedGlyph
        } else {
            darkGlyph = makeGlyph(.white)
            lightGlyph = makeGlyph(NSColor(white: 0.1, alpha: 1.0))
        }

        let dotColor = state.dotColor
        let totalWidth: CGFloat = 28
        let totalHeight: CGFloat = 18

        return NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { _ in
            let matchedAppearance = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua])
            let isDark = (matchedAppearance == .darkAqua)

            if let glyph = isDark ? darkGlyph : lightGlyph {
                let glyphRect = NSRect(
                    x: 0,
                    y: (totalHeight - glyph.size.height) / 2,
                    width: glyph.size.width,
                    height: glyph.size.height
                )
                glyph.draw(in: glyphRect)
            }

            // Draw Status Circle Dot on the right (🟢/🟡/🔴)
            let dotSize: CGFloat = 6.0
            let dotRect = NSRect(
                x: totalWidth - dotSize - 1,
                y: (totalHeight - dotSize) / 2,
                width: dotSize,
                height: dotSize
            )
            let path = NSBezierPath(ovalIn: dotRect)
            dotColor.setFill()
            path.fill()

            return true
        }
    }
}
