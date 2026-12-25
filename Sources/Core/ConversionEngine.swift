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
            if initialTarget.axAPIDisabled {
                AppLogger.shared.logPipeline(
                    stage: "ax",
                    code: "api_disabled",
                    action: "fallback",
                    reason: "app=\(initialTarget.bundleID ?? "nil")"
                )
            }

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
                AppLogger.shared.logPipeline(
                    stage: "capture",
                    code: "empty",
                    action: "aborted",
                    reason: "autoSelect=\(usedAutoSelectAll) app=\(targetSnapshot.bundleID ?? "nil") role=\(targetSnapshot.role ?? "nil")"
                )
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

                            // 4. Switch layout if setting is enabled: target = layout
                            // into which the converted tokens moved (ignores unchanged
                            // context text in the opposite script).
                            if PreferencesManager.shared.switchLayoutAfterConversion,
                               let targetLayoutID = self.targetLayoutID(for: text, result: result) {
                                if usedPaste {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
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

    /// Resolves the post-conversion system layout from which language the
    /// converted tokens moved into (`result.targetLayoutSide`). Returns nil when
    /// nothing changed, conversion direction was mixed/ambiguous, or both
    /// configured layouts point to the same source ID.
    private func targetLayoutID(for originalText: String, result: ConversionResult) -> String? {
        guard result.changed, let side = result.targetLayoutSide else { return nil }

        let prefs = PreferencesManager.shared
        guard prefs.primaryLayoutID != prefs.secondaryLayoutID else { return nil }

        switch side {
        case .primary: return prefs.primaryLayoutID
        case .secondary: return prefs.secondaryLayoutID
        }
    }
}
