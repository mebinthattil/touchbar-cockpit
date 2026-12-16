import AppKit
import CoreGraphics
import CPrivateAPIs

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let touchBarController = TouchBarController()
    private let cpuSampler = CPUSampler()
    private let memorySampler = MemorySampler()
    private let thermalSampler = ThermalSampler()
    private let powerSampler = PowerSampler()
    private let networkSampler = NetworkSampler()
    private let audioSpectrumTap = AudioSpectrumTap()
    private let agentMonitor = AgentHarnessMonitor()
    private let remoteAlertServer = RemoteAlertSocketServer()

    private var metrics = SystemMetrics()
    private var telemetryMetrics = SystemMetrics()
    private let telemetryQueue = DispatchQueue(label: "com.mebin.touchbarcockpit.telemetry", qos: .utility)
    private var isSamplingTelemetry: Bool = false
    private var telemetryTimer: Timer?
    private var fnFallbackPollTimer: Timer?
    private lazy var activeMenuIcon: NSImage = Self.makeTouchBarMenuIcon(paused: false)
    private lazy var pausedMenuIcon: NSImage = Self.makeTouchBarMenuIcon(paused: true)
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var fnCurrentlyDown: Bool = false
    private var fnDownTimestamp: TimeInterval = 0
    private var fnComboUsed: Bool = false
    private var tickCount: Int = 0
    private var isPaused: Bool = false
    private var isScreenAsleep: Bool = false

    // Status Bar Menu
    private var statusItem: NSStatusItem!
    private var summaryMenuItem: NSMenuItem!
    private var accessibilityMenuItem: NSMenuItem!
    private var micMuteMenuItem: NSMenuItem!
    private var autoMuteMicMenuItem: NSMenuItem!
    private var fanControlMenuItem: NSMenuItem!
    private var uninstallFanHelperMenuItem: NSMenuItem!
    private var keepAwakeMenuItem: NSMenuItem!
    private var pauseMenuItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        metrics.eCoreCount = cpuSampler.eCoreCount
        telemetryMetrics.eCoreCount = cpuSampler.eCoreCount
        setupStatusBar()
        setupCallbacks()
        setupSystemObservers()
        setupFnKeyMonitor()
        setupAgentNotificationObserver()
        setupRemoteAlertServer()

        audioSpectrumTap.onUpdate = { [weak self] bands, isActive in
            self?.touchBarController.updateWaveform(bands: bands, isActive: isActive)
        }
        agentMonitor.onUpdate = { [weak self] state in
            self?.touchBarController.updateAgentState(state)
        }
        MediaController.shared.onStateUpdated = { [weak self] state in
            self?.touchBarController.cockpitView.applyExternalMediaState(state)
            if state.isPlaying {
                self?.audioSpectrumTap.nudgeWake()
            }
        }
        MediaController.shared.onPlaybackCommand = { [weak self] in
            self?.audioSpectrumTap.nudgeWake()
        }

        // Event-driven CoreAudio AirPods / Bluetooth battery toast (0 polling)
        AudioController.shared.onOutputDeviceChanged = { [weak self] device, battery, showToast in
            guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
            if showToast {
                if device.isAirPods {
                    self.touchBarController.cockpitView.showAirPodsBatteryToast(
                        deviceName: device.name,
                        battery: battery,
                        duration: 5.2
                    )
                } else {
                    let badge = device.isBluetooth ? "BLUETOOTH" : "AUDIO OUT"
                    let batText = battery?.formattedDetail ?? ""
                    let detail = batText.isEmpty ? device.name : "\(device.name) · \(batText)"
                    let accent = device.isBluetooth
                        ? NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0)
                        : NSColor(calibratedRed: 0.20, green: 0.85, blue: 0.56, alpha: 1.0)
                    self.touchBarController.cockpitView.showTransientToast(
                        title: badge,
                        detail: detail,
                        accent: accent,
                        duration: 3.2
                    )
                }
            }
        }
        AudioController.shared.onAirPodsStatusChanged = { [weak self] name, battery in
            self?.touchBarController.cockpitView.updateConnectedAirPods(name: name, battery: battery)
        }
        AudioController.shared.onMicStatusChanged = { [weak self] isInUse, isMuted in
            guard let self = self else { return }
            self.touchBarController.updateMicStatus(isInUse: isInUse, isMuted: isMuted)
            self.micMuteMenuItem?.state = isMuted ? .on : .off
        }
        AudioController.shared.onMicRequestedWhileMuted = { [weak self] appName in
            guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
            self.touchBarController.triggerMicRequestFlash(appName: appName)
        }
        AudioController.shared.startDeviceObservers()

        FanController.shared.onStateChanged = { [weak self] state in
            guard let self = self else { return }
            self.touchBarController.updateFanControlState(state)
            self.fanControlMenuItem?.state = state.enabled ? .on : .off
            self.uninstallFanHelperMenuItem?.isHidden = !state.helperInstalled
        }
        FanController.shared.onErrorToast = { [weak self] title, detail in
            guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
            self.touchBarController.cockpitView.showTransientToast(
                title: title,
                detail: detail,
                accent: NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.30, alpha: 1.0),
                duration: 3.0
            )
        }
        FanController.shared.refreshSnapshotAsync()

        // Initial sample + present Touch Bar
        sampleMetrics(includeSlowSensors: true)
        agentMonitor.poll(forceStats: true, inspectorOpen: false)
        touchBarController.present()

        startTelemetryTimer()
    }

    private func startTelemetryTimer() {
        telemetryTimer?.invalidate()
        // 1 Hz coalesced telemetry loop (tolerance lets macOS align wakeups with system ticks)
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
            self.tickCount += 1
            self.sampleMetrics(includeSlowSensors: self.tickCount % 2 == 0)
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        telemetryTimer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        telemetryTimer?.invalidate()
        fnFallbackPollTimer?.invalidate()
        audioSpectrumTap.stop()
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m) }
        DistributedNotificationCenter.default().removeObserver(self)
        remoteAlertServer.stop()
        FanController.shared.restoreAutoOnTerminationSync()
        AudioController.shared.restoreMicrophonesOnTerminationSync()
        KeepAwakeManager.shared.disable()
        touchBarController.dismiss()
    }

    // MARK: - Telemetry Sampling (offloaded to .utility background queue to keep main thread 100% silky for 60 FPS UI)
    private func sampleMetrics(includeSlowSensors: Bool) {
        let keepAwake = KeepAwakeManager.shared.isActive
        let currentTick = tickCount
        let paused = isPaused
        let asleep = isScreenAsleep
        let inspectorOpen = touchBarController.cockpitView.isAgentInspectorOpen
        let waveformVisible = touchBarController.cockpitView.isWaveformVisible
        let needsUnivSignal = touchBarController.cockpitView.needsUniversalAudioSignal

        audioSpectrumTap.setVisibility(waveformVisible: waveformVisible, needsUniversalSignal: needsUnivSignal)

        if !paused && !asleep {
            // 3s cadence is plenty: playback notifications call nudgeWake() immediately and analyzeFrame() handles silence fade-out in 1.25s.
            if currentTick % 3 == 0 {
                audioSpectrumTap.checkOutputActivity()
            }
            if currentTick % 2 == 0 {
                agentMonitor.poll(forceStats: false, inspectorOpen: inspectorOpen)
            }
        }

        telemetryQueue.async { [weak self] in
            guard let self = self, !self.isSamplingTelemetry else { return }
            self.isSamplingTelemetry = true
            defer { self.isSamplingTelemetry = false }

            let cpu = self.cpuSampler.sample()
            let mem = self.memorySampler.sample()
            let pwr = self.powerSampler.sample()
            let net = self.networkSampler.sample()

            self.telemetryMetrics.cpuTotal = cpu.total
            self.telemetryMetrics.cpuUser = cpu.user
            self.telemetryMetrics.cpuSystem = cpu.system
            self.telemetryMetrics.loadAvg1m = cpu.loadAvg1m
            self.telemetryMetrics.coreLoads = cpu.perCore
            Self.appendCapped(&self.telemetryMetrics.cpuHistory, cpu.total, maxCount: 48)

            self.telemetryMetrics.memUsedGB = mem.usedGB
            self.telemetryMetrics.memTotalGB = mem.totalGB
            self.telemetryMetrics.memAppGB = mem.appGB
            self.telemetryMetrics.memWiredGB = mem.wiredGB
            self.telemetryMetrics.memCompressedGB = mem.compressedGB
            self.telemetryMetrics.memCachedGB = mem.cachedGB
            self.telemetryMetrics.memActiveFrac = mem.activeFrac
            self.telemetryMetrics.memWiredFrac = mem.wiredFrac
            self.telemetryMetrics.memCompressedFrac = mem.compressedFrac
            self.telemetryMetrics.swapUsedGB = mem.swapUsedGB
            self.telemetryMetrics.swapTotalGB = mem.swapTotalGB
            let memPct = mem.totalGB > 0 ? min(100.0, max(0.0, (mem.usedGB / mem.totalGB) * 100.0)) : 0
            Self.appendCapped(&self.telemetryMetrics.memHistory, memPct, maxCount: 48)

            self.telemetryMetrics.powerWatts = pwr.systemDrawWatts
            self.telemetryMetrics.chargerInWatts = pwr.chargerInWatts
            self.telemetryMetrics.batteryNetWatts = pwr.batteryNetWatts
            self.telemetryMetrics.adapterMaxWatts = pwr.adapterMaxWatts
            self.telemetryMetrics.batteryPercent = pwr.batteryPercent
            self.telemetryMetrics.batteryHealthPct = pwr.batteryHealthPct
            self.telemetryMetrics.batteryCycleCount = pwr.batteryCycleCount
            self.telemetryMetrics.batteryTempC = pwr.batteryTempC
            self.telemetryMetrics.batteryVoltageV = pwr.batteryVoltageV
            self.telemetryMetrics.isPluggedIn = pwr.isPluggedIn
            self.telemetryMetrics.isCharging = pwr.isCharging
            self.telemetryMetrics.minutesRemaining = pwr.minutesRemaining
            Self.appendCapped(&self.telemetryMetrics.powerHistory, pwr.systemDrawWatts, maxCount: 48)
            Self.appendCapped(&self.telemetryMetrics.chargerInHistory, pwr.chargerInWatts, maxCount: 48)

            self.telemetryMetrics.netDownBps = net.downBps
            self.telemetryMetrics.netUpBps = net.upBps
            Self.appendCapped(&self.telemetryMetrics.netDownHistory, net.downBps, maxCount: 36)
            Self.appendCapped(&self.telemetryMetrics.netUpHistory, net.upBps, maxCount: 36)
            self.telemetryMetrics.primaryInterface = net.primaryInterface
            self.telemetryMetrics.localIPv4 = net.localIPv4
            self.telemetryMetrics.sessionDownBytes = net.sessionDownBytes
            self.telemetryMetrics.sessionUpBytes = net.sessionUpBytes
            self.telemetryMetrics.tailscaleActive = net.tailscaleActive
            self.telemetryMetrics.vpnActive = net.vpnActive
            self.telemetryMetrics.proxyActive = net.proxyActive

            if includeSlowSensors {
                let th = self.thermalSampler.sample()
                self.telemetryMetrics.socTempC = th.socTempC
                self.telemetryMetrics.socPeakTempC = th.socPeakTempC
                self.telemetryMetrics.pCoreTempC = th.pCoreTempC
                self.telemetryMetrics.eCoreTempC = th.eCoreTempC
                self.telemetryMetrics.socClusterTempC = th.socClusterTempC
                self.telemetryMetrics.fanAvailable = th.fanAvailable
                self.telemetryMetrics.fanRPM = th.fanRPM
                self.telemetryMetrics.fanMinRPM = th.fanMinRPM
                self.telemetryMetrics.fanMaxRPM = th.fanMaxRPM
                self.telemetryMetrics.thermalStateRaw = th.thermalStateRaw
            }
            if self.telemetryMetrics.socTempC > 0 {
                Self.appendCapped(&self.telemetryMetrics.tempHistory, self.telemetryMetrics.socTempC, maxCount: 48)
            }

            self.telemetryMetrics.keepAwakeActive = keepAwake
            self.telemetryMetrics.timestamp = Date()

            let snapshot = self.telemetryMetrics
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
                var latest = snapshot
                latest.keepAwakeActive = KeepAwakeManager.shared.isActive
                self.metrics = latest
                self.touchBarController.update(metrics: latest)
            }
        }
    }

    @inline(__always)
    private static func appendCapped(_ arr: inout [Double], _ val: Double, maxCount: Int) {
        if arr.count < maxCount {
            arr.append(val)
        } else {
            arr.removeFirst(arr.count - maxCount + 1)
            arr.append(val)
        }
    }

    // MARK: - Single-Tap Fn Toggle Monitor (100% Event-Driven: 0 Wakeups/sec when Accessibility is active!)
    private func setupFnKeyMonitor() {
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let fnDown = event.modifierFlags.contains(.function)
            let otherMods = !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            self?.processFnState(fnDown: fnDown, otherModsDown: otherMods)
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let fnDown = event.modifierFlags.contains(.function)
            let otherMods = !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            self?.processFnState(fnDown: fnDown, otherModsDown: otherMods)
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            if self?.fnCurrentlyDown == true {
                self?.fnComboUsed = true
            }
        }

        // Only enable fallback polling if Accessibility isn't granted yet;
        // once granted, NSEvent global flagsChanged is 100% event-driven (0 idle wakeups!).
        updateFnFallbackPolling()
    }

    private func updateFnFallbackPolling() {
        if TBIsAccessibilityTrusted(false) {
            fnFallbackPollTimer?.invalidate()
            fnFallbackPollTimer = nil
        } else if fnFallbackPollTimer == nil {
            let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
                guard let self = self, !self.isScreenAsleep else { return }
                let flags = CGEventSource.flagsState(.combinedSessionState)
                let fnDown = flags.contains(.maskSecondaryFn)
                let otherMods = !flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
                self.processFnState(fnDown: fnDown, otherModsDown: otherMods)
            }
            timer.tolerance = 0.015
            RunLoop.main.add(timer, forMode: .common)
            fnFallbackPollTimer = timer
        }
    }

    private func processFnState(fnDown: Bool, otherModsDown: Bool) {
        let apply = { [weak self] in
            guard let self = self else { return }
            let now = ProcessInfo.processInfo.systemUptime

            if fnDown {
                if !self.fnCurrentlyDown {
                    self.fnCurrentlyDown = true
                    self.fnDownTimestamp = now
                    self.fnComboUsed = otherModsDown
                } else if otherModsDown {
                    self.fnComboUsed = true
                }
            } else if self.fnCurrentlyDown {
                // Clean solo Fn tap (< 0.45s, no combo) -> Pause (restore native macOS bar) / Resume Cockpit
                self.fnCurrentlyDown = false
                let heldDuration = now - self.fnDownTimestamp
                if !self.fnComboUsed && heldDuration < 0.45 {
                    self.togglePause()
                }
                self.fnComboUsed = false
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    // MARK: - Coding Agent & Build Completion Notifications (Zero-Polling DistributedNotificationCenter)
    private func setupAgentNotificationObserver() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleAgentReadyNotification(_:)),
            name: Notification.Name("com.mebin.touchbarcockpit.agentReady"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleCommandDoneNotification(_:)),
            name: Notification.Name("com.mebin.touchbarcockpit.cmdDone"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleAirPodsToastNotification(_:)),
            name: Notification.Name("com.mebin.touchbarcockpit.airpodsToast"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func handleAgentReadyNotification(_ notification: Notification) {
        guard !isPaused, !isScreenAsleep else { return }
        let agent = (notification.object as? String) ?? "Agent"
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let inTerminal = Self.isTerminalApp(NSWorkspace.shared.frontmostApplication)
            let shouldPersist = !inTerminal
            self.agentMonitor.markHookEvent(agentName: agent, waiting: shouldPersist)
            self.touchBarController.triggerAgentFlash(agent: agent, persistBanner: shouldPersist)
        }
    }

    @objc private func handleCommandDoneNotification(_ notification: Notification) {
        guard !isPaused, !isScreenAsleep else { return }
        let raw = (notification.object as? String) ?? "ok||Command"
        let parts = raw.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let ok = (parts.first.map(String.init)?.lowercased() ?? "ok") == "ok"
        let duration = parts.count >= 2 ? String(parts[1]) : ""
        let command = parts.count >= 3 ? String(parts[2]) : "Command"
        DispatchQueue.main.async { [weak self] in
            self?.touchBarController.triggerCommandFlash(ok: ok, command: command, duration: duration)
        }
    }

    @objc private func handleAirPodsToastNotification(_ notification: Notification) {
        guard !isPaused, !isScreenAsleep else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cur = AudioController.shared.currentOutputDevice()
            let name = (cur?.isAirPods == true) ? cur!.name : "AirPods Pro"
            let bat = AudioController.shared.fetchBluetoothBatterySync(matching: "AirPods")
            DispatchQueue.main.async {
                self?.touchBarController.cockpitView.showAirPodsBatteryToast(
                    deviceName: bat?.deviceName ?? name,
                    battery: bat,
                    duration: 5.2
                )
            }
        }
    }

    // MARK: - Remote SSH Alerts (Zero-Polling Authenticated Unix Socket)
    private func setupRemoteAlertServer() {
        remoteAlertServer.onAgentReady = { [weak self] agent in
            guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
            let shouldPersist = !Self.isTerminalApp(NSWorkspace.shared.frontmostApplication)
            self.touchBarController.triggerAgentFlash(agent: agent, persistBanner: shouldPersist)
        }
        remoteAlertServer.onCommandDone = { [weak self] ok, command, duration in
            guard let self = self, !self.isPaused, !self.isScreenAsleep else { return }
            self.touchBarController.triggerCommandFlash(ok: ok, command: command, duration: duration)
        }
        remoteAlertServer.start()
    }

    // MARK: - Callbacks & Sleep/Wake Resilience
    private static let terminalBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.apple.Terminal"
    ]

    private func setupCallbacks() {
        touchBarController.cockpitView.onToggleKeepAwake = { [weak self] in
            self?.toggleKeepAwake()
        }
        touchBarController.cockpitView.onToggleMicMute = { [weak self] in
            self?.toggleMicMute()
        }
        touchBarController.cockpitView.onUnmuteMic = { [weak self] in
            AudioController.shared.setSystemMicMuted(false)
            self?.micMuteMenuItem?.state = .off
        }
        touchBarController.cockpitView.onFocusTerminal = {
            Self.focusRunningTerminal()
        }
        touchBarController.cockpitView.onRefreshAgentStats = { [weak self] in
            self?.agentMonitor.poll(forceStats: true, inspectorOpen: true)
        }
        touchBarController.cockpitView.onCycleAgentHarness = { [weak self] in
            self?.agentMonitor.cycleActiveHarness()
        }
        touchBarController.cockpitView.onRefreshFanState = {
            FanController.shared.refreshSnapshotAsync()
        }
        touchBarController.cockpitView.onSetFanAuto = {
            FanController.shared.setAuto()
        }
        touchBarController.cockpitView.onSetFanFullBlast = {
            FanController.shared.setFullBlast()
        }
        touchBarController.cockpitView.onSetFanCustomRPM = { rpm, debounced in
            FanController.shared.setCustomRPM(rpm, debounced: debounced)
        }
    }

    private static func isTerminalApp(_ app: NSRunningApplication?) -> Bool {
        guard let app = app else { return false }
        if let bid = app.bundleIdentifier, terminalBundleIDs.contains(bid) {
            return true
        }
        if let name = app.localizedName?.lowercased(),
           name.contains("ghostty") || name == "kitty" || name.contains("iterm") || name == "warp" || name == "terminal" {
            return true
        }
        return false
    }

    private static func focusRunningTerminal() {
        let running = NSWorkspace.shared.runningApplications
        // Prefer Ghostty first, then any other running terminal
        let priority = ["com.mitchellh.ghostty", "net.kovidgoyal.kitty", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.apple.Terminal"]
        for bid in priority {
            if let app = running.first(where: { $0.bundleIdentifier == bid }) {
                app.activate()
                return
            }
        }
        if let app = running.first(where: { isTerminalApp($0) }) {
            app.activate()
        }
    }

    private func setupSystemObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        let reattachSelector = #selector(handleSystemWake)

        ws.addObserver(self, selector: #selector(handleAppActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleAppTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleSystemSleep), name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleSystemSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleSystemSleep), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: reattachSelector, name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: reattachSelector, name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: reattachSelector, name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: reattachSelector, name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func handleAppActivated(_ notification: Notification) {
        if fnFallbackPollTimer != nil {
            updateFnFallbackPolling()
        }
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if Self.isTerminalApp(app) {
            touchBarController.clearWaitingAgent()
            agentMonitor.clearWaiting()
        }
    }

    @objc private func handleAppTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier else { return }
        MediaController.shared.handleAppTerminated(bundleID: bid)
    }

    @objc private func handleSystemSleep() {
        isScreenAsleep = true
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        fnFallbackPollTimer?.invalidate()
        fnFallbackPollTimer = nil
        audioSpectrumTap.stop()
        AudioController.shared.setPollingSuspended(true)
        touchBarController.setMascotAnimationAllowed(false)
    }

    @objc private func handleSystemWake() {
        isScreenAsleep = false
        updateFnFallbackPolling()
        if !isPaused && telemetryTimer == nil {
            startTelemetryTimer()
        }
        guard !isPaused else { return }
        AudioController.shared.setPollingSuspended(false)
        AudioController.shared.reconcileMicStateAfterWake()
        touchBarController.setMascotAnimationAllowed(true)
        agentMonitor.poll(forceStats: true, inspectorOpen: touchBarController.cockpitView.isAgentInspectorOpen)
        // Re-present slightly after wake so TouchBarServer is ready
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.touchBarController.reattach()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.touchBarController.reattach()
        }
    }

    // MARK: - Minimal Menu Bar Control
    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusBarIcon()

        let menu = NSMenu()
        menu.delegate = self

        summaryMenuItem = NSMenuItem(title: "TouchBarCockpit", action: nil, keyEquivalent: "")
        summaryMenuItem.isEnabled = false
        menu.addItem(summaryMenuItem)
        menu.addItem(.separator())

        let hintItem = NSMenuItem(title: "2F: Vol · 3F: Bright · 4F: Kbd Light · Long-Press: Media · Fn: Pause", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)
        menu.addItem(.separator())

        accessibilityMenuItem = NSMenuItem(title: "Enable macOS HUD Popup (Accessibility)...", action: #selector(requestAccessibility), keyEquivalent: "")
        accessibilityMenuItem.target = self
        menu.addItem(accessibilityMenuItem)
        updateAccessibilityMenuItem()

        micMuteMenuItem = NSMenuItem(title: "Mute Microphone (OS-Wide)", action: #selector(toggleMicMute), keyEquivalent: "")
        micMuteMenuItem.target = self
        micMuteMenuItem.state = AudioController.shared.isSystemMicMuted ? .on : .off
        menu.addItem(micMuteMenuItem)

        autoMuteMicMenuItem = NSMenuItem(title: "Keep Mic Muted When Idle", action: #selector(toggleAutoMuteMic), keyEquivalent: "")
        autoMuteMicMenuItem.target = self
        autoMuteMicMenuItem.state = AudioController.shared.autoMuteMicWhenIdle ? .on : .off
        menu.addItem(autoMuteMicMenuItem)

        fanControlMenuItem = NSMenuItem(title: "Fan Control (SMC Helper)", action: #selector(toggleFanControl), keyEquivalent: "")
        fanControlMenuItem.target = self
        fanControlMenuItem.state = FanController.shared.isEnabled ? .on : .off
        menu.addItem(fanControlMenuItem)

        uninstallFanHelperMenuItem = NSMenuItem(title: "Uninstall Fan Helper…", action: #selector(uninstallFanHelper), keyEquivalent: "")
        uninstallFanHelperMenuItem.target = self
        uninstallFanHelperMenuItem.isHidden = !FanController.shared.isHelperInstalled
        menu.addItem(uninstallFanHelperMenuItem)

        keepAwakeMenuItem = NSMenuItem(title: "Keep Awake", action: #selector(toggleKeepAwake), keyEquivalent: "")
        keepAwakeMenuItem.target = self
        menu.addItem(keepAwakeMenuItem)

        pauseMenuItem = NSMenuItem(title: "Pause (Restore Native Bar)", action: #selector(togglePause), keyEquivalent: "")
        pauseMenuItem.target = self
        menu.addItem(pauseMenuItem)

        let reattachItem = NSMenuItem(title: "Re-attach Touch Bar", action: #selector(reattachNow), keyEquivalent: "r")
        reattachItem.target = self
        menu.addItem(reattachItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit TouchBarCockpit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStatusBarIcon() {
        guard let btn = statusItem?.button else { return }
        btn.image = isPaused ? pausedMenuIcon : activeMenuIcon
        btn.imagePosition = .imageOnly
    }

    /// Draws a crisp macOS template menu bar icon depicting a Touch Bar strip with live telemetry
    /// indicators sitting above a minimalist MacBook keyboard row.
    private static func makeTouchBarMenuIcon(paused: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 24, height: 18), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            let barRect = CGRect(x: 1.5, y: 8.2, width: 21.0, height: 7.4)
            let barPath = CGPath(roundedRect: barRect, cornerWidth: 2.3, cornerHeight: 2.3, transform: nil)

            if paused {
                // Hollow dimmed Touch Bar strip when paused (native macOS bar active)
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.48).cgColor)
                ctx.setLineWidth(1.35)
                ctx.addPath(barPath)
                ctx.strokePath()
            } else {
                // Solid OLED Touch Bar strip with crisp knocked-out telemetry bar, core/EQ bars & status dot
                ctx.setFillColor(NSColor.black.cgColor)
                let combined = CGMutablePath()
                combined.addPath(barPath)

                let midY = barRect.midY
                let cutouts: [CGRect] = [
                    CGRect(x: 3.7,  y: midY - 0.9, width: 5.3,  height: 1.8), // telemetry gauge
                    CGRect(x: 10.8, y: midY - 1.5, width: 1.35, height: 3.0), // bar 1
                    CGRect(x: 12.9, y: midY - 2.3, width: 1.35, height: 4.6), // bar 2
                    CGRect(x: 15.0, y: midY - 1.8, width: 1.35, height: 3.6), // bar 3
                    CGRect(x: 18.1, y: midY - 1.05, width: 2.1, height: 2.1)  // live status dot
                ]
                for (i, cr) in cutouts.enumerated() {
                    if i == cutouts.count - 1 {
                        combined.addEllipse(in: cr)
                    } else {
                        combined.addPath(CGPath(roundedRect: cr, cornerWidth: 0.65, cornerHeight: 0.65, transform: nil))
                    }
                }
                ctx.addPath(combined)
                ctx.fillPath(using: .evenOdd)
            }

            // Minimalist 5-key MacBook keyboard row underneath the Touch Bar
            let keyAlpha: CGFloat = paused ? 0.30 : 0.55
            ctx.setFillColor(NSColor.black.withAlphaComponent(keyAlpha).cgColor)
            let keyY: CGFloat = 2.8
            let keyH: CGFloat = 2.6
            let keyW: CGFloat = 3.3
            let keyGap: CGFloat = 1.05
            for i in 0..<5 {
                let kx = 1.65 + CGFloat(i) * (keyW + keyGap)
                let kr = CGRect(x: kx, y: keyY, width: keyW, height: keyH)
                ctx.addPath(CGPath(roundedRect: kr, cornerWidth: 0.85, cornerHeight: 0.85, transform: nil))
                ctx.fillPath()
            }
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = paused ? "TouchBarCockpit (Paused)" : "TouchBarCockpit"
        return img
    }

    // MARK: - NSMenuDelegate (Update menu items only when actually opened — zero idle churn)
    func menuWillOpen(_ menu: NSMenu) {
        updateMenuSummary()
        updateFnFallbackPolling()
    }

    private func updateMenuSummary() {
        let tempStr = metrics.socTempC > 0 ? String(format: "%.0f°C", metrics.socTempC) : "--°C"
        let pwrStr = metrics.isPluggedIn
            ? String(format: "Draw %.1fW / In %.1fW", metrics.powerWatts, metrics.chargerInWatts)
            : String(format: "Draw %.1fW", metrics.powerWatts)
        summaryMenuItem.title = String(
            format: "CPU %.0f%% · RAM %.1fG · %@ · %@",
            metrics.cpuTotal, metrics.memUsedGB, tempStr, pwrStr
        )
        micMuteMenuItem.state = AudioController.shared.isSystemMicMuted ? .on : .off
        autoMuteMicMenuItem.state = AudioController.shared.autoMuteMicWhenIdle ? .on : .off
        fanControlMenuItem.state = FanController.shared.isEnabled ? .on : .off
        uninstallFanHelperMenuItem.isHidden = !FanController.shared.isHelperInstalled
        keepAwakeMenuItem.state = KeepAwakeManager.shared.isActive ? .on : .off
        updateAccessibilityMenuItem()
    }

    private func updateAccessibilityMenuItem() {
        let trusted = TBIsAccessibilityTrusted(false)
        if trusted {
            accessibilityMenuItem.title = "macOS Main-Display HUD: Active ✓"
            accessibilityMenuItem.isEnabled = false
        } else {
            accessibilityMenuItem.title = "Enable macOS HUD Popup (Grant Accessibility)..."
            accessibilityMenuItem.isEnabled = true
        }
    }

    @objc private func requestAccessibility() {
        _ = TBIsAccessibilityTrusted(true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleMicMute() {
        let muted = AudioController.shared.toggleSystemMicMute()
        micMuteMenuItem?.state = muted ? .on : .off
    }

    @objc private func toggleAutoMuteMic() {
        let next = !AudioController.shared.autoMuteMicWhenIdle
        AudioController.shared.setAutoMuteMicWhenIdle(next)
        autoMuteMicMenuItem?.state = next ? .on : .off
        micMuteMenuItem?.state = AudioController.shared.isSystemMicMuted ? .on : .off
    }

    @objc private func toggleFanControl() {
        FanController.shared.toggleEnabledFromMenuBar()
    }

    @objc private func uninstallFanHelper() {
        FanController.shared.uninstallHelperFromMenuBar()
    }

    @objc private func toggleKeepAwake() {
        let active = KeepAwakeManager.shared.toggle()
        metrics.keepAwakeActive = active
        keepAwakeMenuItem.state = active ? .on : .off
        touchBarController.update(metrics: metrics)
        touchBarController.cockpitView.showTransientToast(
            title: "KEEP AWAKE",
            detail: active ? "Display sleep prevented (☕ Active)" : "Normal sleep restored",
            accent: active ? NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0) : NSColor.systemGray,
            duration: 1.8
        )
    }

    @objc private func togglePause() {
        isPaused.toggle()
        if isPaused {
            telemetryTimer?.invalidate()
            telemetryTimer = nil
            audioSpectrumTap.stop()
            AudioController.shared.setPollingSuspended(true)
            touchBarController.setMascotAnimationAllowed(false)
            touchBarController.dismiss()
            pauseMenuItem.title = "Resume Cockpit"
        } else {
            touchBarController.present()
            touchBarController.setMascotAnimationAllowed(true)
            AudioController.shared.setPollingSuspended(false)
            sampleMetrics(includeSlowSensors: true)
            agentMonitor.poll(forceStats: true, inspectorOpen: false)
            startTelemetryTimer()
            audioSpectrumTap.checkOutputActivity()
            pauseMenuItem.title = "Pause (Restore Native Bar)"
        }
        updateStatusBarIcon()
    }

    @objc private func reattachNow() {
        isPaused = false
        pauseMenuItem.title = "Pause (Restore Native Bar)"
        updateStatusBarIcon()
        touchBarController.present()
        AudioController.shared.setPollingSuspended(false)
        if telemetryTimer == nil {
            startTelemetryTimer()
        }
        audioSpectrumTap.checkOutputActivity()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
