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

final class AudioController {
    static let shared = AudioController()

    private let btQueue = DispatchQueue(label: "com.mebin.touchbarcockpit.btbattery", qos: .utility)
    private var listenersInstalled = false
    private var lastKnownDefaultID: AudioDeviceID = 0
    private var lastKnownBTDeviceIDs: Set<AudioDeviceID> = []
    private var lastToastTime: CFAbsoluteTime = 0
    private var airpodsRefreshTimer: DispatchSourceTimer?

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
            self?.refreshConnectedAirPodsSync()
        }
    }

    private func refreshConnectedAirPodsSync() {
        let outputs = listOutputDevices()
        if let airpods = outputs.first(where: { $0.isAirPods }) {
            let bat = fetchBluetoothBatterySync(matching: airpods.name)
            ensureAirPodsRefreshTimer()
            DispatchQueue.main.async { [weak self] in
                self?.onAirPodsStatusChanged?(bat?.deviceName ?? airpods.name, bat)
            }
        } else {
            stopAirPodsRefreshTimer()
            DispatchQueue.main.async { [weak self] in
                self?.onAirPodsStatusChanged?(nil, nil)
            }
        }
    }

    /// Gently refreshes AirPods battery every 90s ONLY while AirPods are connected; stops immediately on disconnect.
    private func ensureAirPodsRefreshTimer() {
        guard airpodsRefreshTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: btQueue)
        timer.schedule(deadline: .now() + 90.0, repeating: 90.0, leeway: .seconds(10))
        timer.setEventHandler { [weak self] in
            self?.refreshConnectedAirPodsSync()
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
                guard let self = self else { return }
                let battery = self.fetchBluetoothBatterySync(matching: cur.name)
                if cur.isAirPods {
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
            refreshConnectedAirPodsSync()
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
                guard let self = self else { return }
                let battery = self.fetchBluetoothBatterySync(matching: dev.name)
                if dev.isAirPods {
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
            refreshConnectedAirPodsSync()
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
        let list = listOutputDevices()
        if let def = list.first(where: { $0.isDefault }) {
            return def
        }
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

    /// Reads connected Bluetooth headset/AirPods battery levels on-demand (ONLY called on connect/switch, 0 idle polling).
    func fetchBluetoothBatterySync(matching deviceName: String) -> BluetoothBatteryInfo? {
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
            let targetLower = deviceName.lowercased()
            for item in items {
                guard let connected = item["device_connected"] as? [[String: [String: Any]]] else { continue }
                for entry in connected {
                    for (name, props) in entry {
                        let nl = name.lowercased()
                        let matches = (nl == targetLower || nl.contains(targetLower) || targetLower.contains(nl))
                        guard matches else { continue }
                        let left = props["device_batteryLevelLeft"] as? String
                        let right = props["device_batteryLevelRight"] as? String
                        let caseLvl = props["device_batteryLevelCase"] as? String
                        let main = props["device_batteryLevelMain"] as? String
                        if left != nil || right != nil || caseLvl != nil || main != nil {
                            return BluetoothBatteryInfo(
                                deviceName: name,
                                left: left,
                                right: right,
                                caseLevel: caseLvl,
                                main: main
                            )
                        }
                    }
                }
            }
        } catch {
            return nil
        }
        return nil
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
        if vol > 0.005 && isMuted() {
            setMuted(false)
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
            TBShowVolumeOSD(vol, isMuted())
        }
    }

    func stepVolume(delta: Float) -> Float {
        if TBIsAccessibilityTrusted(false) {
            // Native macOS HID volume step (triggers real macOS 27 Control Center HUD)
            TBPostAuxKey(delta >= 0 ? 0 : 1, false)
            return getVolume()
        }
        let next = max(0.0, min(1.0, getVolume() + delta))
        setVolume(next, showOSD: true)
        return next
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
