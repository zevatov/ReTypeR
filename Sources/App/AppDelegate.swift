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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var cancellables = Set<AnyCancellable>()
    private var eventMonitor: Any?
    private var lastStatusIconState: StatusIconState?
    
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
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.4"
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
        togglePopover()
        return true
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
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
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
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
        if event?.type == .rightMouseUp {
            showRightClickMenu()
        } else {
            togglePopover()
        }
    }
    
    func togglePopover() {
        if let popover, popover.isShown {
            closePopover()
        } else if let button = statusItem.button {
            showPopover(button)
        }
    }

    func showPopover(_ sender: NSStatusBarButton) {
        closePopover()

        let pop = NSPopover()
        // SingAR compact width: 290pt
        pop.contentSize = NSSize(width: 290, height: 380)
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = NSHostingController(rootView: MenuBarView())
        self.popover = pop

        NSApp.activate()
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        sender.window?.makeKey()

        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
    }

    func closePopover() {
        popover?.performClose(nil)
        popover = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }
    
    func showRightClickMenu() {
        let menu = NSMenu()
        
        let settingsItem = NSMenuItem(title: "Настройки...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        
        menu.addItem(NSMenuItem.separator())
        
        let quitItem = NSMenuItem(title: "Выйти", action: #selector(terminateApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        if let button = statusItem.button {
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
