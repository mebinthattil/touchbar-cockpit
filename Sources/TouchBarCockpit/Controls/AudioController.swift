import Foundation
import CoreAudio
import AudioToolbox
import CPrivateAPIs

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

struct BluetoothBatteryInfo {
    let deviceName: String
    let left: String?
    let right: String?
    let caseLevel: String?
    let main: String?

    var formattedDetail: String {
        var parts: [String] = []
        if let l = left { parts.append("L \(l)") }
        if let r = right { parts.append("R \(r)") }
        if let c = caseLevel { parts.append("Case \(c)") }
        if parts.isEmpty, let m = main {
            parts.append("Battery \(m)")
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

    /// Fired on DispatchQueue.main when a Bluetooth headset connects or default output changes (event-driven, 0 polling).
    var onOutputDeviceChanged: ((_ device: AudioOutputDevice, _ battery: BluetoothBatteryInfo?, _ showToast: Bool) -> Void)?

    /// Fired on DispatchQueue.main whenever connected AirPods presence or battery changes (nil when disconnected).
    var onAirPodsStatusChanged: ((_ deviceName: String?, _ battery: BluetoothBatteryInfo?) -> Void)?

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

        // Populate connected AirPods immediately on launch (if already paired & active)
        btQueue.async { [weak self] in
            self?.refreshConnectedAirPodsSync(force: true)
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
            DispatchQueue.main.async { [weak self] in
                self?.onAirPodsStatusChanged?(bat?.deviceName ?? airpods.name, bat)
            }
        } else {
            let wasConnected = (lastKnownAirPodsDeviceID != nil)
            lastKnownAirPodsDeviceID = nil
            lastBTBatteryCache = nil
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

    /// Reads connected Bluetooth headset/AirPods battery levels on-demand (coalesced within 4s to prevent double spawns).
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
