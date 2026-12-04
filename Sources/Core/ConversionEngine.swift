import Foundation
import Combine

class ConversionEngine {
    static let shared = ConversionEngine()

    // Notification for the UI to show the Toast
    let conversionCompletedPublisher = PassthroughSubject<(original: String, converted: String), Never>()
    private var isConverting = false
    private let scoringQueue = DispatchQueue(label: "com.retyper.scoring", qos: .userInitiated)

    func convertSelectedText() {
        let start = { [weak self] in
            guard let self = self,
                  PreferencesManager.shared.isAppEnabled,
                  !self.isConverting else { return }

            // Fail-closed on macOS Secure Event Input (password fields).
            if PermissionsManager.shared.isSecureEventInputEnabled() {
                AppLogger.shared.logPipeline(
                    stage: "start",
                    code: "secure_input",
                    action: "aborted",
                    reason: "secure_event_input_enabled"
                )
                self.showWarningToast("Защищённый ввод (пароль) — конвертация отключена")
                return
            }

            self.isConverting = true
            let initialTarget = TextService.shared.inspectFocusedTarget()

            if PreferencesManager.shared.autoSelectAllText {
                TextService.shared.selectAllIfNeeded { [weak self] outcome in
                    guard let self = self else { return }
                    switch outcome {
                    case .skippedAlreadySelected:
                        AppLogger.shared.logPipeline(
                            stage: "selectAll",
                            action: "skipped",
                            reason: "existing_selection app=\(initialTarget.bundleID ?? "nil") role=\(initialTarget.role ?? "nil")"
                        )
                        self.performConversion(usedAutoSelectAll: false, targetSnapshot: initialTarget)
                    case .selectedViaAXRange:
                        AppLogger.shared.logPipeline(
                            stage: "selectAll",
                            action: "ax_range",
                            reason: "app=\(initialTarget.bundleID ?? "nil") role=\(initialTarget.role ?? "nil")"
                        )
                        self.performConversion(usedAutoSelectAll: true, targetSnapshot: initialTarget)
                    case .selectedViaCmdA:
                        AppLogger.shared.logPipeline(
                            stage: "selectAll",
                            action: "cmd_a",
                            reason: "app=\(initialTarget.bundleID ?? "nil") role=\(initialTarget.role ?? "nil")"
                        )
                        self.performConversion(usedAutoSelectAll: true, targetSnapshot: initialTarget)
                    case .refused(let userMessage, let reason):
                        AppLogger.shared.logPipeline(
                            stage: "selectAll",
                            code: "refused",
                            action: "aborted",
                            reason: "\(reason) app=\(initialTarget.bundleID ?? "nil") role=\(initialTarget.role ?? "nil")"
                        )
                        self.showWarningToast(userMessage)
                        self.finishConversion()
                    }
                }
            } else {
                self.performConversion(usedAutoSelectAll: false, targetSnapshot: initialTarget)
            }
        }

        if Thread.isMainThread {
            start()
        } else {
            DispatchQueue.main.async(execute: start)
        }
    }

    private func showWarningToast(_ message: String) {
        guard PreferencesManager.shared.isToastEnabled else { return }
        Task { @MainActor in
            WindowManager.shared.showInfoToast(message: message, isWarning: true)
        }
    }

    private func finishConversion() {
        if Thread.isMainThread {
            isConverting = false
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.isConverting = false
            }
        }
    }

    private func performConversion(usedAutoSelectAll: Bool, targetSnapshot: TextService.FocusedTargetSnapshot) {
        let startedAt = CFAbsoluteTimeGetCurrent()
        TextService.shared.getSelectedText { [weak self] selectedText in
            guard let self = self else { return }
            guard let text = selectedText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.finishConversion()
                return
            }

            // Guard against runaway whole-document / chat-log captures triggered by Cmd+A.
            if usedAutoSelectAll && TextService.isRunawayAutoSelection(text) {
                AppLogger.shared.logPipeline(
                    stage: "capture",
                    code: "runaway_auto_select",
                    action: "aborted",
                    reason: "len=\(text.count) app=\(targetSnapshot.bundleID ?? "nil") role=\(targetSnapshot.role ?? "nil")"
                )
                self.showWarningToast("Выделена слишком большая область — выделите текст вручную")
                self.finishConversion()
                return
            }

            // Capture Carbon/TIS layout state on the Main Thread, then score off-main
            // so large selections never stall the UI runloop.
            let isSmart = PreferencesManager.shared.isSmartRecognitionEnabled
            let snapshot = LayoutMapper.shared.captureConversionSnapshot(smart: isSmart)

            self.scoringQueue.async { [weak self] in
                guard let self = self else { return }
                let result = LayoutMapper.convertDetailed(text, using: snapshot, source: .hotkey)
                let latencyMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0)

                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    let convertedText = result.text

                    // 1.5 Log the attempt (incl. unchanged — these are the interesting misses)
                    ConversionLogger.shared.log(
                        source: "hotkey",
                        input: text,
                        output: convertedText,
                        changed: result.changed,
                        appBundleID: targetSnapshot.bundleID,
                        axRole: targetSnapshot.role,
                        usedAutoSelectAll: usedAutoSelectAll,
                        latencyMs: latencyMs
                    )

                    AppLogger.shared.logPipeline(
                        stage: "convert",
                        action: result.changed ? "changed" : "unchanged",
                        reason: "len=\(text.count) autoSelect=\(usedAutoSelectAll) latency_ms=\(latencyMs) app=\(targetSnapshot.bundleID ?? "nil") role=\(targetSnapshot.role ?? "nil")"
                    )

                    // 2. If nothing changed, return
                    if !result.changed {
                        self.finishConversion()
                        return
                    }

                    // 3. Replace text and only record/switch once replacement is committed;
                    // keep `isConverting` locked until clipboard restore finishes.
                    TextService.shared.replaceSelectedText(
                        with: convertedText,
                        onCommitted: { [weak self] usedPaste in
                            guard let self = self else { return }

                            // 4. Switch layout if setting is enabled (v1.3 §1.8 Class H):
                            // target = layout OPPOSITE to the dominant source script;
                            // no-switch when changed == false or mixed input.
                            if PreferencesManager.shared.switchLayoutAfterConversion,
                               let targetLayoutID = self.targetLayoutID(for: text, result: result) {
                                if usedPaste {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                        LayoutMapper.shared.switchToLayout(id: targetLayoutID)
                                    }
                                } else {
                                    LayoutMapper.shared.switchToLayout(id: targetLayoutID)
                                }
                            }

                            // 5. Update stats and history
                            StatisticsManager.shared.recordConversion(original: text, converted: convertedText)

                            // 6. Notify UI to show toast if enabled
                            if PreferencesManager.shared.isToastEnabled {
                                DispatchQueue.main.async {
                                    self.conversionCompletedPublisher.send((original: text, converted: convertedText))
                                }
                            }
                        },
                        onRejected: { [weak self] userMessage, reason in
                            AppLogger.shared.logPipeline(
                                stage: "replace",
                                code: "rejected",
                                action: "aborted",
                                reason: "\(reason) app=\(targetSnapshot.bundleID ?? "nil") role=\(targetSnapshot.role ?? "nil")"
                            )
                            self?.showWarningToast(userMessage)
                        },
                        onFinished: { [weak self] in
                            self?.finishConversion()
                        }
                    )
                }
            }
        }
    }

    /// Class H (v1.3 §1.8): resolves the post-conversion system layout from the
    /// scorer's decision. Returns nil when switching must NOT happen:
    /// - `dominantSourceScript == nil` (basic mode / no recognizable script), or
    /// - mixed input: both latin and cyrillic letter shares exceed 35%.
    private func targetLayoutID(for originalText: String, result: ConversionResult) -> String? {
        guard let dominantScript = result.dominantSourceScript else { return nil }

        // Mixed-text no-switch rule (§1.8): both shares > 35% → keep layout.
        if isMixed(originalText, threshold: 0.35) { return nil }

        let prefs = PreferencesManager.shared
        guard let primaryScript = SmartScorer.script(forLanguage: LayoutMapper.languageCode(for: prefs.primaryLayoutID)) else {
            return nil
        }
        // Target is OPPOSITE to the dominant source script (where we converted to).
        let dominantIsPrimary = dominantScript == primaryScript
        return dominantIsPrimary ? prefs.secondaryLayoutID : prefs.primaryLayoutID
    }

    /// True when BOTH latin and cyrillic letter shares of the source exceed
    /// `threshold` — genuinely mixed content where a layout switch would be
    /// wrong more often than right (v1.3 §1.8).
    private func isMixed(_ text: String, threshold: Double) -> Bool {
        var latin = 0
        var cyrillic = 0
        for ch in text where ch.isLetter {
            switch SmartScorer.script(of: ch) {
            case .latin: latin += 1
            case .cyrillic: cyrillic += 1
            case nil: continue
            }
        }
        let total = latin + cyrillic
        guard total > 0 else { return false }
        let latinShare = Double(latin) / Double(total)
        let cyrillicShare = Double(cyrillic) / Double(total)
        return latinShare > threshold && cyrillicShare > threshold
    }
}
