import Foundation
import ApplicationServices
import AppKit
import Carbon.HIToolbox

class PermissionsManager: ObservableObject {
    static let shared = PermissionsManager()

    /// True when the process has Accessibility / System & App Protection Override
    /// access (for all applications, or at least one app on macOS 27.3+).
    @Published var isAccessibilityGranted: Bool = false

    /// On macOS 27.3+, true only when global access («Управление Mac и всеми приложениями»)
    /// is granted rather than per-app access. On earlier macOS versions equals `isAccessibilityGranted`.
    @Published var isGlobalAccessibilityGranted: Bool = false

    /// On macOS 15.4+ (enforced in macOS 27), true when programmatic pasteboard access
    /// is explicitly set to `.alwaysDeny` in System Settings («Вставка из других приложений»).
    @Published var isPasteboardAccessDenied: Bool = false

    /// macOS 27.3+ renamed Accessibility for automation utilities to
    /// «Обход защиты системы и приложений» (System & App Protection Override).
    static var usesProtectionOverrideTerminology: Bool {
        if #available(macOS 27.3, *) {
            return true
        }
        return false
    }

    static var permissionSectionTitle: String {
        usesProtectionOverrideTerminology
            ? "Обход защиты системы и приложений"
            : "Универсальный доступ"
    }

    static var permissionOnboardingSubtitle: String {
        usesProtectionOverrideTerminology
            ? "Включите «Управление Mac и всеми приложениями» для чтения и замены текста"
            : "Для чтения и автоматической замены выделенного текста"
    }

    /// Returns true while macOS Secure Event Input is active (e.g. password fields).
    func isSecureEventInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    /// Polls AX trust state at runtime to detect permission revocation
    /// (C-04/FUN-2). Started lazily after the first confirmed grant so we
    /// never spam checks during onboarding.
    private var accessibilityMonitorTimer: Timer?

    init() {
        checkAccessibility()
    }

    private func evaluateAccessibilityTrust(prompt: Bool, allApplications: Bool) -> Bool {
        var options: [String: Any] = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt
        ]
        #if compiler(>=6.4)
        if allApplications {
            if #available(macOS 27.3, *) {
                options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = kAXTrustedCheckTargetAllApplications
            }
        }
        #else
        _ = allApplications
        #endif
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    func checkAccessibility() {
        let granted = evaluateAccessibilityTrust(prompt: false, allApplications: false)
        let globalGranted = Self.usesProtectionOverrideTerminology
            ? evaluateAccessibilityTrust(prompt: false, allApplications: true)
            : granted
        if isAccessibilityGranted != granted {
            self.isAccessibilityGranted = granted
        }
        if isGlobalAccessibilityGranted != globalGranted {
            self.isGlobalAccessibilityGranted = globalGranted
        }
        checkPasteboardAccess()
        updateAccessibilityMonitor()
    }

    func checkPasteboardAccess() {
        let denied: Bool
        if #available(macOS 15.4, *) {
            denied = (NSPasteboard.general.accessBehavior == .alwaysDeny)
        } else {
            denied = false
        }
        if isPasteboardAccessDenied != denied {
            isPasteboardAccessDenied = denied
        }
    }

    // MARK: - Accessibility revocation monitor (C-04/FUN-2)

    /// Starts the monitor once (and only once) after the first confirmed
    /// grant; afterwards the timer keeps detecting granted <-> revoked
    /// transitions and shows exactly one toast per transition.
    private func updateAccessibilityMonitor() {
        guard isAccessibilityGranted else { return }
        guard accessibilityMonitorTimer == nil else { return }

        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.pollAccessibilityTrust()
        }
        timer.tolerance = 1.5
        RunLoop.main.add(timer, forMode: .common)
        accessibilityMonitorTimer = timer
    }

    private func pollAccessibilityTrust() {
        let granted = evaluateAccessibilityTrust(prompt: false, allApplications: false)
        let globalGranted = Self.usesProtectionOverrideTerminology
            ? evaluateAccessibilityTrust(prompt: false, allApplications: true)
            : granted

        if globalGranted != isGlobalAccessibilityGranted {
            isGlobalAccessibilityGranted = globalGranted
        }
        checkPasteboardAccess()

        guard granted != isAccessibilityGranted else { return }

        isAccessibilityGranted = granted

        // One toast per state transition (C-04/FUN-2): revoked -> inform the
        // user conversion stopped working; re-granted -> confirm recovery.
        let section = Self.permissionSectionTitle
        let message = granted
            ? "Доступ «\(section)» восстановлен"
            : "Доступ «\(section)» отключён — конвертация не работает"
        Task { @MainActor in
            WindowManager.shared.showInfoToast(message: message, isWarning: !granted)
        }
    }

    deinit {
        accessibilityMonitorTimer?.invalidate()
    }

    func requestAccessibility() {
        let key = "hasPromptedAccessibility"
        let hasPrompted = UserDefaults.standard.bool(forKey: key)

        NSLog("[PermissionsManager] requestAccessibility called. hasPrompted: \(hasPrompted)")

        if !hasPrompted {
            // First time: only trigger the native macOS dialog so it doesn't get covered by System Settings window.
            // On macOS 27.3+, explicitly request global access across all applications.
            _ = evaluateAccessibilityTrust(prompt: true, allApplications: true)
            UserDefaults.standard.set(true, forKey: key)
        } else {
            // Subsequent times: since the native dialog won't pop up again, open Settings directly.
            openAccessibilitySettings()
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openPasteboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard") {
            NSWorkspace.shared.open(url)
        }
    }
}
