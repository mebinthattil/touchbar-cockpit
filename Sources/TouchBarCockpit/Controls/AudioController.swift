import AppKit
import Foundation
import CoreAudio
import AudioToolbox
import IOKit.ps
import CPrivateAPIs

@_silgen_name("IOPSCopyPowerSourcesByType")
private func TBAudioCopyPowerSourcesByType(_ type: Int32) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOPSAccNotificationCreateRunLoopSource")
private func TBAudioCreateAccessoryPSNotificationSource(
    _ callback: @escaping @convention(c) (UnsafeMutableRawPointer?) -> Void,
    _ context: UnsafeMutableRawPointer?
) -> Unmanaged<CFRunLoopSource>?

struct AudioOutputDevice: Equatable {
    let id: AudioDeviceID
    let name: String
    let transportType: UInt32
    let isDefault: Bool

    var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth ||
        transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    var isBuiltIn: Bool {
        transportType == kAudioDeviceTransportTypeBuiltIn
    }

    var isAirPods: Bool {
        let lower = name.lowercased()
        return lower.contains("airpods")
    }

    var sfSymbol: String {
        let lower = name.lowercased()
        if lower.contains("airpods pro") { return "airpodspro" }
        if lower.contains("airpods max") { return "airpodsmax" }
        if lower.contains("airpods")     { return "airpods" }
        if isBluetooth || lower.contains("headphone") || lower.contains("buds") || lower.contains("jbl") || lower.contains("sony") || lower.contains("bose") || lower.contains("beats") {
            return "headphones"
        }
        if isBuiltIn { return "laptopspeaker.fill" }
        return "hifispeaker.fill"
    }
}

struct BluetoothBatteryInfo: Equatable {
    let deviceName: String
    let left: String?
    let right: String?
    let caseLevel: String?
    let main: String?
    var isLeftCharging: Bool = false
    var isRightCharging: Bool = false
    var isCaseCharging: Bool = false
    var isMainCharging: Bool = false

    var isAnyBudCharging: Bool {
        isLeftCharging || isRightCharging || isMainCharging
    }

    var formattedDetail: String {
        var parts: [String] = []
        if let l = left { parts.append("L \(isLeftCharging ? "⚡" : "")\(l)") }
        if let r = right { parts.append("R \(isRightCharging ? "⚡" : "")\(r)") }
        if let c = caseLevel { parts.append("Case \(isCaseCharging ? "⚡" : "")\(c)") }
        if parts.isEmpty, let m = main {
            parts.append("Battery \(isMainCharging ? "⚡" : "")\(m)")
        }
        return parts.joined(separator: " · ")
    }
}

enum AirPodsListeningMode: UInt32, CaseIterable, Equatable {
    case off = 1
    case transparency = 3
    case adaptive = 4
    case noiseCancellation = 2

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .transparency: return "TRANSPARENT"
        case .adaptive: return "ADAPTIVE"
        case .noiseCancellation: return "NOISE CANCEL"
        }
    }

    var sfSymbol: String {
        switch self {
        case .off: return "person.fill"
        case .transparency: return "person.wave.2.fill"
        case .adaptive: return "sparkles"
        case .noiseCancellation: return "waveform.and.person.filled"
        }
    }

    static let displayOrder: [AirPodsListeningMode] = [.off, .transparency, .adaptive, .noiseCancellation]
}

enum AirPodsEarPlacement: UInt32, Equatable {
    case unknown = 0
    case inEar = 1
    case outOfEar = 2
    case inCase = 3
}

struct AirPodsControlSnapshot: Equatable {
    let deviceID: AudioDeviceID
    let currentMode: AirPodsListeningMode?
    let supportedModes: [AirPodsListeningMode]
    let canSetMode: Bool
    let leftPlacement: AirPodsEarPlacement
    let rightPlacement: AirPodsEarPlacement
}

final class AudioController {
    static let shared = AudioController()

    // BTAudioHAL native CoreAudio selectors for Apple AirPods listening modes & ear placement
    private static let propListeningMode: AudioObjectPropertySelector = 0x6C73_746D        // 'lstm'
    private static let propListeningModeSupport: AudioObjectPropertySelector = 0x6C73_6D73 // 'lsms'
    private static let propEarPlacement: AudioObjectPropertySelector = 0x6965_7362         // 'iesb'
    private static let propPrimaryEar: AudioObjectPropertySelector = 0x7072_6973           // 'pris'
    private static let cachedCaseBatteryDefaultsKey = "TouchBarCockpit.cachedCaseBatteryByDevice"

    private let btQueue = DispatchQueue(label: "com.mebin.touchbarcockpit.btbattery", qos: .utility)
    private let caseBatteryCacheLock = NSLock()
    private var cachedCaseBatteryByDevice: [String: String] = (
        UserDefaults.standard.dictionary(forKey: AudioController.cachedCaseBatteryDefaultsKey) as? [String: String]
    ) ?? [:]
    private var listenersInstalled = false
    private var lastKnownDefaultID: AudioDeviceID = 0
    private var lastKnownBTDeviceIDs: Set<AudioDeviceID> = []
    private var lastToastTime: CFAbsoluteTime = 0
    private var lastBTBatteryFetchTime: CFAbsoluteTime = 0
    private var lastBTBatteryCache: BluetoothBatteryInfo? = nil
    private var lastKnownAirPodsDeviceID: AudioDeviceID? = nil
    private var isPollingSuspended: Bool = false
    private var airpodsRefreshTimer: DispatchSourceTimer?
    private var observedAirPodsDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var observedAirPodsModeListener: AudioObjectPropertyListenerBlock?
    private var observedAirPodsEarListener: AudioObjectPropertyListenerBlock?
    private var accessoryPSRunLoopSource: CFRunLoopSource?
    private var pendingAccessoryPSRefresh: DispatchWorkItem?
    private var lastEmittedAirPodsName: String?
    private var lastEmittedAirPodsBattery: BluetoothBatteryInfo?

    // Event-driven OS-wide Microphone Activity & Mute State (dedicated queue, zero polling!)
    private static let autoMuteMicDefaultsKey = "TouchBarCockpit.autoMuteMicWhenIdle"
    private static let savedMicGainDefaultsKey = "TouchBarCockpit.savedMicGainByUID"
    private let micQueue = DispatchQueue(label: "com.mebin.touchbarcockpit.mic", qos: .userInteractive)
    private var observedInputDeviceListeners: [AudioDeviceID: (run: AudioObjectPropertyListenerBlock?, mute: AudioObjectPropertyListenerBlock?, vol: AudioObjectPropertyListenerBlock?)] = [:]
    private var savedInputVolumeByDevice: [AudioDeviceID: Float32] = [:]
    private var savedInputVolumeByUID: [String: Float32] = {
        guard let raw = UserDefaults.standard.dictionary(forKey: AudioController.savedMicGainDefaultsKey) as? [String: NSNumber] else {
            return [:]
        }
        var out: [String: Float32] = [:]
        for (k, v) in raw {
            let f = v.floatValue
            if f >= 0.05 && f <= 1.0 { out[k] = f }
        }
        return out
    }()
    private var unmutableInputDeviceIDs: Set<AudioDeviceID> = []
    private var enforceRateByDevice: [AudioDeviceID: (windowStart: CFAbsoluteTime, count: Int)] = [:]
    private let micStateLock = NSLock()
    private var isMicInUseState: Bool = false
    private var isSystemMicMutedState: Bool = false
    private var autoMuteMicWhenIdleState: Bool = UserDefaults.standard.bool(forKey: AudioController.autoMuteMicDefaultsKey)
    private var pendingAutoMuteWorkItem: DispatchWorkItem? = nil
    private var pendingUnmuteVerifyItems: [DispatchWorkItem] = []
    private var lastMicRequestFlashTime: CFAbsoluteTime = 0

    /// Fired on DispatchQueue.main when a Bluetooth headset connects or default output changes (event-driven, 0 polling).
    var onOutputDeviceChanged: ((_ device: AudioOutputDevice, _ battery: BluetoothBatteryInfo?, _ showToast: Bool) -> Void)?

    /// Fired on DispatchQueue.main whenever connected AirPods presence or battery changes (nil when disconnected).
    var onAirPodsStatusChanged: ((_ deviceName: String?, _ battery: BluetoothBatteryInfo?) -> Void)?

    /// Fired on DispatchQueue.main whenever any app starts/stops using a microphone or OS mic mute changes (0 polling).
    var onMicStatusChanged: ((_ isInUse: Bool, _ isMuted: Bool) -> Void)?

    /// Fired on DispatchQueue.main when an app opens the microphone while OS mic is muted (drives full-bar alert flash).
    var onMicRequestedWhileMuted: ((_ appName: String) -> Void)?

    // MARK: - Event-Driven CoreAudio Output & AirPods Connection Listeners (Zero Polling)
    func startDeviceObservers() {
        guard !listenersInstalled else { return }
        listenersInstalled = true

        lastKnownDefaultID = defaultOutputDeviceID() ?? 0
        lastKnownBTDeviceIDs = Set(listOutputDevices().filter { $0.isBluetooth }.map { $0.id })

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            btQueue
        ) { [weak self] _, _ in
            self?.handleDefaultOutputChanged()
        }

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            btQueue
        ) { [weak self] _, _ in
            self?.handleDeviceListChanged()
        }

        var defaultInAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultInAddr,
            micQueue
        ) { [weak self] _, _ in
            self?.handleDefaultInputChanged()
        }

        // Event-driven IOKit Accessory Power Source listener (instant updates when AirPods/Case start or stop charging!)
        if accessoryPSRunLoopSource == nil {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            if let src = TBAudioCreateAccessoryPSNotificationSource({ rawCtx in
                guard let rawCtx = rawCtx else { return }
                let controller = Unmanaged<AudioController>.fromOpaque(rawCtx).takeUnretainedValue()
                controller.handleAccessoryPowerSourceNotification()
            }, ctx)?.takeRetainedValue() {
                accessoryPSRunLoopSource = src
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            }
        }

        // Populate connected AirPods & Microphone observers immediately on launch (0 polling)
        btQueue.async { [weak self] in
            self?.refreshConnectedAirPodsSync(force: true)
        }
        micQueue.async { [weak self] in
            self?.refreshInputDeviceObserversSync(forceNotify: true, initialStartup: true)
        }
    }

    /// Suspends the 90s Bluetooth battery timer during display sleep or Cockpit pause (0 sleep wakeups!).
    func setPollingSuspended(_ suspended: Bool) {
        btQueue.async { [weak self] in
            guard let self = self, self.isPollingSuspended != suspended else { return }
            self.isPollingSuspended = suspended
            if suspended {
                self.stopAirPodsRefreshTimer()
            } else {
                let outputs = self.listOutputDevices()
                if let airpods = outputs.first(where: { $0.isAirPods }) {
                    self.lastKnownAirPodsDeviceID = airpods.id
                    self.ensureAirPodsRefreshTimer()
                    if (CFAbsoluteTimeGetCurrent() - self.lastBTBatteryFetchTime) >= 30.0 {
                        self.refreshConnectedAirPodsSync(force: true)
                    }
                } else {
                    self.lastKnownAirPodsDeviceID = nil
                    self.stopAirPodsRefreshTimer()
                    DispatchQueue.main.async { [weak self] in
                        self?.onAirPodsStatusChanged?(nil, nil)
                    }
                }
            }
        }
    }

    private func handleAccessoryPowerSourceNotification() {
        btQueue.async { [weak self] in
            guard let self = self, !self.isPollingSuspended, self.lastKnownAirPodsDeviceID != nil else { return }
            self.pendingAccessoryPSRefresh?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.refreshConnectedAirPodsSync(force: true)
            }
            self.pendingAccessoryPSRefresh = work
            self.btQueue.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
    }

    private func refreshConnectedAirPodsSync(force: Bool = false) {
        guard !isPollingSuspended else { return }
        let outputs = listOutputDevices()
        if let airpods = outputs.first(where: { $0.isAirPods }) {
            let presenceChanged = (lastKnownAirPodsDeviceID != airpods.id)
            lastKnownAirPodsDeviceID = airpods.id
            if !force && !presenceChanged {
                ensureAirPodsRefreshTimer()
                return
            }
            let bat = fetchBluetoothBatterySync(matching: airpods.name, force: force)
            ensureAirPodsRefreshTimer()
            let resolvedName = bat?.deviceName ?? airpods.name
            if !presenceChanged && resolvedName == lastEmittedAirPodsName && bat == lastEmittedAirPodsBattery {
                return
            }
            lastEmittedAirPodsName = resolvedName
            lastEmittedAirPodsBattery = bat
            DispatchQueue.main.async { [weak self] in
                self?.onAirPodsStatusChanged?(resolvedName, bat)
            }
        } else {
            let wasConnected = (lastKnownAirPodsDeviceID != nil)
            lastKnownAirPodsDeviceID = nil
            lastBTBatteryCache = nil
            lastEmittedAirPodsName = nil
            lastEmittedAirPodsBattery = nil
            stopAirPodsRefreshTimer()
            if wasConnected || force {
                DispatchQueue.main.async { [weak self] in
                    self?.onAirPodsStatusChanged?(nil, nil)
                }
            }
        }
    }

    /// Gently refreshes AirPods battery every 90s ONLY while AirPods are connected & awake; stops immediately on disconnect/sleep.
    private func ensureAirPodsRefreshTimer() {
        guard !isPollingSuspended, airpodsRefreshTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: btQueue)
        timer.schedule(deadline: .now() + 90.0, repeating: 90.0, leeway: .seconds(10))
        timer.setEventHandler { [weak self] in
            self?.refreshConnectedAirPodsSync(force: true)
        }
        timer.resume()
        airpodsRefreshTimer = timer
    }

    private func stopAirPodsRefreshTimer() {
        airpodsRefreshTimer?.cancel()
        airpodsRefreshTimer = nil
    }

    private func handleDefaultOutputChanged() {
        guard let cur = currentOutputDevice() else { return }
        let changed = (cur.id != lastKnownDefaultID)
        lastKnownDefaultID = cur.id
        guard changed else { return }

        if cur.isBluetooth {
            // Brief settle so macOS Bluetooth daemon populates L/R/Case percentages on freshly connected AirPods
            btQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self, !self.isPollingSuspended else { return }
                let battery = self.fetchBluetoothBatterySync(matching: cur.name, force: false)
                if cur.isAirPods {
                    self.lastKnownAirPodsDeviceID = cur.id
                    self.ensureAirPodsRefreshTimer()
                    DispatchQueue.main.async {
                        self.onAirPodsStatusChanged?(battery?.deviceName ?? cur.name, battery)
                    }
                }
                DispatchQueue.main.async {
                    self.emitOutputChange(device: cur, battery: battery, showToast: true)
                }
            }
        } else {
            // Only checks whether AirPods disconnected — does NOT spawn system_profiler when AirPods remain connected!
            refreshConnectedAirPodsSync(force: false)
            DispatchQueue.main.async { [weak self] in
                self?.emitOutputChange(device: cur, battery: nil, showToast: false)
            }
        }
    }

    private func handleDeviceListChanged() {
        let outputs = listOutputDevices()
        let currentBT = Set(outputs.filter { $0.isBluetooth }.map { $0.id })
        let newlyConnected = currentBT.subtracting(lastKnownBTDeviceIDs)
        lastKnownBTDeviceIDs = currentBT

        if let newID = newlyConnected.first,
           let dev = outputs.first(where: { $0.id == newID }) {
            btQueue.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self = self, !self.isPollingSuspended else { return }
                let battery = self.fetchBluetoothBatterySync(matching: dev.name, force: false)
                if dev.isAirPods {
                    self.lastKnownAirPodsDeviceID = dev.id
                    self.ensureAirPodsRefreshTimer()
                    DispatchQueue.main.async {
                        self.onAirPodsStatusChanged?(battery?.deviceName ?? dev.name, battery)
                    }
                }
                DispatchQueue.main.async {
                    self.emitOutputChange(device: dev, battery: battery, showToast: true)
                }
            }
        } else {
            // Only spawns system_profiler if AirPods presence actually changed (avoids USB/HDMI/driver churn!)
            refreshConnectedAirPodsSync(force: false)
        }
        // Keep event-driven mic activity/mute observers in sync when mics connect/disconnect
        micQueue.async { [weak self] in
            self?.refreshInputDeviceObserversSync(forceNotify: false)
        }
    }

    // MARK: - Event-Driven OS-Wide Microphone Activity & Hardware Mute (Zero Polling)
    var isMicInUse: Bool {
        micStateLock.lock()
        defer { micStateLock.unlock() }
        return isMicInUseState
    }

    var isSystemMicMuted: Bool {
        micStateLock.lock()
        defer { micStateLock.unlock() }
        return isSystemMicMutedState
    }

    var autoMuteMicWhenIdle: Bool {
        micStateLock.lock()
        defer { micStateLock.unlock() }
        return autoMuteMicWhenIdleState
    }

    func setAutoMuteMicWhenIdle(_ enabled: Bool) {
        micStateLock.lock()
        autoMuteMicWhenIdleState = enabled
        let currentlyInUse = isMicInUseState
        micStateLock.unlock()
        UserDefaults.standard.set(enabled, forKey: Self.autoMuteMicDefaultsKey)

        // If enabling idle auto-mute while no call is active, immediately mute all OS microphones
        if enabled && !currentlyInUse {
            setSystemMicMuted(true)
        }
    }

    @discardableResult
    func toggleSystemMicMute() -> Bool {
        let next = !isSystemMicMuted
        setSystemMicMuted(next)
        return next
    }

    func setSystemMicMuted(_ muted: Bool) {
        micStateLock.lock()
        isSystemMicMutedState = muted
        let inUse = isMicInUseState
        micStateLock.unlock()

        micQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingAutoMuteWorkItem?.cancel()
            self.pendingAutoMuteWorkItem = nil
            for w in self.pendingUnmuteVerifyItems { w.cancel() }
            self.pendingUnmuteVerifyItems.removeAll()
            self.enforceRateByDevice.removeAll()
            let inputs = self.listRealInputDeviceIDs()
            for devID in inputs {
                self.applyInputMute(muted, to: devID)
            }
            // Mission-critical unmute verification: re-verify after AirPods HFP / WebRTC settle
            // so tapping UNMUTE is 100% guaranteed to leave every microphone live and audible!
            if !muted {
                for delay in [0.15, 0.45] {
                    let item = DispatchWorkItem { [weak self] in
                        guard let self = self, !self.isSystemMicMuted else { return }
                        for devID in self.listRealInputDeviceIDs() {
                            if !self.isDeviceInputUnmutedAndAudible(devID) {
                                self.applyInputMute(false, to: devID)
                            }
                        }
                    }
                    self.pendingUnmuteVerifyItems.append(item)
                    self.micQueue.asyncAfter(deadline: .now() + delay, execute: item)
                }
            }
            self.evaluateMicStatusSync(forceNotify: true)
        }

        DispatchQueue.main.async { [weak self] in
            self?.onMicStatusChanged?(inUse, muted)
        }
    }

    /// Re-attaches input observers and reconciles mute state cleanly after macOS wakes from sleep.
    func reconcileMicStateAfterWake() {
        micQueue.async { [weak self] in
            guard let self = self else { return }
            self.enforceRateByDevice.removeAll()
            self.refreshInputDeviceObserversSync(forceNotify: true, initialStartup: false)
            if self.isSystemMicMuted {
                for devID in self.listRealInputDeviceIDs() {
                    if !self.unmutableInputDeviceIDs.contains(devID),
                       !self.isDeviceInputStrictlyMuted(devID) {
                        self.applyInputMute(true, to: devID)
                    }
                }
            }
        }
    }

    /// Synchronously restores all OS microphones when TouchBarCockpit quits so mics are NEVER left stuck at 0% gain.
    func restoreMicrophonesOnTerminationSync() {
        guard isSystemMicMuted else { return }
        micQueue.sync {
            pendingAutoMuteWorkItem?.cancel()
            pendingAutoMuteWorkItem = nil
            for w in pendingUnmuteVerifyItems { w.cancel() }
            pendingUnmuteVerifyItems.removeAll()
            for devID in listRealInputDeviceIDs() {
                applyInputMute(false, to: devID)
            }
            micStateLock.lock()
            isSystemMicMutedState = false
            micStateLock.unlock()
        }
    }

    private func handleDefaultInputChanged() {
        if let defID = defaultInputDeviceID() {
            if isSystemMicMuted {
                // If user locked OS-wide mute and switches input devices mid-call, keep new mic muted!
                applyInputMute(true, to: defID)
            } else if !isDeviceInputUnmutedAndAudible(defID) {
                // If user is LIVE (unmuted) and macOS switches default mic (e.g. AirPods -> Built-in mid-meeting),
                // guarantee the fallback mic is NOT left stuck at mute=1 / vol=0.0 from an earlier idle mute!
                applyInputMute(false, to: defID)
            }
        }
        evaluateMicStatusSync(forceNotify: false)
    }

    private func refreshInputDeviceObserversSync(forceNotify: Bool, initialStartup: Bool = false) {
        let currentIDs = Set(listRealInputDeviceIDs())
        let existingIDs = Set(observedInputDeviceListeners.keys)

        // Detach listeners from removed devices
        for removed in existingIDs.subtracting(currentIDs) {
            if let triple = observedInputDeviceListeners.removeValue(forKey: removed) {
                if let runBlk = triple.run {
                    var addr = AudioObjectPropertyAddress(
                        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                        mScope: kAudioObjectPropertyScopeGlobal,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    AudioObjectRemovePropertyListenerBlock(removed, &addr, micQueue, runBlk)
                }
                if let muteBlk = triple.mute {
                    var addr = AudioObjectPropertyAddress(
                        mSelector: kAudioDevicePropertyMute,
                        mScope: kAudioDevicePropertyScopeInput,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    AudioObjectRemovePropertyListenerBlock(removed, &addr, micQueue, muteBlk)
                }
                if let volBlk = triple.vol {
                    var addr = AudioObjectPropertyAddress(
                        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                        mScope: kAudioDevicePropertyScopeInput,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    AudioObjectRemovePropertyListenerBlock(removed, &addr, micQueue, volBlk)
                }
            }
            savedInputVolumeByDevice.removeValue(forKey: removed)
            unmutableInputDeviceIDs.remove(removed)
            enforceRateByDevice.removeValue(forKey: removed)
        }

        // Attach event-driven listeners to newly added input devices
        let keepMuted = isSystemMicMuted
        for added in currentIDs.subtracting(existingIDs) {
            if keepMuted {
                applyInputMute(true, to: added)
            } else if !isDeviceInputUnmutedAndAudible(added) {
                // Newly connected mic while user is live/unmuted: ensure it isn't stuck at vol=0.0 from a prior session
                applyInputMute(false, to: added)
            }
            var runBlkOut: AudioObjectPropertyListenerBlock? = nil
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(added, &runAddr) {
                let blk: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.evaluateMicStatusSync(forceNotify: false)
                }
                if AudioObjectAddPropertyListenerBlock(added, &runAddr, micQueue, blk) == noErr {
                    runBlkOut = blk
                }
            }

            var muteBlkOut: AudioObjectPropertyListenerBlock? = nil
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(added, &muteAddr) {
                let blk: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.enforceOrSyncMicMuteChange(on: added)
                }
                if AudioObjectAddPropertyListenerBlock(added, &muteAddr, micQueue, blk) == noErr {
                    muteBlkOut = blk
                }
            }

            // Also watch input gain so WebRTC AGC / Google Meet can't crank gain back up while OS-muted!
            var volBlkOut: AudioObjectPropertyListenerBlock? = nil
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(added, &volAddr) {
                let blk: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.enforceOrSyncMicMuteChange(on: added)
                }
                if AudioObjectAddPropertyListenerBlock(added, &volAddr, micQueue, blk) == noErr {
                    volBlkOut = blk
                }
            }

            observedInputDeviceListeners[added] = (runBlkOut, muteBlkOut, volBlkOut)
        }

        evaluateMicStatusSync(forceNotify: forceNotify, initialStartup: initialStartup)
    }

    /// Enforces our OS-wide mute lock when WebRTC / Google Meet / Bluetooth HFP tries to unmute or raise gain behind our back!
    /// Never promotes transient hardware/HFP mute glitches into a lock while user is LIVE on a call.
    private func enforceOrSyncMicMuteChange(on deviceID: AudioDeviceID) {
        guard !unmutableInputDeviceIDs.contains(deviceID) else { return }
        guard isSystemMicMuted else { return }

        // Fast path: if already strictly muted (e.g. CoreAudio echo of our own write), do nothing!
        guard !isDeviceInputStrictlyMuted(deviceID) else { return }

        // Hard per-device burst cap (max 4 re-enforcements / 2s) so no stubborn driver can ever loop!
        let now = CFAbsoluteTimeGetCurrent()
        var rate = enforceRateByDevice[deviceID] ?? (windowStart: now, count: 0)
        if (now - rate.windowStart) > 2.0 {
            rate = (windowStart: now, count: 0)
        }
        guard rate.count < 4 else { return }
        rate.count += 1
        enforceRateByDevice[deviceID] = rate

        applyInputMute(true, to: deviceID)
    }

    private func evaluateMicStatusSync(forceNotify: Bool, initialStartup: Bool = false) {
        let inputs = listRealInputDeviceIDs()
        // Real hardware mics already exclude Aggregate/TouchBarCockpit/CabinStage, so DeviceIsRunningSomewhere is 100% reliable!
        let inUse = inputs.contains { isDeviceRunningSomewhere($0) }

        micStateLock.lock()
        let wasInUse = isMicInUseState
        let autoMute = autoMuteMicWhenIdleState
        let curMutedState = isSystemMicMutedState
        micStateLock.unlock()

        // Determine authoritative mute state: NEVER let WebRTC/HFP silently unmute our locked mic!
        var mutedNow = curMutedState
        if initialStartup {
            if autoMute && !inUse {
                for devID in inputs {
                    applyInputMute(true, to: devID)
                }
                mutedNow = true
            } else if !curMutedState, let defIn = defaultInputDeviceID(), inputs.contains(defIn), isDeviceInputMuted(defIn) {
                mutedNow = true
            }
        }

        // If mic is locked muted and a call just started, re-assert mute immediately + after Bluetooth HFP settles!
        if mutedNow && inUse {
            for devID in inputs {
                if !isDeviceInputStrictlyMuted(devID) {
                    applyInputMute(true, to: devID)
                }
            }
            if !wasInUse {
                for delay in [0.20, 0.65] {
                    micQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self = self, self.isSystemMicMuted else { return }
                        for devID in self.listRealInputDeviceIDs() {
                            if !self.unmutableInputDeviceIDs.contains(devID),
                               !self.isDeviceInputStrictlyMuted(devID) {
                                self.applyInputMute(true, to: devID)
                            }
                        }
                    }
                }
            }
        }

        // Handle auto-mute when a call ends (3.0s grace + double-check prevents false re-mute during Meet/Zoom device switches)
        if inUse {
            pendingAutoMuteWorkItem?.cancel()
            pendingAutoMuteWorkItem = nil
        } else if wasInUse && !inUse && autoMute && !mutedNow {
            pendingAutoMuteWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.autoMuteMicWhenIdle else { return }
                let curInputs = self.listRealInputDeviceIDs()
                let stillRunning = curInputs.contains { self.isDeviceRunningSomewhere($0) }
                guard !stillRunning, !self.isMicInUse else { return }
                for devID in curInputs {
                    self.applyInputMute(true, to: devID)
                }
                self.micStateLock.lock()
                self.isSystemMicMutedState = true
                self.micStateLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    self?.onMicStatusChanged?(false, true)
                }
            }
            pendingAutoMuteWorkItem = work
            micQueue.asyncAfter(deadline: .now() + 3.0, execute: work)
        }

        micStateLock.lock()
        let changed = forceNotify || (isMicInUseState != inUse) || (isSystemMicMutedState != mutedNow)
        isMicInUseState = inUse
        isSystemMicMutedState = mutedNow
        micStateLock.unlock()

        if changed {
            DispatchQueue.main.async { [weak self] in
                self?.onMicStatusChanged?(inUse, mutedNow)
            }
        }

        // Fire full-bar alert flash when an app newly opens a mic while OS mic is muted!
        if !wasInUse && inUse && mutedNow {
            let now = CFAbsoluteTimeGetCurrent()
            if (now - lastMicRequestFlashTime) >= 3.0 {
                lastMicRequestFlashTime = now
                let procName = activeInputProcessInfo().appName
                DispatchQueue.main.async { [weak self] in
                    let fallbackFront = NSWorkspace.shared.frontmostApplication?.localizedName
                    let requester = procName ?? fallbackFront.map { Self.cleanMicRequesterName($0) } ?? "An App"
                    self?.onMicRequestedWhileMuted?(requester)
                }
            }
        }
    }

    private func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return (status == noErr && deviceID != 0) ? deviceID : nil
    }

    private func listRealInputDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &byteSize
        ) == noErr, byteSize > 0 else { return [] }

        let count = Int(byteSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &byteSize,
            &ids
        ) == noErr else { return [] }

        var result: [AudioDeviceID] = []
        for id in ids {
            guard hasInputStreams(id) else { continue }
            let transport = deviceTransportType(id)
            if transport == kAudioDeviceTransportTypeAggregate { continue }
            if let name = deviceName(id) {
                let lower = name.lowercased()
                if lower.contains("touchbarcockpit")
                    || lower.contains("cabinstage")
                    || lower.contains("cadefaultdeviceaggregate")
                    || lower.contains("microsoft teams")
                    || lower.contains("zoomaudio")
                    || lower.contains("blackhole")
                    || lower.contains("background music") {
                    continue
                }
            }
            result.append(id)
        }
        return result
    }

    private func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(byteSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &byteSize, raw) == noErr else {
            return false
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var channels: UInt32 = 0
        for b in abl {
            channels += b.mNumberChannels
        }
        return channels > 0
    }

    private func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &running) == noErr else {
            return false
        }
        return running != 0
    }

    private func activeInputProcessInfo() -> (active: Bool, appName: String?) {
        let selfPID = getpid()
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &byteSize) == noErr,
              byteSize > 0 else {
            return (true, nil) // Fallback: trust deviceIsRunningSomewhere if process list unavailable
        }
        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
        var objs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &byteSize, &objs) == noErr else {
            return (true, nil)
        }
        var runInAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for obj in objs {
            var running: UInt32 = 0
            var rsz = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(obj, &runInAddr, 0, nil, &rsz, &running) == noErr,
                  running != 0 else { continue }
            var pid: pid_t = 0
            var psz = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(obj, &pidAddr, 0, nil, &psz, &pid) == noErr, pid != selfPID {
                if let app = NSRunningApplication(processIdentifier: pid),
                   let bid = app.bundleIdentifier?.lowercased(),
                   bid.contains("cabinstage") || bid.contains("touchbarcockpit") {
                    continue
                }
                return (true, Self.friendlyAppName(forPID: pid))
            }
        }
        return (false, nil)
    }

    private static func friendlyAppName(forPID pid: pid_t) -> String {
        if let app = NSRunningApplication(processIdentifier: pid),
           let name = app.localizedName, !name.isEmpty {
            return cleanMicRequesterName(name)
        }
        var buf = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &buf, UInt32(buf.count)) > 0 {
            let raw = String(cString: buf)
            if !raw.isEmpty {
                return cleanMicRequesterName(raw)
            }
        }
        return "App"
    }

    private static func cleanMicRequesterName(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("avconferenced") || lower.contains("facetime") { return "FaceTime" }
        if lower.contains("chrome") { return "Chrome" }
        if lower.contains("zen") { return "Zen Browser" }
        if lower.contains("firefox") || lower.contains("plugin-container") { return "Browser" }
        if lower.contains("safari") || lower.contains("webkit") { return "Safari" }
        if lower.contains("discord") { return "Discord" }
        if lower.contains("teams") { return "Teams" }
        if lower.contains("zoom") { return "Zoom" }
        if lower.contains("whatsapp") { return "WhatsApp" }
        if lower.contains("slack") { return "Slack" }
        if lower.contains("meet") { return "Meet" }
        // Strip common " Helper (...)" suffix from Chromium/Electron helper processes
        if let range = raw.range(of: " Helper") {
            let base = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !base.isEmpty { return base }
        }
        return raw
    }

    private func isDeviceInputMuted(_ dev: AudioDeviceID) -> Bool {
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectHasProperty(dev, &muteAddr),
           AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &size, &muted) == noErr {
            return muted != 0
        }
        // Fallback for devices without a mute switch: check input volume scalar
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 1.0
        var vsz = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectHasProperty(dev, &volAddr),
           AudioObjectGetPropertyData(dev, &volAddr, 0, nil, &vsz, &vol) == noErr {
            return vol <= 0.001
        }
        return false
    }

    /// True only when BOTH hardware mute (if settable) is 1 AND input gain (if settable) is 0.0.
    private func isDeviceInputStrictlyMuted(_ dev: AudioDeviceID) -> Bool {
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteSettable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &muteAddr),
           AudioObjectIsPropertySettable(dev, &muteAddr, &muteSettable) == noErr,
           muteSettable.boolValue {
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &size, &muted) == noErr, muted == 0 {
                return false
            }
        }
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if !AudioObjectHasProperty(dev, &volAddr) {
            volAddr.mSelector = kAudioDevicePropertyVolumeScalar
        }
        var volSettable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &volAddr),
           AudioObjectIsPropertySettable(dev, &volAddr, &volSettable) == noErr,
           volSettable.boolValue {
            var vol: Float32 = 0
            var vsz = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(dev, &volAddr, 0, nil, &vsz, &vol) == noErr, vol > 0.01 {
                return false
            }
        }
        return true
    }

    /// True only when hardware mute (if settable) is 0 AND input gain (if settable) is audible (>= 0.15).
    private func isDeviceInputUnmutedAndAudible(_ dev: AudioDeviceID) -> Bool {
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteSettable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &muteAddr),
           AudioObjectIsPropertySettable(dev, &muteAddr, &muteSettable) == noErr,
           muteSettable.boolValue {
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &size, &muted) == noErr, muted != 0 {
                return false
            }
        }
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if !AudioObjectHasProperty(dev, &volAddr) {
            volAddr.mSelector = kAudioDevicePropertyVolumeScalar
        }
        var volSettable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &volAddr),
           AudioObjectIsPropertySettable(dev, &volAddr, &volSettable) == noErr,
           volSettable.boolValue {
            var vol: Float32 = 1.0
            var vsz = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(dev, &volAddr, 0, nil, &vsz, &vol) == noErr, vol < 0.15 {
                return false
            }
        }
        return true
    }

    private func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfUID) == noErr,
              let uid = cfUID?.takeRetainedValue() as String?, !uid.isEmpty else {
            return nil
        }
        return uid
    }

    private func savePreMuteGain(_ gain: Float32, for dev: AudioDeviceID) {
        guard gain >= 0.05 && gain <= 1.0 else { return }
        if savedInputVolumeByDevice[dev] == nil {
            savedInputVolumeByDevice[dev] = gain
        }
        if let uid = deviceUID(dev) {
            let prev = savedInputVolumeByUID[uid]
            if prev == nil || abs((prev ?? 0) - gain) > 0.02 {
                savedInputVolumeByUID[uid] = gain
                UserDefaults.standard.set(savedInputVolumeByUID, forKey: Self.savedMicGainDefaultsKey)
            }
        }
    }

    private func restoredAudibleGain(for dev: AudioDeviceID) -> Float32 {
        let mem = savedInputVolumeByDevice.removeValue(forKey: dev)
        let persisted = deviceUID(dev).flatMap { savedInputVolumeByUID[$0] }
        let raw = mem ?? persisted ?? 0.85
        // Safety floor: never restore a dead/whisper-quiet gain when user taps UNMUTE!
        return max(0.45, min(1.0, raw))
    }

    private func applyInputMute(_ muted: Bool, to dev: AudioDeviceID) {
        // Belt-and-suspenders OS mute: set BOTH hardware Mute=1 AND input gain=0.0 (saved & restored on unmute!)
        // so WebRTC / Chrome / Google Meet / Bluetooth HFP cannot leak audio by ignoring either property.
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteSettable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &muteAddr),
           AudioObjectIsPropertySettable(dev, &muteAddr, &muteSettable) == noErr,
           muteSettable.boolValue {
            var val: UInt32 = muted ? 1 : 0
            AudioObjectSetPropertyData(dev, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val)
        }

        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if !AudioObjectHasProperty(dev, &volAddr) {
            volAddr.mSelector = kAudioDevicePropertyVolumeScalar
        }
        var volSettable: DarwinBoolean = false
        if AudioObjectHasProperty(dev, &volAddr),
           AudioObjectIsPropertySettable(dev, &volAddr, &volSettable) == noErr,
           volSettable.boolValue {
            var vsz = UInt32(MemoryLayout<Float32>.size)
            if muted {
                var curVol: Float32 = 0.85
                if AudioObjectGetPropertyData(dev, &volAddr, 0, nil, &vsz, &curVol) == noErr, curVol >= 0.05 {
                    savePreMuteGain(curVol, for: dev)
                }
                var zero: Float32 = 0.0
                AudioObjectSetPropertyData(dev, &volAddr, 0, nil, vsz, &zero)
            } else {
                var restore = restoredAudibleGain(for: dev)
                AudioObjectSetPropertyData(dev, &volAddr, 0, nil, vsz, &restore)
            }
        }

        // Also clear per-channel mute/scalar on multi-channel USB/Thunderbolt interfaces when unmuting
        if !muted {
            var chMute = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: 1
            )
            for ch: UInt32 in [1, 2] {
                chMute.mElement = ch
                var settable: DarwinBoolean = false
                if AudioObjectHasProperty(dev, &chMute),
                   AudioObjectIsPropertySettable(dev, &chMute, &settable) == noErr,
                   settable.boolValue {
                    var zero: UInt32 = 0
                    AudioObjectSetPropertyData(dev, &chMute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &zero)
                }
            }
        }

        if muted {
            // Verify readback: if a virtual/stubborn driver ignored our mute write, stop trying to enforce it!
            if !isDeviceInputStrictlyMuted(dev) {
                unmutableInputDeviceIDs.insert(dev)
            }
        } else {
            unmutableInputDeviceIDs.remove(dev)
        }
    }

    private func emitOutputChange(device: AudioOutputDevice, battery: BluetoothBatteryInfo?, showToast: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let shouldToast = showToast && (now - lastToastTime) > 1.0
        if shouldToast {
            lastToastTime = now
        }
        onOutputDeviceChanged?(device, battery, shouldToast)
    }

    // MARK: - Output Device Enumeration & One-Tap Switching
    func currentOutputDevice() -> AudioOutputDevice? {
        guard let defID = defaultOutputDeviceID() else { return nil }
        return AudioOutputDevice(
            id: defID,
            name: deviceName(defID) ?? "Audio Output",
            transportType: deviceTransportType(defID),
            isDefault: true
        )
    }

    /// Lists real user-facing output devices (Built-in Speakers, AirPods/Bluetooth, USB/HDMI),
    /// filtering out virtual/aggregate/tap helper devices.
    func listOutputDevices() -> [AudioOutputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &byteSize
        ) == noErr, byteSize > 0 else { return [] }

        let count = Int(byteSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &byteSize,
            &ids
        ) == noErr else { return [] }

        let defID = defaultOutputDeviceID() ?? 0
        var physical: [AudioOutputDevice] = []
        var fallbackAll: [AudioOutputDevice] = []

        for id in ids {
            guard hasOutputStreams(id), let name = deviceName(id), !name.isEmpty else { continue }
            let lower = name.lowercased()
            if lower.contains("touchbarcockpit") || lower.contains("caddefaultdevice") {
                continue
            }
            let transport = deviceTransportType(id)
            let dev = AudioOutputDevice(id: id, name: name, transportType: transport, isDefault: id == defID)
            fallbackAll.append(dev)

            // Filter virtual software drivers (Teams Audio, BlackHole, Aggregate, etc.) from 1-tap physical cycle
            let isVirtual = (transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate)
                || lower.contains("microsoft teams")
                || lower.contains("zoomaudio")
                || lower.contains("blackhole")
                || lower.contains("background music")
            if !isVirtual {
                physical.append(dev)
            }
        }

        let chosen = physical.isEmpty ? fallbackAll : physical
        // Stable friendly ordering: Built-in first, then AirPods/Bluetooth, then external/HDMI
        return chosen.sorted { a, b in
            let rank: (AudioOutputDevice) -> Int = { d in
                if d.isBuiltIn { return 0 }
                if d.isBluetooth { return 1 }
                return 2
            }
            let ra = rank(a), rb = rank(b)
            if ra != rb { return ra < rb }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private func hasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(byteSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &byteSize, raw) == noErr else {
            return false
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var channels: UInt32 = 0
        for b in abl {
            channels += b.mNumberChannels
        }
        return channels > 0
    }

    private func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfName) == noErr,
              let name = cfName?.takeRetainedValue() as String? else {
            return nil
        }
        return name
    }

    private func deviceTransportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return 0
        }
        return transport
    }

    private func storeCachedCaseBattery(_ level: String, forKey key: String) {
        caseBatteryCacheLock.lock()
        defer { caseBatteryCacheLock.unlock() }
        guard cachedCaseBatteryByDevice[key] != level else { return }
        cachedCaseBatteryByDevice[key] = level
        UserDefaults.standard.set(cachedCaseBatteryByDevice, forKey: Self.cachedCaseBatteryDefaultsKey)
    }

    private func cachedCaseBattery(forKey key: String) -> String? {
        caseBatteryCacheLock.lock()
        defer { caseBatteryCacheLock.unlock() }
        return cachedCaseBatteryByDevice[key]
    }

    /// Fast (<0.2ms, zero-subprocess) native IOKit Accessory Power Source lookup with per-part charging flags!
    private func fetchIOPSAccessoryBatterySync(matching deviceName: String) -> BluetoothBatteryInfo? {
        guard let blob = TBAudioCopyPowerSourcesByType(4)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty else {
            return nil
        }

        let targetLower = deviceName.lowercased()
        var matchedDisplayName: String? = nil
        var leftPct: Int? = nil
        var rightPct: Int? = nil
        var casePct: Int? = nil
        var mainPct: Int? = nil
        var leftChg = false
        var rightChg = false
        var caseChg = false
        var mainChg = false

        func isChargingDict(_ d: [String: Any]) -> Bool {
            if let b = d["Is Charging"] as? Bool, b { return true }
            if let n = d["Is Charging"] as? NSNumber, n.intValue != 0 { return true }
            if let state = d["Power Source State"] as? String, state == "AC Power" {
                let isCharged = (d["Is Charged"] as? Bool) ?? ((d["Is Charged"] as? NSNumber)?.intValue ?? 0 != 0)
                if !isCharged { return true }
            }
            return false
        }

        func capacityInt(_ d: [String: Any]) -> Int? {
            if let n = d["Current Capacity"] as? NSNumber {
                let v = n.intValue
                return (v >= 0 && v <= 100) ? v : nil
            }
            return nil
        }

        func baseNameMatches(_ rawName: String) -> Bool {
            let nl = rawName.lowercased()
            if nl == targetLower || nl.contains(targetLower) || targetLower.contains(nl) {
                return true
            }
            for suffix in [" case", " left", " right"] {
                if nl.hasSuffix(suffix) {
                    let trimmed = String(nl.dropLast(suffix.count))
                    if trimmed == targetLower || trimmed.contains(targetLower) || targetLower.contains(trimmed) {
                        return true
                    }
                }
            }
            return false
        }

        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  let rawName = desc["Name"] as? String,
                  baseNameMatches(rawName) else {
                continue
            }

            let part = (desc["Part Identifier"] as? String)?.lowercased() ?? ""
            let cat = (desc["Accessory Category"] as? String)?.lowercased() ?? ""

            if part == "case" || cat.contains("case") {
                if let cap = capacityInt(desc) {
                    casePct = cap
                }
                caseChg = isChargingDict(desc)
                continue
            }

            if matchedDisplayName == nil {
                matchedDisplayName = rawName
            }

            if let combinedParts = desc["Combined Parts"] as? [[String: Any]], !combinedParts.isEmpty {
                for sub in combinedParts {
                    let subPart = (sub["Part Identifier"] as? String)?.lowercased() ?? ""
                    if subPart == "left" {
                        if let cap = capacityInt(sub) { leftPct = cap }
                        leftChg = isChargingDict(sub)
                    } else if subPart == "right" {
                        if let cap = capacityInt(sub) { rightPct = cap }
                        rightChg = isChargingDict(sub)
                    } else if subPart == "case" {
                        if let cap = capacityInt(sub) { casePct = cap }
                        caseChg = isChargingDict(sub)
                    }
                }
            } else if part == "left" {
                if let cap = capacityInt(desc) { leftPct = cap }
                leftChg = isChargingDict(desc)
            } else if part == "right" {
                if let cap = capacityInt(desc) { rightPct = cap }
                rightChg = isChargingDict(desc)
            } else {
                if let cap = capacityInt(desc) { mainPct = cap }
                mainChg = isChargingDict(desc)
            }
        }

        guard leftPct != nil || rightPct != nil || casePct != nil || mainPct != nil else {
            return nil
        }

        let resolvedName = matchedDisplayName ?? deviceName
        let nl = resolvedName.lowercased()
        let liveCase = casePct.map { "\($0)%" }
        if let liveCase = liveCase {
            storeCachedCaseBattery(liveCase, forKey: nl)
        }
        let effectiveCase = liveCase
            ?? cachedCaseBattery(forKey: nl)
            ?? cachedCaseBattery(forKey: targetLower)

        return BluetoothBatteryInfo(
            deviceName: resolvedName,
            left: leftPct.map { "\($0)%" },
            right: rightPct.map { "\($0)%" },
            caseLevel: effectiveCase,
            main: mainPct.map { "\($0)%" },
            isLeftCharging: leftChg,
            isRightCharging: rightChg,
            isCaseCharging: liveCase != nil ? caseChg : false,
            isMainCharging: mainChg
        )
    }

    /// Reads connected Bluetooth headset/AirPods battery & charging state (prefers instant zero-fork IOKit Accessory Power Sources, falling back to system_profiler).
    func fetchBluetoothBatterySync(matching deviceName: String, force: Bool = false) -> BluetoothBatteryInfo? {
        let now = CFAbsoluteTimeGetCurrent()
        let targetLower = deviceName.lowercased()
        if !force, (now - lastBTBatteryFetchTime) < 4.0, let cached = lastBTBatteryCache {
            let cn = cached.deviceName.lowercased()
            if cn == targetLower || cn.contains(targetLower) || targetLower.contains(cn) {
                return cached
            }
        }
        lastBTBatteryFetchTime = now

        if let iops = fetchIOPSAccessoryBatterySync(matching: deviceName) {
            lastBTBatteryCache = iops
            return iops
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        proc.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["SPBluetoothDataType"] as? [[String: Any]] else {
                return nil
            }
            for item in items {
                guard let connected = item["device_connected"] as? [[String: [String: Any]]] else { continue }
                for entry in connected {
                    for (name, props) in entry {
                        let nl = name.lowercased()
                        let matches = (nl == targetLower || nl.contains(targetLower) || targetLower.contains(nl))
                        guard matches else { continue }
                        let left = props["device_batteryLevelLeft"] as? String
                        let right = props["device_batteryLevelRight"] as? String
                        let rawCase = (props["device_batteryLevelCase"] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let liveCase: String? = {
                            guard let raw = rawCase, !raw.isEmpty, !raw.hasPrefix("-"),
                                  raw.rangeOfCharacter(from: .decimalDigits) != nil else {
                                return nil
                            }
                            return raw
                        }()
                        let main = props["device_batteryLevelMain"] as? String
                        if let liveCase = liveCase {
                            storeCachedCaseBattery(liveCase, forKey: nl)
                        }
                        if left != nil || right != nil || liveCase != nil || main != nil {
                            let effectiveCase = liveCase
                                ?? cachedCaseBattery(forKey: nl)
                                ?? cachedCaseBattery(forKey: targetLower)
                            let info = BluetoothBatteryInfo(
                                deviceName: name,
                                left: left,
                                right: right,
                                caseLevel: effectiveCase,
                                main: main
                            )
                            lastBTBatteryCache = info
                            return info
                        }
                    }
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    // MARK: - AirPods Native Listening Mode & Ear Placement Control (BTAudioHAL CoreAudio)
    func findAirPodsControlDeviceID() -> AudioDeviceID? {
        let outputs = listOutputDevices().filter { $0.isAirPods }
        var lstmAddr = AudioObjectPropertyAddress(
            mSelector: Self.propListeningMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for dev in outputs {
            if AudioObjectHasProperty(dev.id, &lstmAddr) {
                return dev.id
            }
        }
        return outputs.first?.id
    }

    func readAirPodsControlSnapshot(deviceID explicitID: AudioDeviceID? = nil) -> AirPodsControlSnapshot? {
        guard let devID = explicitID ?? findAirPodsControlDeviceID() else { return nil }

        // 1. Current listening mode ('lstm') & settability
        var lstmAddr = AudioObjectPropertyAddress(
            mSelector: Self.propListeningMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var currentMode: AirPodsListeningMode? = nil
        var canSet = false
        if AudioObjectHasProperty(devID, &lstmAddr) {
            var raw: UInt32 = 0
            var sz = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(devID, &lstmAddr, 0, nil, &sz, &raw) == noErr {
                currentMode = AirPodsListeningMode(rawValue: raw)
            }
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(devID, &lstmAddr, &settable) == noErr {
                canSet = settable.boolValue
            }
        }

        // 2. Supported modes bitmask ('lsms': bit0=ANC, bit1=Transparency, bit2=Adaptive)
        var lsmsAddr = AudioObjectPropertyAddress(
            mSelector: Self.propListeningModeSupport,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var supported: [AirPodsListeningMode] = []
        if AudioObjectHasProperty(devID, &lsmsAddr) {
            var mask: UInt32 = 0
            var sz = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(devID, &lsmsAddr, 0, nil, &sz, &mask) == noErr {
                supported.append(.off)
                if (mask & 0b010) != 0 { supported.append(.transparency) }
                if (mask & 0b100) != 0 { supported.append(.adaptive) }
                if (mask & 0b001) != 0 { supported.append(.noiseCancellation) }
            }
        }
        if supported.isEmpty && currentMode != nil {
            supported = AirPodsListeningMode.displayOrder
        }

        // 3. In-ear placement ('iesb' + 'pris': 1 = in ear, 2 = out, 3 = in case)
        var leftPlace: AirPodsEarPlacement = .unknown
        var rightPlace: AirPodsEarPlacement = .unknown
        var iesbAddr = AudioObjectPropertyAddress(
            mSelector: Self.propEarPlacement,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &iesbAddr) {
            var pair: [UInt32] = [0, 0]
            var sz = UInt32(2 * MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(devID, &iesbAddr, 0, nil, &sz, &pair) == noErr {
                var pris: UInt32 = 1 // 1 = left is primary, 2 = right is primary
                var prisAddr = AudioObjectPropertyAddress(
                    mSelector: Self.propPrimaryEar,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var psz = UInt32(MemoryLayout<UInt32>.size)
                _ = AudioObjectGetPropertyData(devID, &prisAddr, 0, nil, &psz, &pris)
                let primary = AirPodsEarPlacement(rawValue: pair[0]) ?? .unknown
                let secondary = AirPodsEarPlacement(rawValue: pair[1]) ?? .unknown
                if pris == 2 {
                    rightPlace = primary
                    leftPlace = secondary
                } else {
                    leftPlace = primary
                    rightPlace = secondary
                }
            }
        }

        return AirPodsControlSnapshot(
            deviceID: devID,
            currentMode: currentMode,
            supportedModes: supported,
            canSetMode: canSet,
            leftPlacement: leftPlace,
            rightPlacement: rightPlace
        )
    }

    /// Switches AirPods listening mode natively via BTAudioHAL ('lstm') in < 1ms with verified readback.
    func setAirPodsListeningMode(_ mode: AirPodsListeningMode, completion: @escaping (AirPodsControlSnapshot?) -> Void) {
        btQueue.async { [weak self] in
            guard let self = self, let devID = self.findAirPodsControlDeviceID() else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var addr = AudioObjectPropertyAddress(
                mSelector: Self.propListeningMode,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var raw = mode.rawValue
            let status = AudioObjectSetPropertyData(
                devID,
                &addr,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &raw
            )
            let immediate = self.readAirPodsControlSnapshot(deviceID: devID)
            DispatchQueue.main.async { completion(immediate) }

            // Firmware confirmation readback after 220ms in case AirPods take a beat to settle
            if status == noErr {
                self.btQueue.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    let confirmed = self?.readAirPodsControlSnapshot(deviceID: devID)
                    DispatchQueue.main.async { completion(confirmed) }
                }
            }
        }
    }

    /// Refreshes live AirPods battery once on demand on `.utility` queue (used when opening AirPods Inspector).
    func refreshConnectedAirPodsBatteryNow() {
        btQueue.async { [weak self] in
            self?.refreshConnectedAirPodsSync(force: true)
        }
    }

    /// Installs real-time CoreAudio listeners on 'lstm' & 'iesb' ONLY while the AirPods Inspector is open.
    func startObservingAirPodsControl(deviceID: AudioDeviceID? = nil, onChange: @escaping (AirPodsControlSnapshot?) -> Void) {
        stopObservingAirPodsControl()
        guard let devID = deviceID ?? findAirPodsControlDeviceID() else { return }
        observedAirPodsDeviceID = devID

        var lstmAddr = AudioObjectPropertyAddress(
            mSelector: Self.propListeningMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let modeBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            let snap = self.readAirPodsControlSnapshot(deviceID: devID)
            DispatchQueue.main.async { onChange(snap) }
        }
        if AudioObjectHasProperty(devID, &lstmAddr),
           AudioObjectAddPropertyListenerBlock(devID, &lstmAddr, btQueue, modeBlock) == noErr {
            observedAirPodsModeListener = modeBlock
        }

        var iesbAddr = AudioObjectPropertyAddress(
            mSelector: Self.propEarPlacement,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let earBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            let snap = self.readAirPodsControlSnapshot(deviceID: devID)
            DispatchQueue.main.async { onChange(snap) }
        }
        if AudioObjectHasProperty(devID, &iesbAddr),
           AudioObjectAddPropertyListenerBlock(devID, &iesbAddr, btQueue, earBlock) == noErr {
            observedAirPodsEarListener = earBlock
        }
    }

    func stopObservingAirPodsControl() {
        let devID = observedAirPodsDeviceID
        guard devID != kAudioObjectUnknown else { return }
        if let blk = observedAirPodsModeListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: Self.propListeningMode,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(devID, &addr, btQueue, blk)
            observedAirPodsModeListener = nil
        }
        if let blk = observedAirPodsEarListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: Self.propEarPlacement,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(devID, &addr, btQueue, blk)
            observedAirPodsEarListener = nil
        }
        observedAirPodsDeviceID = kAudioObjectUnknown
    }

    // MARK: - Volume Control
    private func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return (status == noErr && deviceID != 0) ? deviceID : nil
    }

    func getVolume() -> Float {
        guard let dev = defaultOutputDeviceID() else { return 0 }
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(dev, &address),
           AudioObjectGetPropertyData(dev, &address, 0, nil, &size, &vol) == noErr {
            return vol
        }

        // Fallback to channel 1 scalar
        address.mSelector = kAudioDevicePropertyVolumeScalar
        address.mElement = 1
        if AudioObjectHasProperty(dev, &address),
           AudioObjectGetPropertyData(dev, &address, 0, nil, &size, &vol) == noErr {
            return vol
        }
        return 0
    }

    func setVolume(_ value: Float, showOSD: Bool = true) {
        guard let dev = defaultOutputDeviceID() else { return }
        var vol: Float32 = max(0.0, min(1.0, value))
        let size = UInt32(MemoryLayout<Float32>.size)

        // Unmute automatically if raising volume above 0
        var currentlyMuted = isMuted(device: dev)
        if vol > 0.005 && currentlyMuted {
            setMuted(false, device: dev)
            currentlyMuted = false
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(dev, &address) {
            AudioObjectSetPropertyData(dev, &address, 0, nil, size, &vol)
        } else {
            // Fallback to L/R channels
            address.mSelector = kAudioDevicePropertyVolumeScalar
            for ch: UInt32 in [1, 2] {
                address.mElement = ch
                if AudioObjectHasProperty(dev, &address) {
                    AudioObjectSetPropertyData(dev, &address, 0, nil, size, &vol)
                }
            }
        }

        if showOSD {
            TBShowVolumeOSD(vol, currentlyMuted)
        }
    }

    /// Fine-grained 1/64th native macOS HID volume step (triggers real macOS 27 HUD!)
    func nudgeVolumeFine(steps: Int) {
        guard steps != 0 else { return }
        if TBIsAccessibilityTrusted(false) {
            let key: Int32 = steps > 0 ? 0 : 1 // NX_KEYTYPE_SOUND_UP=0, SOUND_DOWN=1
            let count = min(8, abs(steps))
            for _ in 0..<count {
                TBPostAuxKey(key, true)
            }
            return
        }
        let next = max(0.0, min(1.0, getVolume() + Float(steps) / 64.0))
        setVolume(next, showOSD: true)
    }

    func isMuted() -> Bool {
        guard let dev = defaultOutputDeviceID() else { return false }
        return isMuted(device: dev)
    }

    private func isMuted(device dev: AudioDeviceID) -> Bool {
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(dev, &address),
           AudioObjectGetPropertyData(dev, &address, 0, nil, &size, &muted) == noErr {
            return muted != 0
        }
        return false
    }

    func setMuted(_ muted: Bool) {
        guard let dev = defaultOutputDeviceID() else { return }
        setMuted(muted, device: dev)
    }

    private func setMuted(_ muted: Bool, device dev: AudioDeviceID) {
        var val: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(dev, &address) {
            AudioObjectSetPropertyData(dev, &address, 0, nil, size, &val)
        }
    }

    @discardableResult
    func toggleMute() -> Bool {
        if TBIsAccessibilityTrusted(false) {
            TBPostAuxKey(7, false) // NX_KEYTYPE_MUTE = 7 (triggers native macOS HUD)
            return !isMuted()
        }
        let next = !isMuted()
        setMuted(next)
        TBShowVolumeOSD(getVolume(), next)
        return next
    }
}
