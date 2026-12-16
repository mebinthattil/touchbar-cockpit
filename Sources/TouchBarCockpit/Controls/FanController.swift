import AppKit
import CPrivateAPIs
import Foundation

enum FanControlMode: Equatable {
    case auto
    case fullBlast
    case custom(rpm: Double)

    var isManual: Bool {
        switch self {
        case .auto: return false
        case .fullBlast, .custom: return true
        }
    }
}

struct FanControlSnapshot: Equatable {
    var enabled: Bool = false
    var helperInstalled: Bool = false
    var available: Bool = false
    var mode: FanControlMode = .auto
    var actualRPM: Double = 0
    var targetRPM: Double = 0
    var minRPM: Double = 1200
    var maxRPM: Double = 7200
}

/// Opt-in AppleSMC fan speed controller backed by a minimal, locked-down privileged CLI helper
/// (`/usr/local/libexec/touchbar-fanctl`, compiled from `Sources/TouchBarFanCtl/main.c`).
/// Disabled by default for clean zero-sudo out-of-the-box usage; users opt in from the Menu Bar.
final class FanController {
    static let shared = FanController()

    static let helperPath = "/usr/local/libexec/touchbar-fanctl"
    static let sudoersPath = "/etc/sudoers.d/touchbar-fanctl"
    private static let enabledDefaultsKey = "TouchBarCockpit.fanControlEnabled"

    private let queue = DispatchQueue(label: "com.mebin.touchbarcockpit.fanctl", qos: .userInitiated)
    private let lock = NSLock()

    private var enabledState: Bool = UserDefaults.standard.bool(forKey: FanController.enabledDefaultsKey)
    private var snapshotState = FanControlSnapshot()
    private var appliedManualByUs: Bool = false
    private var pendingRPMWorkItem: DispatchWorkItem?
    private var lastAppliedCustomRPM: Double?
    private var commandGeneration: UInt64 = 0
    private var latestPendingCustomRPM: Double?
    private var latestPendingCustomGen: UInt64 = 0

    /// Fired on DispatchQueue.main whenever fan control enabled state, mode, or live target changes.
    var onStateChanged: ((FanControlSnapshot) -> Void)?

    /// Fired on DispatchQueue.main if an SMC write fails (e.g. helper removed or sudoers revoked).
    var onErrorToast: ((_ title: String, _ detail: String) -> Void)?

    private init() {
        refreshSnapshotAsync()
    }

    var isHelperInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: Self.helperPath)
            && FileManager.default.fileExists(atPath: Self.sudoersPath)
    }

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabledState && isHelperInstalled
    }

    var snapshot: FanControlSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshotState
    }

    /// Reads current hardware SMC fan mode (`F0Md`) and target RPM (`F0Tg`) without root.
    func refreshSnapshotAsync() {
        lock.lock()
        let startGen = commandGeneration
        lock.unlock()
        queue.async { [weak self] in
            self?.refreshSnapshotSync(notify: true, expectedGen: startGen)
        }
    }

    @discardableResult
    private func refreshSnapshotSync(notify: Bool, expectedGen: UInt64? = nil) -> FanControlSnapshot {
        let hw = TBReadFanControlState()
        let helperOK = isHelperInstalled

        lock.lock()
        // If a newer user tap/drag arrived while SMC/helper was in flight, drop stale readback so slider NEVER jumps back!
        if let exp = expectedGen, commandGeneration != exp {
            let cur = snapshotState
            lock.unlock()
            return cur
        }
        let enabled = enabledState && helperOK
        var snap = snapshotState
        snap.enabled = enabled
        snap.helperInstalled = helperOK
        snap.available = hw.available.boolValue
        snap.actualRPM = hw.actualRPM
        snap.minRPM = hw.minRPM > 0 ? hw.minRPM : 1200.0
        snap.maxRPM = hw.maxRPM > snap.minRPM ? hw.maxRPM : 7200.0
        snap.targetRPM = hw.targetRPM > 0 ? hw.targetRPM : hw.actualRPM

        if hw.available.boolValue {
            if !hw.isManual.boolValue {
                snap.mode = .auto
                appliedManualByUs = false
            } else {
                // Treat target within 75 RPM of hardware max as Full Blast
                let tg = hw.targetRPM > 0 ? hw.targetRPM : (lastAppliedCustomRPM ?? snap.maxRPM)
                if tg >= (snap.maxRPM - 75.0) {
                    snap.mode = .fullBlast
                } else {
                    snap.mode = .custom(rpm: tg)
                }
            }
        } else {
            snap.mode = .auto
        }
        snapshotState = snap
        lock.unlock()

        if notify {
            DispatchQueue.main.async { [weak self] in
                self?.onStateChanged?(snap)
            }
        }
        return snap
    }

    // MARK: - Opt-In Menu Bar Enable / Disable & One-Time Helper Installation

    func toggleEnabledFromMenuBar() {
        if isEnabled {
            disableAndResetToAuto()
            return
        }
        if isHelperInstalled {
            // Verify passwordless helper still works cleanly; if so, enable with zero prompts!
            queue.async { [weak self] in
                guard let self = self else { return }
                let (ok, _) = self.runHelperSync(args: ["status"])
                DispatchQueue.main.async {
                    if ok {
                        self.setEnabledState(true)
                    } else {
                        self.promptAndInstallHelper()
                    }
                }
            }
        } else {
            promptAndInstallHelper()
        }
    }

    func disableAndResetToAuto() {
        setEnabledState(false)
        if isHelperInstalled {
            queue.async { [weak self] in
                guard let self = self else { return }
                self.pendingRPMWorkItem?.cancel()
                self.pendingRPMWorkItem = nil
                _ = self.runHelperSync(args: ["auto"])
                self.lock.lock()
                self.appliedManualByUs = false
                self.lock.unlock()
                self.refreshSnapshotSync(notify: true)
            }
        }
    }

    private func setEnabledState(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledDefaultsKey)
        lock.lock()
        enabledState = enabled
        lock.unlock()
        refreshSnapshotAsync()
    }

    private func bundledHelperPath() -> String? {
        let bundled = Bundle.main.bundlePath + "/Contents/Helpers/touchbar-fanctl"
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return nil
    }

    private func promptAndInstallHelper() {
        NSApp.activate(ignoringOtherApps: true)
        guard let srcBin = bundledHelperPath() else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Fan Helper Binary Not Found"
            alert.informativeText = "Rebuild TouchBarCockpit with ./Scripts/build-app.sh (or run ./Scripts/install-fan-helper.sh) to install the optional SMC fan control helper."
            alert.runModal()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Enable Hardware Fan Control?"
        alert.informativeText = """
        macOS requires administrator permission to write AppleSMC fan speeds.

        TouchBarCockpit will install a minimal, open-source helper:
        • Binary: /usr/local/libexec/touchbar-fanctl (root:wheel, 0755)
        • Rule: /etc/sudoers.d/touchbar-fanctl (scoped only to this binary)

        The helper can only set Auto, Full Blast, or an RPM clamped within your Mac's hardware limits. Fans automatically reset to Auto when TouchBarCockpit quits, and you can uninstall the helper anytime from this menu.
        """
        alert.addButton(withTitle: "Install Helper…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let user = NSUserName()
        let escSrc = Self.shellSingleQuote(srcBin)
        let escUser = Self.shellSingleQuote(user)
        let shellCmd = """
        set -e
        mkdir -p /usr/local/libexec
        install -o root -g wheel -m 0755 \(escSrc) /usr/local/libexec/touchbar-fanctl
        TMP=$(mktemp /tmp/touchbar-fanctl-sudoers.XXXXXX)
        printf '%s ALL=(root) NOPASSWD: /usr/local/libexec/touchbar-fanctl\\n' \(escUser) > "$TMP"
        chmod 0440 "$TMP"
        if visudo -cf "$TMP"; then install -o root -g wheel -m 0440 "$TMP" /etc/sudoers.d/touchbar-fanctl; rm -f "$TMP"; else rm -f "$TMP"; exit 1; fi
        """

        queue.async { [weak self] in
            guard let self = self else { return }
            let (ok, errMsg) = self.runAdminShellCommandSync(shellCmd)
            DispatchQueue.main.async {
                if ok {
                    self.setEnabledState(true)
                } else if !errMsg.lowercased().contains("cancel") {
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = "Could Not Install Fan Helper"
                    errAlert.informativeText = errMsg.isEmpty ? "Installation failed. You can also run ./Scripts/install-fan-helper.sh in Terminal." : errMsg
                    errAlert.runModal()
                }
            }
        }
    }

    func uninstallHelperFromMenuBar() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Uninstall Fan Control Helper?"
        alert.informativeText = "This resets your Mac's fan to Auto and removes /usr/local/libexec/touchbar-fanctl and /etc/sudoers.d/touchbar-fanctl."
        alert.addButton(withTitle: "Uninstall…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let shellCmd = """
        if [ -x /usr/local/libexec/touchbar-fanctl ]; then /usr/local/libexec/touchbar-fanctl auto >/dev/null 2>&1 || true; fi
        rm -f /etc/sudoers.d/touchbar-fanctl /usr/local/libexec/touchbar-fanctl
        """

        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRPMWorkItem?.cancel()
            self.pendingRPMWorkItem = nil
            let (ok, errMsg) = self.runAdminShellCommandSync(shellCmd)
            DispatchQueue.main.async {
                if ok {
                    self.lock.lock()
                    self.appliedManualByUs = false
                    self.lock.unlock()
                    self.setEnabledState(false)
                } else if !errMsg.lowercased().contains("cancel") {
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = "Could Not Remove Fan Helper"
                    errAlert.informativeText = errMsg.isEmpty ? "You can also run ./Scripts/uninstall-fan-helper.sh in Terminal." : errMsg
                    errAlert.runModal()
                }
            }
        }
    }

    // MARK: - Interactive Fan Speed Commands (Auto / Full Blast / Custom RPM)

    func setAuto() {
        guard isEnabled else { return }
        lock.lock()
        commandGeneration &+= 1
        let myGen = commandGeneration
        latestPendingCustomRPM = nil
        lock.unlock()
        optimisticUpdate(mode: .auto, targetRPM: nil)
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRPMWorkItem?.cancel()
            self.pendingRPMWorkItem = nil
            self.lock.lock()
            let stillCurrent = (self.commandGeneration == myGen)
            self.lock.unlock()
            guard stillCurrent else { return }
            let (ok, err) = self.runHelperSync(args: ["auto"])
            if ok {
                self.lock.lock()
                if self.commandGeneration == myGen {
                    self.appliedManualByUs = false
                }
                self.lock.unlock()
            } else {
                self.reportHelperError(err)
            }
            self.refreshSnapshotSync(notify: true, expectedGen: myGen)
        }
    }

    func setFullBlast() {
        guard isEnabled else { return }
        let mx = snapshot.maxRPM
        lock.lock()
        commandGeneration &+= 1
        let myGen = commandGeneration
        latestPendingCustomRPM = nil
        lock.unlock()
        optimisticUpdate(mode: .fullBlast, targetRPM: mx)
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRPMWorkItem?.cancel()
            self.pendingRPMWorkItem = nil
            self.lock.lock()
            let stillCurrent = (self.commandGeneration == myGen)
            self.lock.unlock()
            guard stillCurrent else { return }
            let (ok, err) = self.runHelperSync(args: ["max"])
            if ok {
                self.lock.lock()
                if self.commandGeneration == myGen {
                    self.appliedManualByUs = true
                    self.lastAppliedCustomRPM = mx
                }
                self.lock.unlock()
            } else {
                self.reportHelperError(err)
            }
            self.refreshSnapshotSync(notify: true, expectedGen: myGen)
        }
    }

    /// Sets a custom target RPM (snapped & clamped to hardware [minRPM, maxRPM]).
    /// Uses monotonic generation coalescing so rapid drags & quick taps NEVER race or jump back!
    func setCustomRPM(_ rpm: Double, debounced: Bool) {
        guard isEnabled else { return }
        let snap = snapshot
        let clamped = max(snap.minRPM, min(snap.maxRPM, rpm))
        let snapped = (clamped >= snap.maxRPM - 25.0)
            ? snap.maxRPM
            : (clamped <= snap.minRPM + 25.0 ? snap.minRPM : round(clamped / 50.0) * 50.0)

        lock.lock()
        commandGeneration &+= 1
        let myGen = commandGeneration
        latestPendingCustomRPM = snapped
        latestPendingCustomGen = myGen
        lock.unlock()

        optimisticUpdate(mode: .custom(rpm: snapped), targetRPM: snapped)

        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRPMWorkItem?.cancel()
            let applyWork = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.flushLatestCustomRPMSync()
            }
            self.pendingRPMWorkItem = applyWork
            if debounced {
                self.queue.asyncAfter(deadline: .now() + 0.08, execute: applyWork)
            } else {
                applyWork.perform()
            }
        }
    }

    private func flushLatestCustomRPMSync() {
        while true {
            lock.lock()
            guard let target = latestPendingCustomRPM else {
                lock.unlock()
                return
            }
            let targetGen = latestPendingCustomGen
            latestPendingCustomRPM = nil
            lock.unlock()

            let (ok, err) = runHelperSync(args: ["rpm", String(format: "%.0f", target)])
            if ok {
                lock.lock()
                appliedManualByUs = true
                lastAppliedCustomRPM = target
                let hasNewer = (latestPendingCustomRPM != nil) || (commandGeneration != targetGen)
                lock.unlock()
                if !hasNewer {
                    refreshSnapshotSync(notify: true, expectedGen: targetGen)
                    return
                }
                // Loop immediately once more if the user slid to a newer RPM while the helper was executing!
            } else {
                reportHelperError(err)
                refreshSnapshotSync(notify: true, expectedGen: targetGen)
                return
            }
        }
    }

    /// Restores macOS Auto fan control synchronously on app quit so the Mac can never get left at low custom RPM.
    func restoreAutoOnTerminationSync() {
        lock.lock()
        let shouldRestore = appliedManualByUs || (enabledState && snapshotState.mode.isManual)
        lock.unlock()
        guard shouldRestore, isHelperInstalled else { return }
        queue.sync {
            pendingRPMWorkItem?.cancel()
            pendingRPMWorkItem = nil
            _ = runHelperSync(args: ["auto"])
            lock.lock()
            appliedManualByUs = false
            lock.unlock()
        }
    }

    private func optimisticUpdate(mode: FanControlMode, targetRPM: Double?) {
        lock.lock()
        var next = snapshotState
        next.mode = mode
        if let tg = targetRPM {
            next.targetRPM = tg
        }
        snapshotState = next
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(next)
        }
    }

    private func reportHelperError(_ err: String) {
        let msg = err.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async { [weak self] in
            self?.onErrorToast?("FAN HELPER ERROR", msg.isEmpty ? "Re-enable Fan Control in Menu Bar" : String(msg.prefix(48)))
        }
    }

    // MARK: - Subprocess Execution (Scoped sudo -n to Locked-Down Helper)

    private func runHelperSync(args: [String]) -> (Bool, String) {
        guard isHelperInstalled else {
            return (false, "Helper not installed")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        proc.arguments = ["-n", Self.helperPath] + args
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            return (proc.terminationStatus == 0, errStr)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func runAdminShellCommandSync(_ shellCmd: String) -> (Bool, String) {
        let escaped = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "; ")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            return (proc.terminationStatus == 0, errStr)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private static func shellSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
