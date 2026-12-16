import AppKit
import CoreText
import ImageIO
import CPrivateAPIs

final class CockpitView: NSView {
    // MARK: - State
    private var metrics = SystemMetrics()

    private enum InspectorKind {
        case cpu
        case ram
        case thermal
        case power
        case network
        case agent
        case airpods
    }

    private enum ActiveHUD {
        case none
        case volume(value: Float, muted: Bool)
        case brightness(value: Float)
        case keyboardBrightness(value: Float)
        case infoToast(title: String, detail: String, accent: NSColor)
        case airpodsToast(name: String, battery: BluetoothBatteryInfo?, startTime: CFAbsoluteTime, duration: TimeInterval)
        case inspector(InspectorKind)
        case fanSlider
        case media
        case agentFlash(agent: String, startTime: CFAbsoluteTime)
        case commandFlash(ok: Bool, command: String, duration: String, startTime: CFAbsoluteTime)
        case micRequestFlash(appName: String, startTime: CFAbsoluteTime)
    }

    private enum SliderKind {
        case volume
        case brightness
        case keyboardBrightness
    }

    private enum HUDReturnTarget {
        case home
        case media(pinned: Bool)
        case inspector(InspectorKind)
        case fanSlider
    }

    private var isCapturingSnapshot: Bool = false
    private var activeHUD: ActiveHUD = .none {
        didSet {
            if !isCapturingSnapshot {
                updateHomeAirPodsSpinLayers()
                if case .fanSlider = activeHUD {
                } else {
                    stopFanSliderAnimTimer()
                }
            }
        }
    }
    private var sliderReturnTarget: HUDReturnTarget = .home
    private var hudDismissTimer: Timer?
    private var flashAnimTimer: Timer?

    // 60 FPS Hero-Morph View Transition (Home Panel <-> Expanded Inspector / Media Overlay)
    private struct HUDMorphTransition {
        let homeImage: CGImage
        let expandedImage: CGImage
        let originRect: CGRect
        let accent: NSColor
        let opening: Bool
        let startTime: CFAbsoluteTime
        let duration: TimeInterval
    }
    private var hudTransition: HUDMorphTransition? = nil {
        didSet {
            if !isCapturingSnapshot {
                updateHomeAirPodsSpinLayers()
            }
        }
    }
    private var hudTransitionTimer: Timer? = nil
    private var lastExpandedOriginRect: NSRect = .zero
    private var lastExpandedAccent: NSColor = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.98, alpha: 1.0)

    // MARK: - Expanded Inspector State
    private var topCPUProcesses: [(name: String, pct: Double)] = []
    private var topRAMProcesses: [(name: String, mb: Double)] = []
    private var isFetchingTopProcesses: Bool = false
    private var inspectorTickCount: Int = 0

    // MARK: - Media Overlay State
    private var mediaState = NowPlayingState()
    private var mediaTickTimer: Timer?
    private var mediaTickInterval: TimeInterval = 0
    private var mediaOverlayStartTime: CFAbsoluteTime = 0
    private var mediaMarqueeTickCount: Int = 0
    private var isMediaOverlayPinned: Bool = false
    private var mediaPressedButton: MediaButton? = nil
    private var isScrubbingMedia: Bool = false
    private var scrubPreviewFraction: CGFloat = 0
    private var jogNormalizedOffset: CGFloat = 0 // -1.0 ... +1.0 for universal jog scrubber
    private var jogAccumulatedSec: Int = 0

    // Time-Synced Lyrics State (fetched lazily only while Media Overlay is open)
    private struct CachedLyricWordGroup {
        let syllables: [LyricWord]
        let text: String
        let startTime: Double
        let endTime: Double
        let x: CGFloat
        let width: CGFloat
        let syllableOffsets: [(startX: CGFloat, endX: CGFloat)]
        let ctLine: CTLine
    }

    private var currentLyricsKey: String = ""
    private var currentLyrics: SyncedLyrics? = nil
    private var activeLyricLineIndex: Int = -1
    private var activeLyricLineChangedAt: CFAbsoluteTime = 0
    private var previousLyricText: String? = nil
    private var lyricTransitionStart: CFAbsoluteTime = 0
    private var lyricTransitionTimer: Timer?
    private static let lyricTransitionDuration: TimeInterval = 0.42
    private var cachedWordLayoutKey: String = ""
    private var cachedWordLayoutLineIndex: Int = -1
    private var cachedWordGroups: [CachedLyricWordGroup] = []
    private var cachedWordTotalWidth: CGFloat = 0
    private var lyricCameraScrollX: CGFloat = 0
    private var lyricCameraLineIndex: Int = -1
    private var lyricCameraLastTime: CFAbsoluteTime = 0
    private var lastRenderedMediaSecond: Int = -1

    // Album-Art Dynamic Color Theming (sampled once per track, smoothly crossfaded on track change)
    private static let defaultMediaAccent = NSColor(calibratedRed: 0.20, green: 0.85, blue: 0.56, alpha: 1.0)
    private var mediaAccentFrom: NSColor = defaultMediaAccent
    private var mediaAccentTarget: NSColor = defaultMediaAccent
    private var mediaAccentAnimStart: CFAbsoluteTime = 0
    private var mediaAccentTimer: Timer?
    private var mediaAccentArtKey: String = ""
    private var mediaAccentHadArt: Bool = false

    // Spotify-iOS Meta Swipe & Interactive Lyrics State
    private var metaSwipeOffsetX: CGFloat = 0
    private var metaSwipeArmedDir: Int = 0 // -1 = next (swiped left), +1 = prev (swiped right)
    private var lyricOffsetsByTrack: [String: Double] = [:]
    private var lyricNudgeHoldWorkItem: DispatchWorkItem?
    private var isNudgingLyricsSync: Bool = false
    private var lyricsSwipeHint: Int = 0 // -1 = prev line, +1 = next line

    // Connected AirPods Battery & Control State (splits Network panel 70/30 ONLY while AirPods are connected)
    private var connectedAirPodsName: String? = nil
    private var connectedAirPodsBattery: BluetoothBatteryInfo? = nil
    private var airpodsControlSnapshot: AirPodsControlSnapshot? = nil
    private var airpodsInspectorStartTime: CFAbsoluteTime = 0
    private var airpodsPressedMode: AirPodsListeningMode? = nil
    private var airpodsClosePressed: Bool = false

    // Event-driven OS-Wide Microphone Mute Button (shown ONLY when a call/app is actively using a mic)
    private var isMicInUse: Bool = false
    private var isSystemMicMuted: Bool = false

    // Opt-In Hardware Fan Control State (Auto / Full Blast / Custom RPM Slider inside Thermals Inspector)
    private enum FanPillButton {
        case auto
        case fullBlast
        case custom
    }
    private enum FanSliderButton {
        case back
        case auto
        case close
    }
    private var fanControlState = FanControlSnapshot()
    private var fanPressedPill: FanPillButton? = nil
    private var fanSliderTargetRPM: Double = 3600.0
    private var fanSliderDragging: Bool = false
    private var fanSliderHasMoved: Bool = false
    private var fanSliderAnchorX: CGFloat = 0.0
    private var fanSliderLastUserWriteTime: CFAbsoluteTime = 0.0
    private var fanSliderRecentSamples: [(time: TimeInterval, x: CGFloat)] = []
    private var fanSliderPressedButton: FanSliderButton? = nil
    private var fanSliderAnimTimer: Timer? = nil
    private var fanSpinAngle: CGFloat = 0.0
    private var fanFlowPhase: Double = 0.0
    private var fanAnimLastTime: CFAbsoluteTime = 0.0

    // 60 FPS Rotating AirPods Pro 2 Sprite Sheet (pre-decoded native BGRA bitmap; loaded while AirPods connected or toast/inspector active, released on disconnect = 0 idle RAM)
    private var airpodsSpriteSheet: CGImage? = nil
    private var airpodsToastBackdrop: CGImage? = nil
    private var airpodsToastRestoreMedia: Bool = false
    private var airpodsToastRestoreInspector: InspectorKind? = nil
    private var airpodsAnimTimer: Timer? = nil
    // Hardware-composited GPU sublayers for 0% CPU 60 FPS spinning buds & case in Home View
    private let homeAirPodsBudsLayer = CALayer()
    private let homeAirPodsCaseLayer = CALayer()
    private var homeAirPodsSpinLayersInstalled: Bool = false
    private static let airpodsSheetCols = 18
    private static let airpodsSheetRows = 20
    private static let airpodsTotalFrames = 360
    private static let airpodsFrameW = 112
    private static let airpodsFrameH = 56
    // Tight union bounding boxes across all 360 rotation frames (verified zero-clip, zero-bounce!)
    private static let airpodsBudsCropInFrame = CGRect(x: 2, y: 15, width: 44, height: 27)
    private static let airpodsCaseCropInFrame = CGRect(x: 59, y: 8, width: 51, height: 38)
    private static let airpodsBudsContentsRects: [NSValue] = buildAirPodsContentsRects(cropInFrame: airpodsBudsCropInFrame)
    private static let airpodsCaseContentsRects: [NSValue] = buildAirPodsContentsRects(cropInFrame: airpodsCaseCropInFrame)

    private static func buildAirPodsContentsRects(cropInFrame: CGRect) -> [NSValue] {
        let sheetW = CGFloat(airpodsSheetCols * airpodsFrameW)
        let sheetH = CGFloat(airpodsSheetRows * airpodsFrameH)
        var vals: [NSValue] = []
        vals.reserveCapacity(airpodsTotalFrames)
        for f in 0..<airpodsTotalFrames {
            let col = CGFloat(f % airpodsSheetCols)
            let row = CGFloat(f / airpodsSheetCols)
            let pxX = col * CGFloat(airpodsFrameW) + cropInFrame.minX
            let pxYTop = row * CGFloat(airpodsFrameH) + cropInFrame.minY
            let pxW = cropInFrame.width
            let pxH = cropInFrame.height
            // macOS CALayer (isGeometryFlipped == false) uses bottom-left origin for contentsRect
            let yBottom = (sheetH - (pxYTop + pxH)) / sheetH
            let uv = CGRect(x: pxX / sheetW, y: yBottom, width: pxW / sheetW, height: pxH / sheetH)
            vals.append(NSValue(rect: uv))
        }
        return vals
    }

    // 60 FPS SwiftUI-style `.contentTransition(.numericText())` Odometer Digit Roller
    private let numericRoller = NumericTextRoller()
    private var numericRollTimer: Timer?

    private enum MediaButton {
        case playPause, skipBack, skipFwd, close
    }

    // MARK: - Multi-Touch Gesture State
    private struct SliderTrackState {
        var touchXByID: [AnyHashable: CGFloat]
        var visualValue: Float            // Continuous 0.0...1.0 for pixel-smooth 60 FPS Touch Bar fill
        var stepCreditPx: CGFloat = 0     // Sub-step credit with reversal hysteresis
        var lastStepDir: Int = 0          // -1, 0, +1 for reversal deadband
        var settleUntil: TimeInterval = 0 // Brief settle window after finger-count change
        var isAccessibilityTrusted: Bool
    }

    private enum GestureMode {
        case idle
        case pendingTap(startPoint: NSPoint, startTime: TimeInterval)
        case longPressConsumed
        case mediaButtonTap(button: MediaButton)
        case airpodsModeTap(mode: AirPodsListeningMode)
        case airpodsCloseTap
        case thermalFanPillTap(button: FanPillButton)
        case fanSliderButtonTap(button: FanSliderButton)
        case fanSliderDrag
        case mediaScrubbing
        case mediaJogScrubbing(startX: CGFloat, lastStep: Int)
        case mediaMetaSwipe(startX: CGFloat, currentDX: CGFloat)
        case mediaLyricsInteract(startX: CGFloat, startTime: TimeInterval, isNudgeMode: Bool, startOffset: Double, currentDX: CGFloat)
        case twoFingerPending(startX: CGFloat, startTime: TimeInterval, startVolume: Float)
        case threeFingerPending(startX: CGFloat, startTime: TimeInterval, startBrightness: Float)
        case volumeSlide(SliderTrackState)
        case brightnessSlide(SliderTrackState)
        case keyboardBrightnessSlide(SliderTrackState)
        case sliderDismissTap(startX: CGFloat, kind: SliderKind, initialValue: Float)
    }

    private var gestureMode: GestureMode = .idle
    private var peakTouchCount: Int = 0
    private var longPressWorkItem: DispatchWorkItem?
    private var sliderSyncWorkItem: DispatchWorkItem?
    private var sliderEaseTimer: Timer?

    // Live Audio Waveform State (Dynamic Island style in Clock slot)
    private var waveformBands: [Float] = Array(repeating: 0, count: AudioSpectrumTap.bandCount)
    private var isAudioPlaying: Bool = false

    // Home Slot Track-Change Album Cover Flash (shows new song's album art for ~2.8s, then crossfades back to waveform)
    private var homeArtFlashImage: NSImage? = nil
    private var homeArtFlashStart: CFAbsoluteTime = 0
    private var homeArtFlashTimer: Timer? = nil
    private var pendingHomeArtTrackKey: String? = nil
    private var lastObservedMediaTrackKey: String = ""
    private static let homeArtFlashDuration: TimeInterval = 2.8

    // Persistent Coding Agent Waiting Banner (replaces M2 Thermal slot after 3s amber flash until terminal focused)
    private var waitingAgentName: String? = nil

    // Active AI Coding Harness State & Mascot Animation Timer (runs ONLY when a harness is active & visible)
    private var agentState = AgentHarnessState()
    private var mascotAnimTimer: Timer?
    private var isMascotAnimationAllowed: Bool = true
    private var previewTimeOverride: CFAbsoluteTime? = nil

    var isAgentInspectorOpen: Bool {
        if case .inspector(.agent) = activeHUD { return true }
        return false
    }

    // Callbacks
    var onFocusTerminal: (() -> Void)?
    var onRefreshAgentStats: (() -> Void)?
    var onCycleAgentHarness: (() -> Void)?

    // Cached Formatters & Symbol Images (eliminates repeated ICU / bitmap allocations per frame)
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "h:mm:ss"
        return df
    }()

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "a · EEE d"
        return df
    }()

    private static let waveformPalette: [NSColor] = [
        NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0),
        NSColor(calibratedRed: 0.13, green: 0.83, blue: 0.93, alpha: 1.0),
        NSColor(calibratedRed: 0.18, green: 0.84, blue: 0.75, alpha: 1.0),
        NSColor(calibratedRed: 0.20, green: 0.85, blue: 0.58, alpha: 1.0),
        NSColor(calibratedRed: 0.38, green: 0.65, blue: 0.98, alpha: 1.0),
        NSColor(calibratedRed: 0.65, green: 0.54, blue: 0.98, alpha: 1.0)
    ]

    private var tintedSymbolCache: [String: NSImage] = [:]
    private var tintedSymbolCacheOrder: [String] = []
    private var truncateCache: [String: String] = [:]
    private var textWidthCache: [String: CGFloat] = [:]
    private var airpodsToastCardRectCached: CGRect = .zero
    private var cachedClockEpochSec: Int = -1
    private var cachedClockTimeStr: String = ""
    private var cachedClockDayStr: String = ""
    private var cachedWaveformPaletteKey: UInt32 = 0
    private var cachedWaveformPalette: [NSColor] = waveformPalette
    private var cachedMatrixPaletteKey: UInt32 = 0
    private var cachedMatrixLitPalette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = []
    private var cachedMatrixSparkRGB: (CGFloat, CGFloat, CGFloat) = (1, 1, 1)
    private var matrixDormantRectsScratch: [CGRect] = []
    private static var fontCache: [String: NSFont] = [:]
    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let wordSweepGradient: CGGradient? = {
        let opaque = NSColor.white.withAlphaComponent(1.0).cgColor
        let clear = NSColor.white.withAlphaComponent(0.0).cgColor
        return CGGradient(colorsSpace: rgbColorSpace, colors: [opaque, clear] as CFArray, locations: [0, 1])
    }()
    private static let lyricsPillBgColor = NSColor(calibratedWhite: 0.085, alpha: 1.0)
    private static let pillFadeRightGrad: CGGradient? = {
        let clear = lyricsPillBgColor.withAlphaComponent(0.0).cgColor
        let solid = lyricsPillBgColor.cgColor
        return CGGradient(colorsSpace: rgbColorSpace, colors: [clear, solid] as CFArray, locations: [0, 1])
    }()
    private static let pillFadeLeftGrad: CGGradient? = {
        let clear = lyricsPillBgColor.withAlphaComponent(0.0).cgColor
        let solid = lyricsPillBgColor.cgColor
        return CGGradient(colorsSpace: rgbColorSpace, colors: [solid, clear] as CFArray, locations: [0, 1])
    }()
    private static let blackFadeRightGrad: CGGradient? = {
        let clear = NSColor.black.withAlphaComponent(0.0).cgColor
        let solid = NSColor.black.cgColor
        return CGGradient(colorsSpace: rgbColorSpace, colors: [clear, solid] as CFArray, locations: [0, 1])
    }()
    private static let blackFadeLeftGrad: CGGradient? = {
        let clear = NSColor.black.withAlphaComponent(0.0).cgColor
        let solid = NSColor.black.cgColor
        return CGGradient(colorsSpace: rgbColorSpace, colors: [solid, clear] as CFArray, locations: [0, 1])
    }()

    /// True only when the Dynamic Island waveform in the right Clock slot is actually visible on screen.
    var isWaveformVisible: Bool {
        if case .none = activeHUD { return true }
        return false
    }

    /// True when Media Overlay is showing a browser/universal player whose Play/Pause icon tracks live audio RMS.
    var needsUniversalAudioSignal: Bool {
        if case .media = activeHUD, mediaState.source == .universal { return true }
        return false
    }

    private static func cachedFont(size: CGFloat, weight: NSFont.Weight, mono: Bool) -> NSFont {
        let key = "\(size)|\(weight.rawValue)|\(mono ? 1 : 0)"
        if let hit = fontCache[key] { return hit }
        let font = mono
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        fontCache[key] = font
        return font
    }

    // Callbacks
    var onToggleKeepAwake: (() -> Void)?
    var onToggleMicMute: (() -> Void)?
    var onUnmuteMic: (() -> Void)?
    var onRefreshFanState: (() -> Void)?
    var onSetFanAuto: (() -> Void)?
    var onSetFanFullBlast: (() -> Void)?
    var onSetFanCustomRPM: ((_ rpm: Double, _ debounced: Bool) -> Void)?

    // MARK: - Init
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        installHomeAirPodsSpinLayersIfNeeded()
        numericRoller.onNeedsAnimation = { [weak self] in
            self?.startNumericRollBurst()
        }
    }

    override func layout() {
        super.layout()
        updateHomeAirPodsSpinLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }

    // MARK: - Public Updates
    func update(metrics: SystemMetrics) {
        let prev = self.metrics
        self.metrics = metrics
        // Redraw ONLY changed home panels (or relevant live inspectors; skip AirPods/Agent inspectors that show 0 SystemMetrics!)
        switch activeHUD {
        case .none:
            let r = panelRects(for: bounds)
            // Panel 1: CPU sparkline advances every 1 Hz tick
            setNeedsDisplay(r.cpu)

            // Panel 2: RAM (only dirty when displayed values or bar fractions visibly change)
            let ramChanged = Int(round(prev.memUsedGB * 10)) != Int(round(metrics.memUsedGB * 10))
                || Int(round(prev.swapUsedGB * 10)) != Int(round(metrics.swapUsedGB * 10))
                || abs(prev.memActiveFrac - metrics.memActiveFrac) > 0.003
                || abs(prev.memWiredFrac - metrics.memWiredFrac) > 0.003
                || abs(prev.memCompressedFrac - metrics.memCompressedFrac) > 0.003
            if ramChanged {
                setNeedsDisplay(r.ram)
            }

            // Panel 3: Thermal (only sampled on even ticks; when split for harness, dirty ONLY left thermal half!)
            let thermalChanged = Int(round(prev.socTempC)) != Int(round(metrics.socTempC))
                || Int(round(prev.fanRPM)) != Int(round(metrics.fanRPM))
                || prev.fanAvailable != metrics.fanAvailable
            if thermalChanged && waitingAgentName == nil {
                if agentState.activeHarness != nil {
                    let splitX = thermalSplitX(in: r.thermal)
                    setNeedsDisplay(NSRect(x: r.thermal.minX, y: r.thermal.minY, width: splitX - r.thermal.minX, height: r.thermal.height))
                } else {
                    setNeedsDisplay(r.thermal)
                }
            }

            // Panel 4: Power
            let powerChanged = Int(round(prev.powerWatts * 10)) != Int(round(metrics.powerWatts * 10))
                || Int(round(prev.chargerInWatts * 10)) != Int(round(metrics.chargerInWatts * 10))
                || prev.batteryPercent != metrics.batteryPercent
                || prev.isPluggedIn != metrics.isPluggedIn
                || prev.isCharging != metrics.isCharging
                || prev.minutesRemaining != metrics.minutesRemaining
            if powerChanged {
                setNeedsDisplay(r.power)
            }

            // Panel 5: Network (only dirty left 70% network half when split for AirPods, leaving AirPods 30% untouched!)
            if connectedAirPodsName != nil {
                let splitX = floor(r.network.minX + r.network.width * 0.70)
                setNeedsDisplay(NSRect(x: r.network.minX, y: r.network.minY, width: splitX - r.network.minX, height: r.network.height))
            } else {
                setNeedsDisplay(r.network)
            }

            // Panel 6: Clock (skip when live waveform is already driving this slot)
            let prevSec = Int(prev.timestamp.timeIntervalSince1970)
            let curSec = Int(metrics.timestamp.timeIntervalSince1970)
            if !isAudioPlaying && (prevSec != curSec || prev.keepAwakeActive != metrics.keepAwakeActive) {
                setNeedsDisplay(r.clock)
            }

        case .inspector(let kind):
            // AirPods and Agent Inspectors render zero SystemMetrics fields -> 0 wasted 1 Hz redraws!
            if kind == .airpods || kind == .agent {
                return
            }
            inspectorTickCount += 1
            if inspectorTickCount % 2 == 0 {
                if kind == .cpu {
                    refreshTopProcesses(isCPU: true)
                } else if kind == .ram {
                    refreshTopProcesses(isCPU: false)
                }
            }
            needsDisplay = true
        case .fanSlider:
            needsDisplay = true
        default:
            break
        }
    }

    func updateWaveform(bands: [Float], isActive: Bool) {
        let stateChanged = (self.isAudioPlaying != isActive)
        self.waveformBands = bands
        self.isAudioPlaying = isActive
        // If audio just started playing on home screen and we don't have current track metadata/art yet, fetch once
        if stateChanged && isActive && mediaState.artwork == nil {
            MediaController.shared.fetchNowPlaying { [weak self] state in
                self?.applyExternalMediaState(state)
            }
        }
        // Fast-path: only dirty the tiny 85x30pt waveform slot when cockpit is visible!
        if case .none = activeHUD {
            let inSteadyArtHold = (homeArtFlashImage != nil && homeArtFlashStart > 0 && {
                let dt = CFAbsoluteTimeGetCurrent() - homeArtFlashStart
                return dt > 0.36 && dt < (Self.homeArtFlashDuration - 0.45)
            }())
            if !inSteadyArtHold {
                setNeedsDisplay(panelRects(for: bounds).clock)
            }
        } else if case .media = activeHUD, stateChanged {
            // Immediately reflect on-screen play/pause in the Media Overlay!
            if mediaState.source == .universal {
                mediaState.isPlaying = isActive
                needsDisplay = true
            } else {
                MediaController.shared.fetchNowPlaying { [weak self] state in
                    self?.applyExternalMediaState(state)
                }
            }
        }
    }

    func updateAgentState(_ state: AgentHarnessState) {
        let prevHarness = self.agentState.activeHarness
        self.agentState = state
        configureMascotTimer()

        switch activeHUD {
        case .none:
            if prevHarness != state.activeHarness {
                // Split or unsplit the Thermal panel cleanly
                setNeedsDisplay(panelRects(for: bounds).thermal)
            } else if state.activeHarness != nil && waitingAgentName == nil {
                setNeedsDisplay(mascotSlotRect(in: panelRects(for: bounds).thermal))
            }
        case .inspector(.agent):
            if state.activeHarness == nil {
                dismissActiveHUD()
            } else {
                needsDisplay = true
            }
        default:
            break
        }
    }

    func setMascotAnimationAllowed(_ allowed: Bool) {
        isMascotAnimationAllowed = allowed
        if !allowed {
            stopNumericRollBurst()
            cancelHUDTransition()
            airpodsAnimTimer?.invalidate()
            airpodsAnimTimer = nil
            stopFanSliderAnimTimer()
        } else if case .inspector(.airpods) = activeHUD, airpodsAnimTimer == nil {
            startAirPodsInspectorAnimTimer()
        } else if case .fanSlider = activeHUD, fanSliderAnimTimer == nil {
            startFanSliderAnimTimer()
        }
        configureMascotTimer()
        updateHomeAirPodsSpinLayers()
    }

    private func startNumericRollBurst() {
        guard isMascotAnimationAllowed, previewTimeOverride == nil else { return }
        guard numericRollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, self.isMascotAnimationAllowed else {
                t.invalidate()
                self?.numericRollTimer = nil
                return
            }
            let rects = self.numericRoller.activeDirtyRects()
            if !rects.isEmpty {
                for r in rects {
                    self.setNeedsDisplay(r)
                }
            } else {
                t.invalidate()
                self.numericRollTimer = nil
            }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        numericRollTimer = timer
    }

    /// Checks AppKit's exact disjoint dirty-rect list (so CPU + Clock rolling together never wakes up RAM/Thermal/Network!).
    @inline(__always)
    private func regionNeedsDraw(_ rect: NSRect, dirtyRect: NSRect) -> Bool {
        if previewTimeOverride != nil {
            return dirtyRect.intersects(rect)
        }
        return needsToDraw(rect)
    }

    private func stopNumericRollBurst() {
        numericRollTimer?.invalidate()
        numericRollTimer = nil
    }

    private func drawRollingNumeric(
        ctx: CGContext,
        key: String,
        text: String,
        anchorX: CGFloat,
        y: CGFloat,
        alignment: NumericTextRoller.Alignment,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor,
        animate: Bool = true
    ) {
        let font = Self.cachedFont(size: size, weight: weight, mono: true)
        let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
        numericRoller.draw(
            ctx: ctx,
            key: key,
            text: text,
            anchorX: anchorX,
            y: y,
            alignment: alignment,
            font: font,
            color: color,
            animate: animate,
            now: now
        )
    }

    private func thermalSplitX(in thermalRect: NSRect) -> CGFloat {
        // Pure icon-only harness logo needs only ~46pt, leaving extra room for Thermal & Network+AirPods!
        let logoW: CGFloat = min(50.0, floor(thermalRect.width * 0.32))
        return floor(thermalRect.maxX - logoW)
    }

    private func mascotSlotRect(in thermalRect: NSRect) -> NSRect {
        let splitX = thermalSplitX(in: thermalRect)
        return NSRect(x: splitX + 1, y: thermalRect.minY, width: max(20, thermalRect.maxX - splitX - 1), height: thermalRect.height)
    }

    /// Runs a lightweight ~15 FPS partial-rect redraw ONLY while Claude Code (Clawd mascot) is active & visible.
    /// AGY and Codex render crisp static logos with 0 FPS / 0 idle wakeups!
    private func configureMascotTimer() {
        let shouldAnimate: Bool
        if !isMascotAnimationAllowed || agentState.activeHarness != .claude {
            shouldAnimate = false
        } else {
            switch activeHUD {
            case .none, .inspector(.agent):
                shouldAnimate = true
            default:
                shouldAnimate = false
            }
        }

        if !shouldAnimate {
            mascotAnimTimer?.invalidate()
            mascotAnimTimer = nil
            return
        }
        guard mascotAnimTimer == nil else { return }

        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            guard let self = self, self.agentState.activeHarness != nil else { return }
            switch self.activeHUD {
            case .none:
                if self.waitingAgentName == nil {
                    self.setNeedsDisplay(self.mascotSlotRect(in: self.panelRects(for: self.bounds).thermal))
                }
            case .inspector(.agent):
                self.setNeedsDisplay(NSRect(x: 0, y: 0, width: 92, height: self.bounds.height))
            default:
                self.configureMascotTimer()
            }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        mascotAnimTimer = timer
    }

    private func installHomeAirPodsSpinLayersIfNeeded() {
        guard !homeAirPodsSpinLayersInstalled, let rootLayer = layer else { return }
        homeAirPodsSpinLayersInstalled = true
        let noActions: [String: CAAction] = [
            "contentsRect": NSNull(),
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "contents": NSNull()
        ]
        for sub in [homeAirPodsBudsLayer, homeAirPodsCaseLayer] {
            sub.actions = noActions
            sub.contentsScale = 2.0
            sub.minificationFilter = .trilinear
            sub.magnificationFilter = .linear
            sub.isOpaque = false
            sub.isHidden = true
            rootLayer.addSublayer(sub)
        }
    }

    private func computeHomeAirPodsIconFrames() -> (buds: CGRect, caseFrame: CGRect) {
        let net = panelRects(for: bounds).network
        let splitX = floor(net.minX + net.width * 0.70)
        let apMinX = splitX + 1.0
        let padX: CGFloat = 5.0
        let iconColW: CGFloat = 13.8

        let budsAspect = Self.airpodsBudsCropInFrame.width / Self.airpodsBudsCropInFrame.height
        let budsH = min(8.6, 13.0 / budsAspect)
        let budsW = budsH * budsAspect
        let budsFrame = CGRect(
            x: apMinX + padX + (iconColW - budsW) / 2.0,
            y: 16.2 + (10.5 - budsH) / 2.0,
            width: budsW,
            height: budsH
        )

        let caseAspect = Self.airpodsCaseCropInFrame.width / Self.airpodsCaseCropInFrame.height
        let caseH = min(8.2, 10.9 / caseAspect)
        let caseW = caseH * caseAspect
        let caseFrame = CGRect(
            x: apMinX + padX + (iconColW - caseW) / 2.0,
            y: 3.2 + (10.0 - caseH) / 2.0,
            width: caseW,
            height: caseH
        )
        return (budsFrame, caseFrame)
    }

    /// Drives the Home View AirPods buds & case at hardware-locked 60 FPS via GPU CAKeyframeAnimation on contentsRect
    /// (0% CPU, 0 timers, 0 main-thread wakeups!). Auto-hides on sleep/overlay/morph and frees VRAM/RAM on disconnect.
    private func updateHomeAirPodsSpinLayers() {
        installHomeAirPodsSpinLayersIfNeeded()

        let isAirPodsHUD: Bool = {
            switch activeHUD {
            case .inspector(.airpods), .airpodsToast: return true
            default: return false
            }
        }()

        let shouldShowHomeSpin: Bool
        if !isMascotAnimationAllowed || previewTimeOverride != nil || connectedAirPodsName == nil || hudTransition != nil || bounds.width < 10 {
            shouldShowHomeSpin = false
        } else if case .none = activeHUD {
            shouldShowHomeSpin = true
        } else {
            shouldShowHomeSpin = false
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if !shouldShowHomeSpin {
            homeAirPodsBudsLayer.isHidden = true
            homeAirPodsCaseLayer.isHidden = true
            homeAirPodsBudsLayer.removeAnimation(forKey: "spin")
            homeAirPodsCaseLayer.removeAnimation(forKey: "spin")
            if connectedAirPodsName == nil && !isAirPodsHUD {
                homeAirPodsBudsLayer.contents = nil
                homeAirPodsCaseLayer.contents = nil
                airpodsSpriteSheet = nil
            }
            return
        }

        if airpodsSpriteSheet == nil {
            airpodsSpriteSheet = Self.loadAirPodsSpriteSheet()
        }
        guard let sheet = airpodsSpriteSheet else {
            homeAirPodsBudsLayer.isHidden = true
            homeAirPodsCaseLayer.isHidden = true
            return
        }

        let frames = computeHomeAirPodsIconFrames()
        let showCase = (connectedAirPodsBattery?.caseLevel != nil)

        if homeAirPodsBudsLayer.contents == nil {
            homeAirPodsBudsLayer.contents = sheet
        }
        homeAirPodsBudsLayer.frame = frames.buds
        if homeAirPodsBudsLayer.isHidden {
            homeAirPodsBudsLayer.isHidden = false
        }
        if homeAirPodsBudsLayer.animation(forKey: "spin") == nil {
            let anim = CAKeyframeAnimation(keyPath: "contentsRect")
            anim.values = Self.airpodsBudsContentsRects
            anim.calculationMode = .discrete
            anim.duration = 6.0
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            homeAirPodsBudsLayer.add(anim, forKey: "spin")
        }

        if showCase {
            if homeAirPodsCaseLayer.contents == nil {
                homeAirPodsCaseLayer.contents = sheet
            }
            homeAirPodsCaseLayer.frame = frames.caseFrame
            if homeAirPodsCaseLayer.isHidden {
                homeAirPodsCaseLayer.isHidden = false
            }
            if homeAirPodsCaseLayer.animation(forKey: "spin") == nil {
                let anim = CAKeyframeAnimation(keyPath: "contentsRect")
                anim.values = Self.airpodsCaseContentsRects
                anim.calculationMode = .discrete
                anim.duration = 6.0
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                homeAirPodsCaseLayer.add(anim, forKey: "spin")
            }
        } else {
            homeAirPodsCaseLayer.isHidden = true
            homeAirPodsCaseLayer.removeAnimation(forKey: "spin")
        }
    }

    func updateMicStatus(isInUse: Bool, isMuted: Bool) {
        let layoutChanged = (self.isMicInUse != isInUse)
        let muteChanged = (self.isSystemMicMuted != isMuted)
        guard layoutChanged || muteChanged else { return }
        self.isMicInUse = isInUse
        self.isSystemMicMuted = isMuted
        if layoutChanged {
            updateHomeAirPodsSpinLayers()
        }
        if case .none = activeHUD {
            if layoutChanged {
                needsDisplay = true
            } else {
                setNeedsDisplay(panelRects(for: bounds).mic)
            }
        } else if case .micRequestFlash = activeHUD, (!isInUse || !isMuted) {
            dismissActiveHUD()
        }
    }

    func updateFanControlState(_ state: FanControlSnapshot) {
        self.fanControlState = state
        let now = CFAbsoluteTimeGetCurrent()
        // Never let an in-flight/slightly-delayed SMC readback snap the slider back right after user tap/drag!
        if !fanSliderDragging && (now - fanSliderLastUserWriteTime) >= 0.85 {
            if case .custom(let rpm) = state.mode {
                fanSliderTargetRPM = rpm
            } else if case .fullBlast = state.mode {
                fanSliderTargetRPM = state.maxRPM
            }
        }
        if case .fanSlider = activeHUD {
            if !state.enabled || !state.available {
                openInspector(.thermal, animated: false)
            } else {
                needsDisplay = true
            }
        } else if case .inspector(.thermal) = activeHUD {
            needsDisplay = true
        }
    }

    func updateConnectedAirPods(name: String?, battery: BluetoothBatteryInfo?) {
        connectedAirPodsName = name
        connectedAirPodsBattery = battery
        updateHomeAirPodsSpinLayers()
        switch activeHUD {
        case .none:
            setNeedsDisplay(panelRects(for: bounds).network)
        case .inspector(.airpods):
            if name == nil {
                dismissActiveHUD(animated: true)
            } else {
                needsDisplay = true
            }
        default:
            break
        }
    }

    /// Shows a sleek iOS-style 60 FPS rotating AirPods Pro 2 battery toast, restoring pinned Media/Inspector afterward.
    func showAirPodsBatteryToast(deviceName: String, battery: BluetoothBatteryInfo?, duration: TimeInterval = 5.2) {
        if case .volumeSlide = gestureMode { return }
        if case .brightnessSlide = gestureMode { return }
        if case .keyboardBrightnessSlide = gestureMode { return }
        if case .mediaScrubbing = gestureMode { return }

        let wasMediaPinned: Bool = {
            if case .media = activeHUD, isMediaOverlayPinned { return true }
            return false
        }()
        let previousInspector: InspectorKind? = {
            if case .inspector(let kind) = activeHUD { return kind }
            return nil
        }()

        // Capture a single 2x backdrop snapshot before switching so the AirPods Dynamic Island card
        // eases smoothly in over the current screen and dissolves smoothly right back into it!
        let prevHUD = activeHUD
        let backdropSnap: CGImage? = (isMascotAnimationAllowed && previewTimeOverride == nil)
            ? captureViewSnapshot(for: prevHUD)
            : nil

        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        flashAnimTimer?.invalidate()
        flashAnimTimer = nil
        airpodsAnimTimer?.invalidate()
        airpodsAnimTimer = nil

        if airpodsSpriteSheet == nil {
            airpodsSpriteSheet = Self.loadAirPodsSpriteSheet()
        }
        airpodsToastBackdrop = backdropSnap
        airpodsToastRestoreMedia = wasMediaPinned
        airpodsToastRestoreInspector = previousInspector

        let start = CFAbsoluteTimeGetCurrent()
        airpodsToastCardRectCached = airPodsToastCardRect(name: deviceName, battery: battery)
        activeHUD = .airpodsToast(name: deviceName, battery: battery, startTime: start, duration: duration)
        configureMascotTimer()
        needsDisplay = true

        // 60 FPS animation timer: full-bar during 0.36s entrance & 0.38s exit ease, partial-rect during steady middle!
        let animTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, case .airpodsToast(_, _, let t0, let dur) = self.activeHUD else {
                t.invalidate()
                self?.airpodsAnimTimer = nil
                return
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            if elapsed >= dur {
                t.invalidate()
                self.finishAirPodsBatteryToast()
                return
            }
            if elapsed <= 0.38 || elapsed >= (dur - 0.40) {
                self.needsDisplay = true
            } else {
                // Fast-path: dirty ONLY the rotating AirPods sprite inside the cached centered card!
                let cardRect = self.airpodsToastCardRectCached
                let animRect = NSRect(x: cardRect.minX + 10, y: 1, width: 58, height: self.bounds.height - 2)
                self.setNeedsDisplay(animRect)
            }
        }
        animTimer.tolerance = 0.002
        RunLoop.main.add(animTimer, forMode: .common)
        airpodsAnimTimer = animTimer
    }

    private func finishAirPodsBatteryToast() {
        airpodsAnimTimer?.invalidate()
        airpodsAnimTimer = nil
        if connectedAirPodsName == nil {
            airpodsSpriteSheet = nil
        }
        airpodsToastBackdrop = nil
        let restoreMedia = airpodsToastRestoreMedia
        let restoreInsp = airpodsToastRestoreInspector
        airpodsToastRestoreMedia = false
        airpodsToastRestoreInspector = nil
        if restoreMedia {
            activeHUD = .media
            isMediaOverlayPinned = true
            configureMediaTickTimer(force: true)
            needsDisplay = true
        } else if let kind = restoreInsp {
            openInspector(kind, animated: false)
        } else {
            dismissActiveHUD()
        }
    }

    private func beginEarlyAirPodsToastExit() {
        guard case .airpodsToast(let name, let bat, let t0, let dur) = activeHUD else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let exitWindow: TimeInterval = 0.34
        let elapsed = now - t0
        if elapsed < (dur - exitWindow) {
            // Fast-forward cleanly to the smooth exit leg so even tap-to-dismiss glides out at 60 FPS!
            activeHUD = .airpodsToast(name: name, battery: bat, startTime: now - (dur - exitWindow), duration: dur)
            needsDisplay = true
        }
    }

    private static func loadAirPodsSpriteSheet() -> CGImage? {
        var candidates: [URL] = []
        if let resURL = Bundle.main.url(forResource: "airpods_pro_2_sheet", withExtension: "png") {
            candidates.append(resURL)
        }
        let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/airpods_pro_2_sheet.png")
        candidates.append(cwdURL)
        if let execURL = Bundle.main.executableURL {
            // Check ../../../Resources when running from build/TouchBarCockpit.app/Contents/MacOS/
            let rel = execURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/airpods_pro_2_sheet.png")
            candidates.append(rel)
        }
        for url in candidates {
            if FileManager.default.fileExists(atPath: url.path),
               let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                // Pre-decode ONCE into a native premultiplied BGRA bitmap so CoreGraphics/CoreAnimation
                // never re-runs PNG decompression or CMS color-space conversion on every frame!
                let w = raw.width
                let h = raw.height
                let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                if let ctx = CGContext(
                    data: nil,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: rgbColorSpace,
                    bitmapInfo: bitmapInfo
                ) {
                    ctx.draw(raw, in: CGRect(x: 0, y: 0, width: w, height: h))
                    if let decoded = ctx.makeImage() {
                        return decoded
                    }
                }
                return raw
            }
        }
        return nil
    }

    func showTransientToast(title: String, detail: String, accent: NSColor = .systemCyan, duration: TimeInterval = 3.0) {
        let wasMediaPinned: Bool = {
            if case .media = activeHUD, isMediaOverlayPinned { return true }
            return false
        }()
        let previousInspector: InspectorKind? = {
            if case .inspector(let kind) = activeHUD { return kind }
            return nil
        }()

        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        activeHUD = .infoToast(title: title, detail: detail, accent: accent)
        configureMascotTimer()
        hudDismissTimer?.invalidate()
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if wasMediaPinned {
                self.activeHUD = .media
                self.isMediaOverlayPinned = true
                self.configureMediaTickTimer(force: true)
                self.needsDisplay = true
            } else if let kind = previousInspector {
                self.openInspector(kind, animated: false)
            } else {
                self.dismissActiveHUD()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hudDismissTimer = timer
        needsDisplay = true
    }

    private func scheduleHUDDismiss(after seconds: TimeInterval) {
        hudDismissTimer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.dismissActiveHUD()
        }
        RunLoop.main.add(timer, forMode: .common)
        hudDismissTimer = timer
    }

    /// Captures the currently visible expanded view (Media Overlay or Inspector) before entering a
    /// Volume / Display Brightness / Keyboard Backlight slider, preserving it across slider switches.
    private func captureSliderReturnTargetIfNeeded() {
        switch activeHUD {
        case .none:
            sliderReturnTarget = .home
            numericRoller.resetPrefix("slider.")
        case .media:
            sliderReturnTarget = .media(pinned: isMediaOverlayPinned)
            numericRoller.resetPrefix("slider.")
        case .inspector(let kind):
            sliderReturnTarget = .inspector(kind)
            numericRoller.resetPrefix("slider.")
        case .fanSlider:
            sliderReturnTarget = .fanSlider
            numericRoller.resetPrefix("slider.")
        case .volume, .brightness, .keyboardBrightness:
            break
        default:
            numericRoller.resetPrefix("slider.")
            break
        }
    }

    private func scheduleSliderDismiss(after seconds: TimeInterval) {
        hudDismissTimer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.dismissSliderHUD()
        }
        RunLoop.main.add(timer, forMode: .common)
        hudDismissTimer = timer
    }

    private func dismissSliderHUD() {
        let target = sliderReturnTarget
        sliderReturnTarget = .home
        cancelSliderSyncAndEase()
        numericRoller.resetPrefix("slider.")
        hudDismissTimer?.invalidate()
        hudDismissTimer = nil
        switch target {
        case .home:
            dismissActiveHUD()
        case .media(let pinned):
            activeHUD = .media
            isMediaOverlayPinned = pinned
            mediaPressedButton = nil
            isScrubbingMedia = false
            configureMascotTimer()
            configureMediaTickTimer(force: true)
            resetMediaAutoDismissIfNeeded()
            needsDisplay = true
        case .inspector(let kind):
            openInspector(kind, animated: false)
        case .fanSlider:
            openFanSliderHUD()
        }
    }

    private func cancelLongPress() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
    }

    private func cancelSliderSyncAndEase() {
        sliderSyncWorkItem?.cancel()
        sliderSyncWorkItem = nil
        sliderEaseTimer?.invalidate()
        sliderEaseTimer = nil
    }

    private func cancelHUDTransition() {
        hudTransitionTimer?.invalidate()
        hudTransitionTimer = nil
        hudTransition = nil
    }

    private func captureViewSnapshot(for hud: ActiveHUD) -> CGImage? {
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let scale: CGFloat = 2.0
        let w = Int(ceil(bounds.width * scale))
        let h = Int(ceil(bounds.height * scale))
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: Self.rgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.scaleBy(x: scale, y: scale)
        let savedHUD = activeHUD
        let savedTransition = hudTransition
        let savedPreview = previewTimeOverride
        isCapturingSnapshot = true
        activeHUD = hud
        hudTransition = nil
        previewTimeOverride = CFAbsoluteTimeGetCurrent()

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw(bounds)
        NSGraphicsContext.restoreGraphicsState()

        activeHUD = savedHUD
        hudTransition = savedTransition
        previewTimeOverride = savedPreview
        isCapturingSnapshot = false
        return ctx.makeImage()
    }

    private func startHUDMorphTransition(homeImage: CGImage, expandedImage: CGImage, originRect: CGRect, accent: NSColor, opening: Bool) {
        guard isMascotAnimationAllowed, previewTimeOverride == nil else {
            cancelHUDTransition()
            needsDisplay = true
            return
        }
        cancelHUDTransition()
        let start = CFAbsoluteTimeGetCurrent()
        let duration: TimeInterval = opening ? 0.28 : 0.27
        hudTransition = HUDMorphTransition(
            homeImage: homeImage,
            expandedImage: expandedImage,
            originRect: originRect,
            accent: accent,
            opening: opening,
            startTime: start,
            duration: duration
        )
        needsDisplay = true

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, let tr = self.hudTransition else {
                t.invalidate()
                self?.hudTransitionTimer = nil
                return
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - tr.startTime
            if elapsed >= tr.duration {
                t.invalidate()
                self.hudTransitionTimer = nil
                self.hudTransition = nil
                self.needsDisplay = true
            } else {
                self.needsDisplay = true
            }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        hudTransitionTimer = timer
    }

    private func originAndAccent(for kind: InspectorKind) -> (rect: NSRect, accent: NSColor) {
        let rects = panelRects(for: bounds)
        switch kind {
        case .cpu:
            return (rects.cpu, NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.98, alpha: 1.0))
        case .ram:
            return (rects.ram, NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0))
        case .thermal:
            if agentState.activeHarness != nil {
                let splitX = thermalSplitX(in: rects.thermal)
                return (NSRect(x: rects.thermal.minX, y: 0, width: splitX - rects.thermal.minX, height: bounds.height), NSColor(calibratedRed: 0.99, green: 0.65, blue: 0.22, alpha: 1.0))
            }
            return (rects.thermal, NSColor(calibratedRed: 0.99, green: 0.65, blue: 0.22, alpha: 1.0))
        case .agent:
            let col = agentState.activeHarness?.accentColor ?? NSColor(calibratedRed: 0.96, green: 0.56, blue: 0.24, alpha: 1.0)
            return (mascotSlotRect(in: rects.thermal), col)
        case .power:
            return (rects.power, NSColor(calibratedRed: 0.24, green: 0.90, blue: 0.54, alpha: 1.0))
        case .network:
            if connectedAirPodsName != nil {
                let w = floor(rects.network.width * 0.70)
                return (NSRect(x: rects.network.minX, y: 0, width: w, height: bounds.height), NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0))
            }
            return (rects.network, NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0))
        case .airpods:
            let splitX = floor(rects.network.minX + rects.network.width * 0.70)
            let apRect = NSRect(x: splitX + 1, y: 0, width: max(20, rects.network.maxX - splitX - 1), height: bounds.height)
            return (apRect, NSColor(calibratedRed: 0.30, green: 0.84, blue: 0.99, alpha: 1.0))
        }
    }

    private func dismissActiveHUD(animated: Bool = false) {
        let shouldAnimateCollapse: Bool
        let prevHUD = activeHUD
        if animated && isMascotAnimationAllowed && previewTimeOverride == nil {
            switch prevHUD {
            case .inspector, .media:
                shouldAnimateCollapse = true
            default:
                shouldAnimateCollapse = false
            }
        } else {
            shouldAnimateCollapse = false
        }

        let expandedSnap: CGImage? = shouldAnimateCollapse ? captureViewSnapshot(for: prevHUD) : nil
        let originRect = lastExpandedOriginRect.width > 4 ? lastExpandedOriginRect : panelRects(for: bounds).clock
        let accent = lastExpandedAccent

        cancelHUDTransition()
        hudDismissTimer?.invalidate()
        hudDismissTimer = nil
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        previousLyricText = nil
        lyricTransitionStart = 0
        flashAnimTimer?.invalidate()
        flashAnimTimer = nil
        airpodsAnimTimer?.invalidate()
        airpodsAnimTimer = nil
        if connectedAirPodsName == nil {
            airpodsSpriteSheet = nil
        }
        airpodsToastBackdrop = nil
        airpodsToastRestoreMedia = false
        airpodsToastRestoreInspector = nil
        AudioController.shared.stopObservingAirPodsControl()
        mediaAccentTimer?.invalidate()
        mediaAccentTimer = nil
        lyricNudgeHoldWorkItem?.cancel()
        lyricNudgeHoldWorkItem = nil
        cancelSliderSyncAndEase()
        mediaPressedButton = nil
        airpodsPressedMode = nil
        airpodsClosePressed = false
        fanPressedPill = nil
        fanSliderPressedButton = nil
        if fanSliderDragging {
            fanSliderDragging = false
            onSetFanCustomRPM?(fanSliderTargetRPM, false)
        }
        isScrubbingMedia = false
        metaSwipeOffsetX = 0
        metaSwipeArmedDir = 0
        isNudgingLyricsSync = false
        lyricsSwipeHint = 0
        isMediaOverlayPinned = false
        sliderReturnTarget = .home
        activeHUD = .none
        stopNumericRollBurst()
        numericRoller.resetPrefix("home.")
        numericRoller.resetPrefix("slider.")
        configureMascotTimer()

        if let expSnap = expandedSnap, let homeSnap = captureViewSnapshot(for: .none) {
            startHUDMorphTransition(
                homeImage: homeSnap,
                expandedImage: expSnap,
                originRect: originRect,
                accent: accent,
                opening: false
            )
        } else {
            needsDisplay = true
        }
    }

    private func resetMediaAutoDismissIfNeeded() {
        if isMediaOverlayPinned {
            hudDismissTimer?.invalidate()
            hudDismissTimer = nil
        } else {
            scheduleHUDDismiss(after: 10.0)
        }
    }

    /// Flashes the full Touch Bar crimson/coral for 3.2s when an app opens the microphone while OS mic is muted,
    /// offering an immediate right-edge UNMUTE pill before settling to the persistent far-right MUTED button.
    func triggerMicRequestFlash(appName: String) {
        if case .volumeSlide = gestureMode { return }
        if case .brightnessSlide = gestureMode { return }
        if case .keyboardBrightnessSlide = gestureMode { return }
        if case .mediaScrubbing = gestureMode { return }
        if case .mediaMetaSwipe = gestureMode { return }
        if case .mediaLyricsInteract = gestureMode { return }

        let wasMediaPinned = (isMediaOverlayPinned && {
            if case .media = activeHUD { return true }
            return false
        }())

        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        previousLyricText = nil
        lyricTransitionStart = 0
        flashAnimTimer?.invalidate()

        let start = CFAbsoluteTimeGetCurrent()
        activeHUD = .micRequestFlash(appName: appName, startTime: start)
        configureMascotTimer()
        needsDisplay = true

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard case .micRequestFlash(_, let t0) = self.activeHUD else {
                self.flashAnimTimer?.invalidate()
                self.flashAnimTimer = nil
                return
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            if elapsed >= 3.5 {
                self.flashAnimTimer?.invalidate()
                self.flashAnimTimer = nil
                if wasMediaPinned {
                    self.activeHUD = .media
                    self.isMediaOverlayPinned = true
                    self.configureMediaTickTimer(force: true)
                    self.needsDisplay = true
                } else {
                    self.dismissActiveHUD()
                }
            } else {
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        flashAnimTimer = timer
    }

    /// Gently glows the entire Touch Bar warm amber for a full 3.2s when a coding agent finishes its turn.
    /// Only persists the amber "Agent Waiting" pill in the M2 Temp slot when `persistBanner == true` (i.e. user is outside the terminal).
    func triggerAgentFlash(agent: String, persistBanner: Bool = true) {
        if persistBanner {
            waitingAgentName = agent
        }

        // Don't interrupt an active drag/gesture; still set the persistent badge in M2 Temp slot
        if case .volumeSlide = gestureMode { needsDisplay = true; return }
        if case .brightnessSlide = gestureMode { needsDisplay = true; return }
        if case .keyboardBrightnessSlide = gestureMode { needsDisplay = true; return }
        if case .mediaScrubbing = gestureMode { needsDisplay = true; return }
        if case .mediaMetaSwipe = gestureMode { needsDisplay = true; return }
        if case .mediaLyricsInteract = gestureMode { needsDisplay = true; return }

        let wasMediaPinned = (isMediaOverlayPinned && {
            if case .media = activeHUD { return true }
            return false
        }())
        let previousInspector: InspectorKind? = {
            if case .inspector(let kind) = activeHUD { return kind }
            return nil
        }()

        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        previousLyricText = nil
        lyricTransitionStart = 0
        flashAnimTimer?.invalidate()

        let start = CFAbsoluteTimeGetCurrent()
        activeHUD = .agentFlash(agent: agent, startTime: start)
        configureMascotTimer()
        needsDisplay = true

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard case .agentFlash(_, let t0) = self.activeHUD else {
                self.flashAnimTimer?.invalidate()
                self.flashAnimTimer = nil
                return
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            if elapsed >= 3.5 {
                self.flashAnimTimer?.invalidate()
                self.flashAnimTimer = nil
                if wasMediaPinned {
                    self.activeHUD = .media
                    self.isMediaOverlayPinned = true
                    self.configureMediaTickTimer()
                    self.needsDisplay = true
                } else if let kind = previousInspector {
                    self.openInspector(kind, animated: false)
                } else {
                    self.dismissActiveHUD()
                }
            } else {
                self.needsDisplay = true
            }
        }
        timer.tolerance = 0.008
        RunLoop.main.add(timer, forMode: .common)
        flashAnimTimer = timer
    }

    func clearWaitingAgent() {
        guard waitingAgentName != nil else { return }
        waitingAgentName = nil
        if case .agentFlash = activeHUD {
            dismissActiveHUD()
        } else {
            needsDisplay = true
        }
    }

    /// Full-width OLED breathing flash when a long-running CLI build/test command completes (emerald = ok, coral = fail).
    func triggerCommandFlash(ok: Bool, command: String, duration: String) {
        if case .volumeSlide = gestureMode { return }
        if case .brightnessSlide = gestureMode { return }
        if case .keyboardBrightnessSlide = gestureMode { return }
        if case .mediaScrubbing = gestureMode { return }
        if case .mediaMetaSwipe = gestureMode { return }
        if case .mediaLyricsInteract = gestureMode { return }

        let wasMediaPinned = (isMediaOverlayPinned && {
            if case .media = activeHUD { return true }
            return false
        }())
        let previousInspector: InspectorKind? = {
            if case .inspector(let kind) = activeHUD { return kind }
            return nil
        }()

        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        previousLyricText = nil
        lyricTransitionStart = 0
        flashAnimTimer?.invalidate()

        let start = CFAbsoluteTimeGetCurrent()
        activeHUD = .commandFlash(ok: ok, command: command, duration: duration, startTime: start)
        configureMascotTimer()
        needsDisplay = true

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard case .commandFlash(_, _, _, let t0) = self.activeHUD else {
                self.flashAnimTimer?.invalidate()
                self.flashAnimTimer = nil
                return
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            if elapsed >= 3.0 {
                self.flashAnimTimer?.invalidate()
                self.flashAnimTimer = nil
                if wasMediaPinned {
                    self.activeHUD = .media
                    self.isMediaOverlayPinned = true
                    self.configureMediaTickTimer(force: true)
                    self.needsDisplay = true
                } else if let kind = previousInspector {
                    self.openInspector(kind, animated: false)
                } else {
                    self.dismissActiveHUD()
                }
            } else {
                self.needsDisplay = true
            }
        }
        timer.tolerance = 0.008
        RunLoop.main.add(timer, forMode: .common)
        flashAnimTimer = timer
    }

    // MARK: - Album-Art Dynamic Accent Color Theming
    private func updateMediaAccentForCurrentTrack(animate: Bool) {
        let key = "\(mediaState.title)|\(mediaState.artist)"
        let hasArt = (mediaState.artwork != nil)
        if key == mediaAccentArtKey && hasArt == mediaAccentHadArt {
            return
        }
        mediaAccentArtKey = key
        mediaAccentHadArt = hasArt

        let nextAccent: NSColor
        if let art = mediaState.artwork, let extracted = Self.extractVibrantAccentColor(from: art) {
            nextAccent = extracted
        } else {
            nextAccent = Self.defaultMediaAccent
        }

        let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
        let curColor = resolvedMediaAccent(at: now)
        mediaAccentFrom = curColor
        mediaAccentTarget = nextAccent

        if !animate || previewTimeOverride != nil {
            mediaAccentAnimStart = 0
            mediaAccentTimer?.invalidate()
            mediaAccentTimer = nil
            return
        }

        mediaAccentAnimStart = now
        mediaAccentTimer?.invalidate()
        let duration: TimeInterval = 0.38
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] t in
            guard let self = self else {
                t.invalidate()
                return
            }
            let dt = CFAbsoluteTimeGetCurrent() - self.mediaAccentAnimStart
            switch self.activeHUD {
            case .media:
                self.needsDisplay = true
            case .none where self.isAudioPlaying:
                self.setNeedsDisplay(self.panelRects(for: self.bounds).clock)
            default:
                t.invalidate()
                self.mediaAccentTimer = nil
                self.mediaAccentFrom = self.mediaAccentTarget
                self.mediaAccentAnimStart = 0
                return
            }
            if dt >= duration {
                t.invalidate()
                self.mediaAccentTimer = nil
                self.mediaAccentFrom = self.mediaAccentTarget
                self.mediaAccentAnimStart = 0
            }
        }
        timer.tolerance = 0.006
        RunLoop.main.add(timer, forMode: .common)
        mediaAccentTimer = timer
    }

    private func triggerHomeAlbumArtFlash(image: NSImage) {
        homeArtFlashImage = image
        homeArtFlashStart = CFAbsoluteTimeGetCurrent()
        homeArtFlashTimer?.invalidate()

        let duration = Self.homeArtFlashDuration
        let fadeInEnd: TimeInterval = 0.36
        let fadeOutStart: TimeInterval = max(fadeInEnd, duration - 0.44)
        if case .none = activeHUD {
            setNeedsDisplay(panelRects(for: bounds).clock)
        }

        // Phase 1: 30 FPS fade-in -> Phase 2: 0-wakeup one-shot sleep during static hold -> Phase 3: 30 FPS fade-out
        func startBurstTimer() {
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] t in
                guard let self = self else { t.invalidate(); return }
                let elapsed = CFAbsoluteTimeGetCurrent() - self.homeArtFlashStart
                if elapsed >= duration {
                    t.invalidate()
                    self.homeArtFlashTimer = nil
                    self.homeArtFlashImage = nil
                    self.homeArtFlashStart = 0
                    if case .none = self.activeHUD {
                        self.setNeedsDisplay(self.panelRects(for: self.bounds).clock)
                    }
                    return
                }
                if case .none = self.activeHUD {
                    self.setNeedsDisplay(self.panelRects(for: self.bounds).clock)
                }
                if elapsed > fadeInEnd && elapsed < fadeOutStart {
                    t.invalidate()
                    let holdRem = max(0.05, fadeOutStart - elapsed)
                    let holdTimer = Timer(timeInterval: holdRem, repeats: false) { [weak self] _ in
                        guard let self = self, self.homeArtFlashImage != nil else { return }
                        startBurstTimer()
                    }
                    holdTimer.tolerance = 0.02
                    RunLoop.main.add(holdTimer, forMode: .common)
                    self.homeArtFlashTimer = holdTimer
                }
            }
            timer.tolerance = 0.008
            RunLoop.main.add(timer, forMode: .common)
            homeArtFlashTimer = timer
        }
        startBurstTimer()
    }

    private func resolvedMediaAccent(at now: CFAbsoluteTime) -> NSColor {
        guard mediaAccentAnimStart > 0 else { return mediaAccentTarget }
        let p = min(1.0, max(0.0, (now - mediaAccentAnimStart) / 0.38))
        if p >= 1.0 { return mediaAccentTarget }
        let ease = CGFloat(p * p * (3.0 - 2.0 * p))
        guard let c1 = mediaAccentFrom.usingColorSpace(.deviceRGB),
              let c2 = mediaAccentTarget.usingColorSpace(.deviceRGB) else {
            return mediaAccentTarget
        }
        let r = c1.redComponent + (c2.redComponent - c1.redComponent) * ease
        let g = c1.greenComponent + (c2.greenComponent - c1.greenComponent) * ease
        let b = c1.blueComponent + (c2.blueComponent - c1.blueComponent) * ease
        return NSColor(calibratedRed: r, green: g, blue: b, alpha: 1.0)
    }

    /// Downsamples album artwork to an 8x8 RGBA buffer (< 0.05ms) and picks the most vibrant OLED-friendly hue.
    /// Returns nil for monochrome / grayscale / near-black covers so we cleanly fall back to emerald green.
    private static func extractVibrantAccentColor(from image: NSImage) -> NSColor? {
        let dim = 8
        var pixels = [UInt8](repeating: 0, count: dim * dim * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim * 4,
            space: rgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        let rect = CGRect(x: 0, y: 0, width: dim, height: dim)
        if let cgImg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            ctx.draw(cgImg, in: rect)
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: rect, from: .zero, operation: .copy, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
        }

        // 12 hue buckets (30 deg each) weighted by saturation & mid-high luminance
        let bins = 12
        var binWeight = [Double](repeating: 0, count: bins)
        var binR = [Double](repeating: 0, count: bins)
        var binG = [Double](repeating: 0, count: bins)
        var binB = [Double](repeating: 0, count: bins)

        for i in 0..<(dim * dim) {
            let base = i * 4
            let a = Double(pixels[base + 3]) / 255.0
            if a < 0.25 { continue }
            let r = min(1.0, (Double(pixels[base]) / 255.0) / a)
            let g = min(1.0, (Double(pixels[base + 1]) / 255.0) / a)
            let b = min(1.0, (Double(pixels[base + 2]) / 255.0) / a)

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let v = maxC
            let s = maxC > 0.001 ? (delta / maxC) : 0.0

            // Skip monochrome, near-black, or washed-out near-white pixels
            if s < 0.22 || v < 0.18 || (s < 0.26 && v > 0.88) { continue }

            var hue: Double = 0
            if delta > 0.0001 {
                if maxC == r {
                    hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
                } else if maxC == g {
                    hue = ((b - r) / delta) + 2.0
                } else {
                    hue = ((r - g) / delta) + 4.0
                }
                hue /= 6.0
                if hue < 0 { hue += 1.0 }
            }

            let bin = min(bins - 1, max(0, Int(hue * Double(bins))))
            let lumWeight = max(0.25, 1.0 - abs(v - 0.62) * 0.75)
            let w = pow(s, 1.55) * lumWeight * a
            binWeight[bin] += w
            binR[bin] += r * w
            binG[bin] += g * w
            binB[bin] += b * w
        }

        var bestBin = -1
        var bestW = 0.0
        for b in 0..<bins {
            if binWeight[b] > bestW {
                bestW = binWeight[b]
                bestBin = b
            }
        }
        guard bestBin >= 0, bestW >= 0.45 else { return nil }

        let avgR = CGFloat(binR[bestBin] / bestW)
        let avgG = CGFloat(binG[bestBin] / bestW)
        let avgB = CGFloat(binB[bestBin] / bestW)
        let raw = NSColor(calibratedRed: avgR, green: avgG, blue: avgB, alpha: 1.0)
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, al: CGFloat = 1
        raw.getHue(&h, saturation: &s, brightness: &v, alpha: &al)

        // Ensure crisp OLED vibrancy and readability on pure black
        let oledS = min(0.88, max(0.56, s))
        let oledV = min(0.98, max(0.78, v))
        return NSColor(calibratedHue: h, saturation: oledS, brightness: oledV, alpha: 1.0)
    }

    private func currentLyricOffset() -> Double {
        guard !currentLyricsKey.isEmpty else { return 0 }
        return lyricOffsetsByTrack[currentLyricsKey] ?? 0
    }

    private func currentLyricElapsed() -> Double {
        return max(0, currentPlaybackElapsed() + currentLyricOffset())
    }

    private func jumpToAdjacentLyricLine(direction: Int) {
        guard mediaState.canSeek, mediaState.duration > 0,
              let lines = currentLyrics?.lines, !lines.isEmpty else {
            return
        }
        let elapsed = currentLyricElapsed()
        let curIdx = currentLyrics?.activeLine(at: elapsed)?.index ?? -1

        var targetIdx: Int? = nil
        if direction > 0 {
            var i = max(0, curIdx + 1)
            while i < lines.count {
                if !lines[i].text.isEmpty { targetIdx = i; break }
                i += 1
            }
        } else {
            var i = (curIdx >= 0 ? curIdx - 1 : lines.count - 1)
            while i >= 0 {
                if !lines[i].text.isEmpty { targetIdx = i; break }
                i -= 1
            }
            // If already on the very first line, jump to its start
            if targetIdx == nil, curIdx >= 0, curIdx < lines.count, !lines[curIdx].text.isEmpty {
                targetIdx = curIdx
            }
        }

        guard let idx = targetIdx else { return }
        let lineTime = lines[idx].time
        let seekSec = max(0, min(mediaState.duration - 0.2, lineTime - currentLyricOffset()))
        mediaState.elapsed = seekSec
        mediaState.fetchedAt = Date()
        _ = syncActiveLyricIndex(elapsed: seekSec + currentLyricOffset(), animate: true)
        needsDisplay = true
        MediaController.shared.seek(to: seekSec) { [weak self] state in
            self?.applyExternalMediaState(state)
        }
    }

    private var hasActiveSyncedLyrics: Bool {
        guard mediaState.canSeek, mediaState.duration > 0,
              let lyrics = currentLyrics, lyrics.hasUsableLines else {
            return false
        }
        return true
    }

    private func currentPlaybackElapsed() -> Double {
        if isScrubbingMedia && mediaState.duration > 0 {
            return Double(scrubPreviewFraction) * mediaState.duration
        }
        return mediaState.interpolatedElapsed()
    }

    @discardableResult
    private func syncActiveLyricIndex(elapsed: Double, animate: Bool = true) -> Bool {
        let nextLine = currentLyrics?.activeLine(at: elapsed)
        let nextIdx = nextLine?.index ?? -1
        if nextIdx != activeLyricLineIndex {
            let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
            let prevText: String?
            if activeLyricLineIndex >= 0, let lines = currentLyrics?.lines, activeLyricLineIndex < lines.count {
                let txt = lines[activeLyricLineIndex].text
                prevText = txt.isEmpty ? nil : txt
            } else {
                prevText = nil
            }
            let canAnimate = animate && !isScrubbingMedia && (prevText != nil || (nextLine?.line.text.isEmpty == false))
            activeLyricLineIndex = nextIdx
            activeLyricLineChangedAt = now

            if canAnimate {
                previousLyricText = prevText
                lyricTransitionStart = now
                startLyricTransitionBurst()
            } else {
                stopLyricTransitionBurst()
            }
            return true
        }
        return false
    }

    private func startLyricTransitionBurst() {
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        guard case .media = activeHUD else { return }
        // If mediaTickTimer is already driving smooth 60 FPS word-sync frames, avoid running a competing timer!
        if mediaTickTimer != nil && mediaTickInterval <= (1.0 / 55.0) {
            return
        }
        let start = lyricTransitionStart
        let duration = Self.lyricTransitionDuration
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, case .media = self.activeHUD else {
                t.invalidate()
                self?.lyricTransitionTimer = nil
                return
            }
            let dt = CFAbsoluteTimeGetCurrent() - start
            let r = self.mediaOverlayRects(for: self.bounds)
            if r.lyrics.width > 0 {
                self.setNeedsDisplay(r.lyrics)
            }
            if dt >= duration {
                t.invalidate()
                self.lyricTransitionTimer = nil
                self.previousLyricText = nil
            }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        lyricTransitionTimer = timer
    }

    private func stopLyricTransitionBurst() {
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        previousLyricText = nil
        lyricTransitionStart = 0
    }

    private func refreshLyricsForCurrentTrack() {
        guard mediaState.canSeek, mediaState.duration > 0,
              !mediaState.title.isEmpty, !mediaState.artist.isEmpty else {
            if currentLyrics != nil || !currentLyricsKey.isEmpty {
                currentLyricsKey = ""
                currentLyrics = nil
                activeLyricLineIndex = -1
                stopLyricTransitionBurst()
            }
            return
        }

        let key = LyricsProvider.trackKey(title: mediaState.title, artist: mediaState.artist)
        guard key != currentLyricsKey else { return }

        currentLyricsKey = key
        currentLyrics = nil
        activeLyricLineIndex = -1
        cachedWordLayoutKey = ""
        cachedWordLayoutLineIndex = -1
        cachedWordGroups = []
        cachedWordTotalWidth = 0
        lyricCameraScrollX = 0
        lyricCameraLineIndex = -1
        activeLyricLineChangedAt = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
        stopLyricTransitionBurst()

        let title = mediaState.title
        let artist = mediaState.artist
        let album = mediaState.album
        let duration = mediaState.duration

        LyricsProvider.shared.fetchLyrics(title: title, artist: artist, album: album, duration: duration) { [weak self] lyrics in
            guard let self = self, self.currentLyricsKey == key else { return }
            self.currentLyrics = lyrics
            _ = self.syncActiveLyricIndex(elapsed: self.currentLyricElapsed(), animate: true)
            if case .media = self.activeHUD {
                self.configureMediaTickTimer()
                self.needsDisplay = true
            }
        }
    }

    func applyExternalMediaState(_ state: NowPlayingState) {
        var next = state
        // For browser/universal players (Zen YouTube, Chrome, IINA), sync live Play/Pause icon from real audio signal
        if next.source == .universal {
            next.isPlaying = isAudioPlaying
        }
        let trackChanged = (next.title != mediaState.title || next.artist != mediaState.artist || next.appBundleID != mediaState.appBundleID)

        // Phase-locked monotonic clock smoothing:
        // Routine 1s AppleScript polls have +-40-80ms IPC latency jitter. For the same actively-playing track,
        // absorb tiny IPC jitter via a gentle phase-lock nudge so 60 FPS word-synced lyrics NEVER hitch or snap
        // backward every second; snap immediately on genuine user seeks (>= 0.35s drift).
        if !trackChanged && next.isPlaying && mediaState.isPlaying && !isScrubbingMedia && next.duration > 0 {
            let now = Date()
            let localElapsed = mediaState.interpolatedElapsed(at: now)
            let incomingElapsed = next.interpolatedElapsed(at: now)
            let drift = incomingElapsed - localElapsed
            if abs(drift) < 0.35 {
                next.elapsed = max(0, min(next.duration, localElapsed + drift * 0.14))
                next.fetchedAt = now
            }
        }

        mediaState = next
        let newTrackKey = next.title.isEmpty ? "" : "\(next.title)|\(next.artist)"
        let isRealSongSwitch = !newTrackKey.isEmpty && newTrackKey != lastObservedMediaTrackKey
        if !newTrackKey.isEmpty {
            lastObservedMediaTrackKey = newTrackKey
        }
        if isRealSongSwitch && next.isPlaying {
            pendingHomeArtTrackKey = newTrackKey
        }

        if trackChanged {
            mediaOverlayStartTime = CFAbsoluteTimeGetCurrent()
            lastRenderedMediaSecond = -1
            numericRoller.reset(key: "media.elapsed")
        }
        updateMediaAccentForCurrentTrack(animate: trackChanged)

        // When on the home cockpit and a new song starts, briefly show its album cover (~2.8s)
        // in the right waveform slot, then smoothly crossfade back to the album-tinted waveform!
        if case .none = activeHUD {
            if let pending = pendingHomeArtTrackKey, pending == newTrackKey, let art = next.artwork {
                pendingHomeArtTrackKey = nil
                triggerHomeAlbumArtFlash(image: art)
            } else if isAudioPlaying {
                setNeedsDisplay(panelRects(for: bounds).clock)
            }
        } else if case .media = activeHUD {
            if pendingHomeArtTrackKey == newTrackKey {
                pendingHomeArtTrackKey = nil
            }
            refreshLyricsForCurrentTrack()
            _ = syncActiveLyricIndex(elapsed: currentLyricElapsed(), animate: !trackChanged)
            configureMediaTickTimer()
            needsDisplay = true
        }
    }

    private func openMediaOverlay(togglePlayback: Bool, pinned: Bool, originRect: NSRect? = nil, animated: Bool = true) {
        cancelLongPress()
        let wasHome: Bool = {
            if case .none = activeHUD { return true }
            return false
        }()
        let homeSnap: CGImage? = (animated && wasHome && isMascotAnimationAllowed && previewTimeOverride == nil)
            ? captureViewSnapshot(for: .none)
            : nil

        // Immediately purge stale state if the previous player app was quit!
        MediaController.shared.invalidateIfClosed()
        mediaState = MediaController.shared.lastState
        updateMediaAccentForCurrentTrack(animate: false)
        activeHUD = .media
        configureMascotTimer()
        isMediaOverlayPinned = pinned
        mediaPressedButton = nil
        airpodsPressedMode = nil
        airpodsClosePressed = false
        fanPressedPill = nil
        fanSliderPressedButton = nil
        if fanSliderDragging {
            fanSliderDragging = false
            onSetFanCustomRPM?(fanSliderTargetRPM, false)
        }
        isScrubbingMedia = false
        metaSwipeOffsetX = 0
        metaSwipeArmedDir = 0
        isNudgingLyricsSync = false
        lyricsSwipeHint = 0
        jogNormalizedOffset = 0
        jogAccumulatedSec = 0
        mediaOverlayStartTime = CFAbsoluteTimeGetCurrent()
        mediaMarqueeTickCount = 0
        lastRenderedMediaSecond = -1
        stopNumericRollBurst()
        numericRoller.reset(key: "media.elapsed")
        stopLyricTransitionBurst()
        refreshLyricsForCurrentTrack()
        _ = syncActiveLyricIndex(elapsed: currentLyricElapsed(), animate: false)
        resetMediaAutoDismissIfNeeded()

        let heroOrigin = originRect ?? panelRects(for: bounds).clock
        let heroAccent = resolvedMediaAccent(at: CFAbsoluteTimeGetCurrent())
        lastExpandedOriginRect = heroOrigin
        lastExpandedAccent = heroAccent

        if let homeSnap = homeSnap, let expSnap = captureViewSnapshot(for: .media) {
            startHUDMorphTransition(
                homeImage: homeSnap,
                expandedImage: expSnap,
                originRect: heroOrigin,
                accent: heroAccent,
                opening: true
            )
        } else {
            cancelHUDTransition()
            needsDisplay = true
        }

        let onState: (NowPlayingState) -> Void = { [weak self] state in
            self?.applyExternalMediaState(state)
        }

        if togglePlayback {
            MediaController.shared.togglePlayPause(completion: onState)
        } else {
            MediaController.shared.fetchNowPlaying(completion: onState)
        }

        configureMediaTickTimer(force: true)
    }

    /// Runs buttery 60 FPS partial-rect redraw ONLY when Media Overlay is open AND word-synced
    /// karaoke lyrics are actively playing; 30 FPS when the animated matrix scrubber or marquee is active;
    /// otherwise 2 Hz when paused (and stops completely on dismiss).
    private func configureMediaTickTimer(force: Bool = false) {
        let metaMarquee = mediaMetaNeedsMarquee()
        let lineMarquee = mediaLineLyricNeedsMarquee()
        let wordAnim = mediaNeedsWordSyncAnimation()
        let matrixAnim = mediaState.isPlaying
        let hasLyrics = hasActiveSyncedLyrics

        let interval: TimeInterval
        if wordAnim {
            interval = 1.0 / 60.0
        } else if matrixAnim || metaMarquee || lineMarquee {
            interval = 1.0 / 30.0
        } else if hasLyrics {
            interval = 0.15
        } else {
            interval = 0.5
        }

        if !force, mediaTickTimer != nil, abs(mediaTickInterval - interval) < 0.001 {
            return
        }

        mediaTickTimer?.invalidate()
        mediaTickInterval = interval
        // Spotify & Apple Music push track/play/pause live via DistributedNotificationCenter;
        // only poll every ~3s for external desktop-app seeks (1s for universal/VLC players).
        let isPushPlayer = (mediaState.source == .spotify || mediaState.source == .music)
        let pollMultiplier = isPushPlayer ? 3 : 1
        let metadataRefreshEvery = (wordAnim ? 60 : ((matrixAnim || metaMarquee || lineMarquee) ? 30 : (hasLyrics ? 7 : 2))) * pollMultiplier
        // Matrix scrubber animates smoothly at 30 FPS while playing (every 2nd tick at 60Hz, every tick at 30Hz)
        let scrubberRedrawEvery: Int
        if matrixAnim {
            scrubberRedrawEvery = wordAnim ? 2 : 1
        } else {
            scrubberRedrawEvery = wordAnim ? 30 : ((metaMarquee || lineMarquee) ? 15 : (hasLyrics ? 3 : 1))
        }
        let tick = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self, case .media = self.activeHUD else { return }
            if self.isScrubbingMedia { return }
            self.mediaMarqueeTickCount += 1

            // Keep track title, album cover, player switch, and duration live while Media Overlay is open
            if self.mediaMarqueeTickCount % metadataRefreshEvery == 0 {
                MediaController.shared.fetchNowPlaying { [weak self] state in
                    self?.applyExternalMediaState(state)
                }
            }

            let lyricChanged = self.syncActiveLyricIndex(elapsed: self.currentLyricElapsed())
            if lyricChanged {
                self.configureMediaTickTimer()
            }

            // Clear finished line transition state automatically on 60 FPS word-sync ticks
            if self.previousLyricText != nil && self.lyricTransitionStart > 0 {
                if CFAbsoluteTimeGetCurrent() - self.lyricTransitionStart >= Self.lyricTransitionDuration {
                    self.previousLyricText = nil
                }
            }

            let curElapsedSec = Int(max(0, self.currentPlaybackElapsed()))
            let secondTicked = (curElapsedSec != self.lastRenderedMediaSecond)
            if secondTicked {
                self.lastRenderedMediaSecond = curElapsedSec
            }

            let r = self.mediaOverlayRects(for: self.bounds)
            // Mark each zone as a disjoint dirty rect so left meta + right scrubber never force redraws of stationary middle lyrics!
            let scrubberDue = (self.mediaMarqueeTickCount % scrubberRedrawEvery == 0) || secondTicked
            if scrubberDue {
                self.setNeedsDisplay((self.mediaState.canSeek && self.mediaState.duration > 0) ? r.scrubberHit : r.jogHit)
            }
            if metaMarquee && (!wordAnim || self.mediaMarqueeTickCount % 2 == 0) {
                self.setNeedsDisplay(r.meta)
            }
            if ((lineMarquee || wordAnim) || lyricChanged) && r.lyrics.width > 0 {
                self.setNeedsDisplay(r.lyrics)
            }
        }
        tick.tolerance = wordAnim ? 0.002 : ((matrixAnim || metaMarquee || lineMarquee) ? 0.006 : (hasLyrics ? 0.03 : 0.08))
        RunLoop.main.add(tick, forMode: .common)
        mediaTickTimer = tick
    }

    private func mediaMetaNeedsMarquee() -> Bool {
        let r = mediaOverlayRects(for: bounds)
        let textW = mediaTextClipRect(metaRect: r.meta).width
        let titleW = measureTextWidth(mediaState.title, size: 10.5, weight: .semibold)
        let subW = measureTextWidth(mediaSubtitleText(), size: 8.5, weight: .medium)
        return titleW > textW || subW > textW
    }

    private func mediaLineLyricNeedsMarquee() -> Bool {
        guard hasActiveSyncedLyrics else { return false }
        let r = mediaOverlayRects(for: bounds)
        guard r.lyrics.width > 0,
              let active = currentLyrics?.activeLine(at: currentLyricElapsed()),
              !active.line.isWordSynced,
              !active.line.text.isEmpty else {
            return false
        }
        let lyricClipW = mediaLyricsTextClipRect(lyricsRect: r.lyrics).width
        return measureTextWidth(active.line.text, size: 10.5, weight: .semibold) > lyricClipW
    }

    private func mediaNeedsWordSyncAnimation() -> Bool {
        guard hasActiveSyncedLyrics,
              mediaState.isPlaying,
              let lyrics = currentLyrics,
              lyrics.isWordSynced,
              let active = lyrics.activeLine(at: currentLyricElapsed()),
              active.line.isWordSynced else {
            return false
        }
        return true
    }

    // MARK: - Multi-Touch Handling (Volume, Brightness, Keyboard Backlight, Media Swipe & Interactive Lyrics)
    override func touchesBegan(with event: NSEvent) {
        let active = Array(event.touches(matching: .touching, in: self))
        let count = active.count
        peakTouchCount = max(peakTouchCount, count)
        let now = ProcessInfo.processInfo.systemUptime

        // Any multi-finger touch cancels single-finger long press, morph transition & lyrics hold immediately
        if count >= 2 {
            cancelLongPress()
            cancelHUDTransition()
            lyricNudgeHoldWorkItem?.cancel()
            lyricNudgeHoldWorkItem = nil
            metaSwipeOffsetX = 0
            metaSwipeArmedDir = 0
            isNudgingLyricsSync = false
            lyricsSwipeHint = 0
        }

        if count == 1 {
            let pt = active[0].location(in: self)

            // If Volume, Display Brightness, or Keyboard Backlight slider HUD is already open:
            // tapping the right-hand % label immediately dismisses back to home layout;
            // touching anywhere else grabs the slider for 1-finger fine control!
            if case .volume(let displayedVol, _) = activeHUD {
                hudDismissTimer?.invalidate()
                let hadPendingSync = (sliderSyncWorkItem != nil || sliderEaseTimer != nil)
                cancelSliderSyncAndEase()
                let startVol = hadPendingSync ? displayedVol : AudioController.shared.getVolume()
                if sliderDismissRect(for: bounds).contains(pt) {
                    gestureMode = .sliderDismissTap(startX: pt.x, kind: .volume, initialValue: startVol)
                } else {
                    gestureMode = .volumeSlide(makeSliderState(touches: active, initialValue: startVol, now: now))
                }
                return
            }
            if case .brightness(let displayedBright) = activeHUD {
                hudDismissTimer?.invalidate()
                let hadPendingSync = (sliderSyncWorkItem != nil || sliderEaseTimer != nil)
                cancelSliderSyncAndEase()
                let startBright = hadPendingSync ? displayedBright : BrightnessController.shared.getDisplayBrightness()
                if sliderDismissRect(for: bounds).contains(pt) {
                    gestureMode = .sliderDismissTap(startX: pt.x, kind: .brightness, initialValue: startBright)
                } else {
                    gestureMode = .brightnessSlide(makeSliderState(touches: active, initialValue: startBright, now: now))
                }
                return
            }
            if case .keyboardBrightness(let displayedKB) = activeHUD {
                hudDismissTimer?.invalidate()
                let hadPendingSync = (sliderSyncWorkItem != nil || sliderEaseTimer != nil)
                cancelSliderSyncAndEase()
                let startKB = hadPendingSync ? displayedKB : BrightnessController.shared.getKeyboardBrightness()
                if sliderDismissRect(for: bounds).contains(pt) {
                    gestureMode = .sliderDismissTap(startX: pt.x, kind: .keyboardBrightness, initialValue: startKB)
                } else {
                    gestureMode = .keyboardBrightnessSlide(makeSliderState(touches: active, initialValue: startKB, now: now))
                }
                return
            }

            // If AirPods Control Inspector is open, route 1-finger touches directly to Listening Mode pills & Close
            if case .inspector(.airpods) = activeHUD {
                let layout = airPodsInspectorLayout(for: bounds)
                if layout.closeRect.contains(pt) {
                    airpodsClosePressed = true
                    gestureMode = .airpodsCloseTap
                    setNeedsDisplay(layout.closeRect)
                    return
                }
                if let hit = layout.modeButtons.first(where: { $0.rect.contains(pt) }) {
                    airpodsPressedMode = hit.mode
                    gestureMode = .airpodsModeTap(mode: hit.mode)
                    setNeedsDisplay(hit.rect)
                    return
                }
            }

            // If Thermal Inspector is open with opt-in Fan Control enabled, route taps on AUTO / MAX / CUSTOM pills
            if case .inspector(.thermal) = activeHUD, fanControlState.enabled, metrics.fanAvailable {
                let pills = thermalFanPillRects(in: bounds)
                if pills.auto.contains(pt) {
                    fanPressedPill = .auto
                    gestureMode = .thermalFanPillTap(button: .auto)
                    setNeedsDisplay(pills.auto)
                    return
                } else if pills.fullBlast.contains(pt) {
                    fanPressedPill = .fullBlast
                    gestureMode = .thermalFanPillTap(button: .fullBlast)
                    setNeedsDisplay(pills.fullBlast)
                    return
                } else if pills.custom.contains(pt) {
                    fanPressedPill = .custom
                    gestureMode = .thermalFanPillTap(button: .custom)
                    setNeedsDisplay(pills.custom)
                    return
                }
            }

            // If Custom Fan RPM Slider HUD is open, route ALL 1-finger touches cleanly (never fall through to Media long-press!)
            if case .fanSlider = activeHUD {
                let layout = fanSliderLayout(for: bounds)
                if layout.backRect.insetBy(dx: -3, dy: -3).contains(pt) {
                    fanSliderPressedButton = .back
                    gestureMode = .fanSliderButtonTap(button: .back)
                    setNeedsDisplay(layout.backRect)
                    return
                } else if layout.autoRect.insetBy(dx: -3, dy: -3).contains(pt) {
                    fanSliderPressedButton = .auto
                    gestureMode = .fanSliderButtonTap(button: .auto)
                    setNeedsDisplay(layout.autoRect)
                    return
                } else if layout.closeRect.insetBy(dx: -3, dy: -3).contains(pt) {
                    fanSliderPressedButton = .close
                    gestureMode = .fanSliderButtonTap(button: .close)
                    setNeedsDisplay(layout.closeRect)
                    return
                } else if layout.trackHitRect.contains(pt) {
                    fanSliderDragging = true
                    fanSliderHasMoved = false
                    fanSliderAnchorX = pt.x
                    fanSliderRecentSamples = [(now, pt.x)]
                    let rpm = fanRPM(forX: pt.x, trackRect: layout.trackRect)
                    fanSliderTargetRPM = rpm
                    fanSliderLastUserWriteTime = CFAbsoluteTimeGetCurrent()
                    gestureMode = .fanSliderDrag
                    // Apply direct tap immediately (not debounced!) so even a 15ms quick click works 100% of the time!
                    onSetFanCustomRPM?(rpm, false)
                    needsDisplay = true
                    return
                }
                return
            }

            // If Media Overlay is currently open, route 1-finger touches directly to Media controls / swipes / scrubber
            if case .media = activeHUD {
                let mRects = mediaOverlayRects(for: bounds)
                resetMediaAutoDismissIfNeeded()

                if mRects.playPause.contains(pt) {
                    mediaPressedButton = .playPause
                    gestureMode = .mediaButtonTap(button: .playPause)
                    setNeedsDisplay(mRects.playPause)
                    return
                } else if mRects.close.contains(pt) {
                    mediaPressedButton = .close
                    gestureMode = .mediaButtonTap(button: .close)
                    setNeedsDisplay(mRects.close)
                    return
                } else if mRects.meta.contains(pt) {
                    // Spotify-iOS style horizontal swipe on song metadata -> Next / Previous track!
                    metaSwipeOffsetX = 0
                    metaSwipeArmedDir = 0
                    gestureMode = .mediaMetaSwipe(startX: pt.x, currentDX: 0)
                    hudDismissTimer?.invalidate()
                    return
                } else if mRects.lyrics.width > 0 && mRects.lyrics.contains(pt) {
                    // Interactive Lyrics Pill: quick swipe = prev/next line; hold 0.40s + slide = live sync nudge!
                    let startOffset = currentLyricOffset()
                    isNudgingLyricsSync = false
                    lyricsSwipeHint = 0
                    gestureMode = .mediaLyricsInteract(startX: pt.x, startTime: now, isNudgeMode: false, startOffset: startOffset, currentDX: 0)
                    hudDismissTimer?.invalidate()
                    lyricNudgeHoldWorkItem?.cancel()
                    let holdWork = DispatchWorkItem { [weak self] in
                        guard let self = self else { return }
                        if case .mediaLyricsInteract(let sx, let st, let nudging, let so, let cdx) = self.gestureMode,
                           !nudging, abs(cdx) < 10.0, self.peakTouchCount == 1 {
                            self.isNudgingLyricsSync = true
                            self.lyricsSwipeHint = 0
                            self.gestureMode = .mediaLyricsInteract(startX: sx, startTime: st, isNudgeMode: true, startOffset: so, currentDX: cdx)
                            self.setNeedsDisplay(self.mediaOverlayRects(for: self.bounds).lyrics)
                        }
                    }
                    lyricNudgeHoldWorkItem = holdWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.40, execute: holdWork)
                    return
                } else if mediaState.canSeek && mediaState.duration > 0 {
                    if mRects.scrubberHit.contains(pt) {
                        isScrubbingMedia = true
                        scrubPreviewFraction = scrubFraction(forX: pt.x, trackRect: mRects.scrubberTrack)
                        gestureMode = .mediaScrubbing
                        hudDismissTimer?.invalidate()
                        needsDisplay = true
                        return
                    }
                } else {
                    // Universal scrub controls (-10s, Jog Scrubber, +10s)
                    if mRects.skipBack.contains(pt) {
                        mediaPressedButton = .skipBack
                        gestureMode = .mediaButtonTap(button: .skipBack)
                        needsDisplay = true
                        return
                    } else if mRects.skipFwd.contains(pt) {
                        mediaPressedButton = .skipFwd
                        gestureMode = .mediaButtonTap(button: .skipFwd)
                        needsDisplay = true
                        return
                    } else if mRects.jogHit.contains(pt) {
                        isScrubbingMedia = true
                        jogNormalizedOffset = 0
                        jogAccumulatedSec = 0
                        gestureMode = .mediaJogScrubbing(startX: pt.x, lastStep: 0)
                        hudDismissTimer?.invalidate()
                        needsDisplay = true
                        return
                    }
                }
            }

            gestureMode = .pendingTap(startPoint: pt, startTime: now)

            // Long-press anywhere (0.38s) -> Pause media & bring up Media Overlay
            // Uses DispatchWorkItem on main queue so it fires reliably even during Touch Bar event tracking!
            cancelLongPress()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if case .pendingTap(let startPt, _) = self.gestureMode, self.peakTouchCount == 1 {
                    self.gestureMode = .longPressConsumed
                    let pillW: CGFloat = 96.0
                    let ox = min(self.bounds.width - pillW, max(0, startPt.x - pillW / 2.0))
                    self.openMediaOverlay(
                        togglePlayback: true,
                        pinned: false,
                        originRect: NSRect(x: ox, y: 0, width: pillW, height: self.bounds.height),
                        animated: true
                    )
                }
            }
            longPressWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: work)
        } else if count == 2 {
            let avgX = averageX(active)
            // If already in any slider slide, smoothly re-anchor without resetting or jumping!
            switch gestureMode {
            case .keyboardBrightnessSlide(var st):
                reanchorSliderState(&st, touches: active, now: now)
                gestureMode = .keyboardBrightnessSlide(st)
                return
            case .brightnessSlide(var st):
                reanchorSliderState(&st, touches: active, now: now)
                gestureMode = .brightnessSlide(st)
                return
            case .volumeSlide(var st):
                reanchorSliderState(&st, touches: active, now: now)
                gestureMode = .volumeSlide(st)
                return
            default:
                break
            }
            let curVol = AudioController.shared.getVolume()
            gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: curVol)
        } else if count == 3 {
            let avgX = averageX(active)
            switch gestureMode {
            case .keyboardBrightnessSlide(var st):
                reanchorSliderState(&st, touches: active, now: now)
                gestureMode = .keyboardBrightnessSlide(st)
                return
            case .brightnessSlide(var st):
                reanchorSliderState(&st, touches: active, now: now)
                gestureMode = .brightnessSlide(st)
                return
            default:
                break
            }
            // Brief 55ms pending window so landing 4 fingers for Keyboard Backlight never bumps Display Brightness!
            let curBright = BrightnessController.shared.getDisplayBrightness()
            gestureMode = .threeFingerPending(startX: avgX, startTime: now, startBrightness: curBright)
        } else if count >= 4 {
            if case .keyboardBrightnessSlide(var st) = gestureMode {
                reanchorSliderState(&st, touches: active, now: now)
                gestureMode = .keyboardBrightnessSlide(st)
                return
            }
            enterKeyboardBrightnessSlide(touches: active, now: now)
        }
    }

    private func enterKeyboardBrightnessSlide(touches: [NSTouch], now: TimeInterval) {
        captureSliderReturnTargetIfNeeded()
        cancelSliderSyncAndEase()
        let curKB = BrightnessController.shared.getKeyboardBrightness()
        gestureMode = .keyboardBrightnessSlide(makeSliderState(touches: touches, initialValue: curKB, now: now, settle: true))
        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        activeHUD = .keyboardBrightness(value: curKB)
        needsDisplay = true
    }

    private func enterDisplayBrightnessPendingOrSlide(touches: [NSTouch], avgX: CGFloat, now: TimeInterval) {
        let curBright = BrightnessController.shared.getDisplayBrightness()
        gestureMode = .threeFingerPending(startX: avgX, startTime: now, startBrightness: curBright)
    }

    override func touchesMoved(with event: NSEvent) {
        let active = Array(event.touches(matching: .touching, in: self))
        let count = active.count
        peakTouchCount = max(peakTouchCount, count)
        guard count > 0 else { return }

        let now = ProcessInfo.processInfo.systemUptime

        if count >= 2 {
            cancelLongPress()
            lyricNudgeHoldWorkItem?.cancel()
            lyricNudgeHoldWorkItem = nil
            mediaPressedButton = nil
            isScrubbingMedia = false
            metaSwipeOffsetX = 0
            metaSwipeArmedDir = 0
            isNudgingLyricsSync = false
            lyricsSwipeHint = 0
        }

        let avgX = averageX(active)

        switch gestureMode {
        case .pendingTap(let startPt, _):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            } else if abs(avgX - startPt.x) > 22 {
                cancelLongPress()
                gestureMode = .idle
            }

        case .mediaScrubbing:
            if count == 1 {
                let mRects = mediaOverlayRects(for: bounds)
                scrubPreviewFraction = scrubFraction(forX: active[0].location(in: self).x, trackRect: mRects.scrubberTrack)
                needsDisplay = true
            }

        case .mediaJogScrubbing(let startX, let lastStep):
            if count == 1 {
                let mRects = mediaOverlayRects(for: bounds)
                let dx = active[0].location(in: self).x - startX
                let halfW = max(40, mRects.jogTrack.width / 2.0)
                jogNormalizedOffset = min(1.0, max(-1.0, dx / halfW))
                let curStep = Int(dx / 24.0) // Every 24pt = 5s scrub step
                let diff = curStep - lastStep
                if diff != 0 {
                    let deltaSec = Double(diff) * 5.0
                    jogAccumulatedSec += diff * 5
                    MediaController.shared.seekRelative(deltaSeconds: deltaSec)
                    gestureMode = .mediaJogScrubbing(startX: startX, lastStep: curStep)
                }
                needsDisplay = true
            }

        case .mediaMetaSwipe(let startX, _):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            } else {
                let dx = active[0].location(in: self).x - startX
                let sign: CGFloat = dx >= 0 ? 1 : -1
                metaSwipeOffsetX = sign * min(44.0, abs(dx) * 0.72)
                metaSwipeArmedDir = (dx <= -34.0) ? -1 : ((dx >= 34.0) ? 1 : 0)
                gestureMode = .mediaMetaSwipe(startX: startX, currentDX: dx)
                setNeedsDisplay(mediaOverlayRects(for: bounds).meta)
            }

        case .mediaLyricsInteract(let startX, let startTime, let isNudgeMode, let startOffset, _):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            } else {
                let dx = active[0].location(in: self).x - startX
                if isNudgeMode {
                    // Slide left/right in 0.1s steps (every 14pt = 0.1s), clamped to -5.0...+5.0s
                    let raw = startOffset + Double(dx / 14.0) * 0.1
                    let stepped = min(5.0, max(-5.0, (raw * 10.0).rounded() / 10.0))
                    if !currentLyricsKey.isEmpty {
                        lyricOffsetsByTrack[currentLyricsKey] = stepped
                    }
                    _ = syncActiveLyricIndex(elapsed: currentLyricElapsed(), animate: false)
                    gestureMode = .mediaLyricsInteract(startX: startX, startTime: startTime, isNudgeMode: true, startOffset: startOffset, currentDX: dx)
                    setNeedsDisplay(mediaOverlayRects(for: bounds).lyrics)
                } else {
                    if abs(dx) >= 10.0 {
                        lyricNudgeHoldWorkItem?.cancel()
                        lyricNudgeHoldWorkItem = nil
                    }
                    let nextHint = (dx <= -26.0) ? 1 : ((dx >= 26.0) ? -1 : 0)
                    let hintChanged = (nextHint != lyricsSwipeHint)
                    lyricsSwipeHint = nextHint
                    gestureMode = .mediaLyricsInteract(startX: startX, startTime: startTime, isNudgeMode: false, startOffset: startOffset, currentDX: dx)
                    if hintChanged {
                        setNeedsDisplay(mediaOverlayRects(for: bounds).lyrics)
                    }
                }
            }

        case .mediaButtonTap:
            if count >= 4 {
                mediaPressedButton = nil
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                mediaPressedButton = nil
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                mediaPressedButton = nil
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            }

        case .airpodsModeTap, .airpodsCloseTap:
            if count >= 4 {
                airpodsPressedMode = nil
                airpodsClosePressed = false
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                airpodsPressedMode = nil
                airpodsClosePressed = false
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                airpodsPressedMode = nil
                airpodsClosePressed = false
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            }

        case .thermalFanPillTap:
            if count >= 4 {
                fanPressedPill = nil
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                fanPressedPill = nil
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                fanPressedPill = nil
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            }

        case .fanSliderButtonTap:
            if count >= 4 {
                fanSliderPressedButton = nil
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                fanSliderPressedButton = nil
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                fanSliderPressedButton = nil
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            }

        case .fanSliderDrag:
            if count >= 4 {
                fanSliderDragging = false
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                fanSliderDragging = false
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                fanSliderDragging = false
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            } else {
                // 4.5pt deadband on initial touch so a quick finger tap (with minor pad roll) never shifts the tapped RPM!
                if !fanSliderHasMoved {
                    if abs(avgX - fanSliderAnchorX) < 4.5 {
                        return
                    }
                    fanSliderHasMoved = true
                }
                fanSliderRecentSamples.append((now, avgX))
                if fanSliderRecentSamples.count > 8 {
                    fanSliderRecentSamples.removeFirst(fanSliderRecentSamples.count - 8)
                }
                let layout = fanSliderLayout(for: bounds)
                let rpm = fanRPM(forX: avgX, trackRect: layout.trackRect)
                if abs(rpm - fanSliderTargetRPM) >= 1.0 {
                    fanSliderTargetRPM = rpm
                    fanSliderLastUserWriteTime = CFAbsoluteTimeGetCurrent()
                    onSetFanCustomRPM?(rpm, true)
                    needsDisplay = true
                }
            }

        case .longPressConsumed:
            break

        case .twoFingerPending(let startX, let startTime, let startVol):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else {
                // Slightly higher threshold during the first 55ms so landing 3 fingers for Brightness
                // never accidentally bumps Volume while finger 3 is still arriving.
                let threshold: CGFloat = (now - startTime) < 0.055 ? 9.0 : 4.5
                let initialDx = avgX - startX
                if abs(initialDx) > threshold {
                    cancelSliderSyncAndEase()
                    var st = makeSliderState(touches: active, initialValue: startVol, now: now)
                    applySliderDelta(initialDx, touchCount: count, kind: .volume, state: &st)
                    gestureMode = .volumeSlide(st)
                }
            }

        case .threeFingerPending(let startX, let startTime, let startBright):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else {
                // 55ms settle window so landing 4 fingers for Keyboard Backlight never bumps Display Brightness!
                let threshold: CGFloat = (now - startTime) < 0.055 ? 9.0 : 4.5
                let initialDx = avgX - startX
                if abs(initialDx) > threshold {
                    cancelSliderSyncAndEase()
                    var st = makeSliderState(touches: active, initialValue: startBright, now: now)
                    applySliderDelta(initialDx, touchCount: count, kind: .brightness, state: &st)
                    gestureMode = .brightnessSlide(st)
                }
            }

        case .volumeSlide(var st):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else {
                let rawDx = computeRobustDeltaX(touches: active, state: &st, now: now)
                if rawDx != 0 {
                    applySliderDelta(rawDx, touchCount: count, kind: .volume, state: &st)
                }
                gestureMode = .volumeSlide(st)
            }

        case .brightnessSlide(var st):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else {
                let rawDx = computeRobustDeltaX(touches: active, state: &st, now: now)
                if rawDx != 0 {
                    applySliderDelta(rawDx, touchCount: count, kind: .brightness, state: &st)
                }
                gestureMode = .brightnessSlide(st)
            }

        case .keyboardBrightnessSlide(var st):
            let rawDx = computeRobustDeltaX(touches: active, state: &st, now: now)
            if rawDx != 0 {
                applySliderDelta(rawDx, touchCount: count, kind: .keyboardBrightness, state: &st)
            }
            gestureMode = .keyboardBrightnessSlide(st)

        case .sliderDismissTap(let startX, let kind, let initialValue):
            if count >= 4 {
                enterKeyboardBrightnessSlide(touches: active, now: now)
            } else if count == 3 {
                enterDisplayBrightnessPendingOrSlide(touches: active, avgX: avgX, now: now)
            } else if count == 2 {
                let v = AudioController.shared.getVolume()
                gestureMode = .twoFingerPending(startX: avgX, startTime: now, startVolume: v)
            } else {
                let dx = avgX - startX
                if abs(dx) >= 6.0 {
                    var st = makeSliderState(touches: active, initialValue: initialValue, now: now)
                    applySliderDelta(dx, touchCount: count, kind: kind, state: &st)
                    switch kind {
                    case .volume: gestureMode = .volumeSlide(st)
                    case .brightness: gestureMode = .brightnessSlide(st)
                    case .keyboardBrightness: gestureMode = .keyboardBrightnessSlide(st)
                    }
                }
            }

        case .idle:
            break
        }
    }

    override func touchesEnded(with event: NSEvent) {
        let remaining = Array(event.touches(matching: .touching, in: self))
        let now = ProcessInfo.processInfo.systemUptime

        // If some fingers lifted while others remain (e.g., 4 -> 1, 3 -> 1, or 2 -> 1),
        // re-anchor touch identities immediately with a brief settle window so there is ZERO jump!
        if !remaining.isEmpty {
            switch gestureMode {
            case .keyboardBrightnessSlide(var st):
                reanchorSliderState(&st, touches: remaining, now: now)
                gestureMode = .keyboardBrightnessSlide(st)
            case .brightnessSlide(var st):
                reanchorSliderState(&st, touches: remaining, now: now)
                gestureMode = .brightnessSlide(st)
            case .volumeSlide(var st):
                reanchorSliderState(&st, touches: remaining, now: now)
                gestureMode = .volumeSlide(st)
            case .twoFingerPending(_, _, let startVol):
                // User started with 2 fingers and dropped to 1 finger -> open Volume panel for 1-finger fine control!
                if remaining.count == 1 {
                    captureSliderReturnTargetIfNeeded()
                    cancelSliderSyncAndEase()
                    let st = makeSliderState(touches: remaining, initialValue: startVol, now: now, settle: true)
                    gestureMode = .volumeSlide(st)
                    hudDismissTimer?.invalidate()
                    mediaTickTimer?.invalidate()
                    mediaTickTimer = nil
                    mediaTickInterval = 0
                    activeHUD = .volume(value: startVol, muted: AudioController.shared.isMuted())
                    needsDisplay = true
                }
            case .threeFingerPending(_, _, let startBright):
                if remaining.count <= 2 {
                    captureSliderReturnTargetIfNeeded()
                    cancelSliderSyncAndEase()
                    let st = makeSliderState(touches: remaining, initialValue: startBright, now: now, settle: true)
                    gestureMode = .brightnessSlide(st)
                    hudDismissTimer?.invalidate()
                    mediaTickTimer?.invalidate()
                    mediaTickTimer = nil
                    mediaTickInterval = 0
                    activeHUD = .brightness(value: startBright)
                    needsDisplay = true
                }
            default:
                break
            }
            return
        }

        cancelLongPress()
        lyricNudgeHoldWorkItem?.cancel()
        lyricNudgeHoldWorkItem = nil

        switch gestureMode {
        case .pendingTap(let startPt, let startTime):
            if peakTouchCount == 1 && (now - startTime) < 0.36 {
                handleSingleTap(at: startPt)
            }

        case .mediaButtonTap(let button):
            mediaPressedButton = nil
            handleMediaButton(button)
            needsDisplay = true

        case .airpodsCloseTap:
            airpodsClosePressed = false
            dismissActiveHUD(animated: true)

        case .airpodsModeTap(let mode):
            airpodsPressedMode = nil
            if let cur = airpodsControlSnapshot {
                // Optimistic instant highlight so Touch Bar feedback feels 0ms snappy
                airpodsControlSnapshot = AirPodsControlSnapshot(
                    deviceID: cur.deviceID,
                    currentMode: mode,
                    supportedModes: cur.supportedModes,
                    canSetMode: cur.canSetMode,
                    leftPlacement: cur.leftPlacement,
                    rightPlacement: cur.rightPlacement
                )
            }
            needsDisplay = true
            AudioController.shared.setAirPodsListeningMode(mode) { [weak self] confirmed in
                guard let self = self, case .inspector(.airpods) = self.activeHUD else { return }
                if let snap = confirmed {
                    self.airpodsControlSnapshot = snap
                    self.needsDisplay = true
                }
            }

        case .thermalFanPillTap(let button):
            fanPressedPill = nil
            switch button {
            case .auto:
                onSetFanAuto?()
                needsDisplay = true
            case .fullBlast:
                onSetFanFullBlast?()
                needsDisplay = true
            case .custom:
                openFanSliderHUD()
            }

        case .fanSliderButtonTap(let button):
            fanSliderPressedButton = nil
            switch button {
            case .back, .close:
                // Exiting Custom RPM slider always returns cleanly to the Expanded Thermals View!
                openInspector(.thermal, animated: false)
            case .auto:
                onSetFanAuto?()
                openInspector(.thermal, animated: false)
            }

        case .fanSliderDrag:
            fanSliderDragging = false
            // Capacitive Touch Bar lift-edge jitter guard: if the final <=30ms frame spiked >5.5pt sideways
            // right as the finger rolled off the glass, revert to the stable pre-lift position!
            if fanSliderHasMoved, let last = fanSliderRecentSamples.last {
                if let stable = fanSliderRecentSamples.last(where: { (now - $0.time) >= 0.032 && (now - $0.time) <= 0.12 }),
                   abs(last.x - stable.x) > 5.5,
                   (last.time - stable.time) < 0.055 {
                    let layout = fanSliderLayout(for: bounds)
                    fanSliderTargetRPM = fanRPM(forX: stable.x, trackRect: layout.trackRect)
                }
            }
            fanSliderRecentSamples.removeAll(keepingCapacity: true)
            fanSliderHasMoved = false
            fanSliderLastUserWriteTime = CFAbsoluteTimeGetCurrent()
            onSetFanCustomRPM?(fanSliderTargetRPM, false)
            needsDisplay = true

        case .mediaMetaSwipe(_, let currentDX):
            metaSwipeOffsetX = 0
            metaSwipeArmedDir = 0
            resetMediaAutoDismissIfNeeded()
            if currentDX <= -34.0 {
                // Swiped left on song name -> Next Track (Spotify iOS style!)
                MediaController.shared.nextTrack { [weak self] state in
                    guard let self = self else { return }
                    self.mediaOverlayStartTime = CFAbsoluteTimeGetCurrent()
                    self.applyExternalMediaState(state)
                }
            } else if currentDX >= 34.0 {
                // Swiped right on song name -> Previous Track!
                MediaController.shared.previousTrack { [weak self] state in
                    guard let self = self else { return }
                    self.mediaOverlayStartTime = CFAbsoluteTimeGetCurrent()
                    self.applyExternalMediaState(state)
                }
            }
            setNeedsDisplay(mediaOverlayRects(for: bounds).meta)

        case .mediaLyricsInteract(_, _, let isNudgeMode, _, let currentDX):
            isNudgingLyricsSync = false
            lyricsSwipeHint = 0
            resetMediaAutoDismissIfNeeded()
            if !isNudgeMode {
                if currentDX <= -26.0 {
                    jumpToAdjacentLyricLine(direction: 1)
                } else if currentDX >= 26.0 {
                    jumpToAdjacentLyricLine(direction: -1)
                }
            }
            setNeedsDisplay(mediaOverlayRects(for: bounds).lyrics)

        case .mediaScrubbing:
            isScrubbingMedia = false
            if mediaState.canSeek && mediaState.duration > 0 {
                let targetSec = Double(scrubPreviewFraction) * mediaState.duration
                mediaState.elapsed = targetSec
                mediaState.fetchedAt = Date()
                _ = syncActiveLyricIndex(elapsed: targetSec + currentLyricOffset(), animate: false)
                MediaController.shared.seek(to: targetSec) { [weak self] state in
                    self?.applyExternalMediaState(state)
                }
            }
            resetMediaAutoDismissIfNeeded()
            needsDisplay = true

        case .mediaJogScrubbing:
            isScrubbingMedia = false
            jogNormalizedOffset = 0
            jogAccumulatedSec = 0
            resetMediaAutoDismissIfNeeded()
            needsDisplay = true

        case .longPressConsumed:
            break

        case .twoFingerPending(_, let startTime, _):
            if peakTouchCount == 2 && (now - startTime) < 0.28 {
                captureSliderReturnTargetIfNeeded()
                let muted = AudioController.shared.toggleMute()
                let vol = AudioController.shared.getVolume()
                mediaTickTimer?.invalidate()
                mediaTickTimer = nil
                mediaTickInterval = 0
                cancelSliderSyncAndEase()
                activeHUD = .volume(value: vol, muted: muted)
                scheduleSliderDismiss(after: 1.0)
                needsDisplay = true
            }

        case .threeFingerPending:
            break

        case .volumeSlide:
            // Reconcile once with hardware after HID queue settles, and linger 3.0s for 1F fine tuning
            scheduleSliderHardwareSync(kind: .volume)
            scheduleSliderDismiss(after: 3.0)

        case .brightnessSlide:
            scheduleSliderHardwareSync(kind: .brightness)
            scheduleSliderDismiss(after: 3.0)

        case .keyboardBrightnessSlide:
            scheduleSliderHardwareSync(kind: .keyboardBrightness)
            scheduleSliderDismiss(after: 3.0)

        case .sliderDismissTap:
            dismissSliderHUD()

        case .idle:
            break
        }

        gestureMode = .idle
        peakTouchCount = 0
    }

    override func touchesCancelled(with event: NSEvent) {
        cancelLongPress()
        lyricNudgeHoldWorkItem?.cancel()
        lyricNudgeHoldWorkItem = nil
        mediaPressedButton = nil
        airpodsPressedMode = nil
        airpodsClosePressed = false
        fanPressedPill = nil
        fanSliderPressedButton = nil
        if fanSliderDragging {
            fanSliderDragging = false
            onSetFanCustomRPM?(fanSliderTargetRPM, false)
        }
        isScrubbingMedia = false
        metaSwipeOffsetX = 0
        metaSwipeArmedDir = 0
        isNudgingLyricsSync = false
        lyricsSwipeHint = 0
        if case .volumeSlide = gestureMode {
            scheduleSliderHardwareSync(kind: .volume)
            scheduleSliderDismiss(after: 3.0)
        }
        if case .brightnessSlide = gestureMode {
            scheduleSliderHardwareSync(kind: .brightness)
            scheduleSliderDismiss(after: 3.0)
        }
        if case .keyboardBrightnessSlide = gestureMode {
            scheduleSliderHardwareSync(kind: .keyboardBrightness)
            scheduleSliderDismiss(after: 3.0)
        }
        if case .sliderDismissTap = gestureMode {
            scheduleSliderDismiss(after: 3.0)
        }
        if case .mediaMetaSwipe = gestureMode {
            setNeedsDisplay(mediaOverlayRects(for: bounds).meta)
        }
        if case .mediaLyricsInteract = gestureMode {
            setNeedsDisplay(mediaOverlayRects(for: bounds).lyrics)
        }
        gestureMode = .idle
        peakTouchCount = 0
    }

    private func averageX(_ touches: [NSTouch]) -> CGFloat {
        guard !touches.isEmpty else { return 0 }
        let sum = touches.reduce(CGFloat(0)) { $0 + $1.location(in: self).x }
        return sum / CGFloat(touches.count)
    }

    private func touchKey(_ touch: NSTouch) -> AnyHashable {
        if let obj = touch.identity as? NSObject {
            return AnyHashable(obj)
        }
        return AnyHashable(ObjectIdentifier(touch.identity as AnyObject))
    }

    private func touchPositions(_ touches: [NSTouch]) -> [AnyHashable: CGFloat] {
        var map: [AnyHashable: CGFloat] = [:]
        map.reserveCapacity(touches.count)
        for t in touches {
            map[touchKey(t)] = t.location(in: self).x
        }
        return map
    }

    private func makeSliderState(touches: [NSTouch], initialValue: Float, now: TimeInterval, settle: Bool = false) -> SliderTrackState {
        SliderTrackState(
            touchXByID: touchPositions(touches),
            visualValue: max(0.0, min(1.0, initialValue)),
            stepCreditPx: 0,
            lastStepDir: 0,
            settleUntil: settle ? (now + 0.035) : 0,
            isAccessibilityTrusted: TBIsAccessibilityTrusted(false)
        )
    }

    private func reanchorSliderState(_ st: inout SliderTrackState, touches: [NSTouch], now: TimeInterval) {
        st.touchXByID = touchPositions(touches)
        st.stepCreditPx = 0
        st.settleUntil = now + 0.035
    }

    /// Computes a glitch-free per-frame horizontal delta across persistent touch identities.
    /// Eliminates finger-arrival/lift centroid jumps, rolling-finger spikes, and resting micro-jitter.
    private func computeRobustDeltaX(touches: [NSTouch], state st: inout SliderTrackState, now: TimeInterval) -> CGFloat {
        let prevCount = st.touchXByID.count
        var nextPositions: [AnyHashable: CGFloat] = [:]
        nextPositions.reserveCapacity(touches.count)
        var deltas: [CGFloat] = []
        deltas.reserveCapacity(touches.count)

        for t in touches {
            let key = touchKey(t)
            let x = t.location(in: self).x
            nextPositions[key] = x
            if let prevX = st.touchXByID[key] {
                let d = x - prevX
                // Reject impossible single-frame capacitive lift/edge glitches (> 48pt in one frame)
                if abs(d) <= 48.0 {
                    deltas.append(d)
                }
            }
        }
        st.touchXByID = nextPositions

        // Finger count changed -> absorb transition frame & settle briefly
        if touches.count != prevCount {
            st.stepCreditPx = 0
            st.settleUntil = now + 0.035
            return 0
        }

        if now < st.settleUntil || deltas.isEmpty {
            return 0
        }

        let rawDx: CGFloat
        if deltas.count == 1 {
            rawDx = deltas[0]
        } else if deltas.count == 2 {
            let d0 = deltas[0]
            let d1 = deltas[1]
            if d0 * d1 < 0 && abs(d0 - d1) > 2.5 {
                // Opposite-sign divergence happens when one finger rolls off while lifting -> ignore wobble
                return 0
            }
            let a0 = abs(d0), a1 = abs(d1)
            let hi = max(a0, a1), lo = min(a0, a1)
            if hi > 4.0 && hi > lo * 3.0 {
                // Single-finger roll outlier -> follow the steadier finger
                rawDx = (a0 <= a1) ? d0 : d1
            } else {
                rawDx = (d0 + d1) * 0.5
            }
        } else {
            // 3+ fingers: median completely ignores any single rolling/lifting finger!
            let sorted = deltas.sorted()
            rawDx = sorted[sorted.count / 2]
        }

        // Ignore sub-pixel capacitive shimmer when fingers are resting
        return abs(rawDx) < 0.25 ? 0 : rawDx
    }

    private func applySliderDelta(_ rawDx: CGFloat, touchCount: Int, kind: SliderKind, state st: inout SliderTrackState) {
        captureSliderReturnTargetIfNeeded()
        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        sliderEaseTimer?.invalidate()
        sliderEaseTimer = nil

        // Finer sensitivity with 1 finger (0.65x) vs quick glide with 2-4 fingers (1.0x)
        let scale: CGFloat = (touchCount == 1) ? 0.65 : 1.0
        let scaledDx = rawDx * scale

        // 5.5pt per 1/64th fine native HID step (~352pt full 0-100% sweep at 2F-4F; ~541pt at 1F)
        let stepPx: CGFloat = 5.5
        let fullSweepPx: CGFloat = stepPx * 64.0
        let reversalDeadband: CGFloat = 1.35

        // Continuous pixel-smooth visual tracking (eliminates chunky 28px stair-steps on the OLED bar!)
        let deltaFrac = Float(scaledDx / fullSweepPx)
        let prevVisual = st.visualValue
        st.visualValue = max(0.0, min(1.0, st.visualValue + deltaFrac))

        if st.isAccessibilityTrusted {
            st.stepCreditPx += scaledDx

            // Boundary clamping: prevent accumulating unbounded credit past 0% or 100%,
            // while still allowing final steps if hardware curve hasn't reached true 0% / 100% yet.
            if st.visualValue <= 0.001 && st.stepCreditPx <= -stepPx {
                let hwAtMin: Bool
                switch kind {
                case .volume:
                    hwAtMin = (AudioController.shared.getVolume() <= 0.002 || AudioController.shared.isMuted())
                case .brightness:
                    hwAtMin = (BrightnessController.shared.getDisplayBrightness() <= 0.002)
                case .keyboardBrightness:
                    hwAtMin = (BrightnessController.shared.getKeyboardBrightness() <= 0.002)
                }
                if hwAtMin {
                    st.stepCreditPx = 0
                }
            } else if st.visualValue >= 0.999 && st.stepCreditPx >= stepPx {
                let hwAtMax: Bool
                switch kind {
                case .volume:
                    hwAtMax = (AudioController.shared.getVolume() >= 0.998)
                case .brightness:
                    hwAtMax = (BrightnessController.shared.getDisplayBrightness() >= 0.998)
                case .keyboardBrightness:
                    hwAtMax = (BrightnessController.shared.getKeyboardBrightness() >= 0.998)
                }
                if hwAtMax {
                    st.stepCreditPx = 0
                }
            }

            // Hysteresis step emitter: requires 1.35x threshold on direction reversal to prevent +1/-1 chatter
            var stepsToEmit = 0
            let maxStepsPerFrame = 6

            while stepsToEmit < maxStepsPerFrame {
                let thresh = (st.lastStepDir < 0) ? (stepPx * reversalDeadband) : stepPx
                if st.stepCreditPx >= thresh {
                    st.stepCreditPx -= stepPx
                    st.lastStepDir = 1
                    stepsToEmit += 1
                } else {
                    break
                }
            }
            while stepsToEmit > -maxStepsPerFrame {
                let thresh = (st.lastStepDir > 0) ? (stepPx * reversalDeadband) : stepPx
                if st.stepCreditPx <= -thresh {
                    st.stepCreditPx += stepPx
                    st.lastStepDir = -1
                    stepsToEmit -= 1
                } else {
                    break
                }
            }

            if stepsToEmit != 0 {
                switch kind {
                case .volume:
                    AudioController.shared.nudgeVolumeFine(steps: stepsToEmit)
                case .brightness:
                    BrightnessController.shared.nudgeDisplayBrightnessFine(steps: stepsToEmit)
                case .keyboardBrightness:
                    BrightnessController.shared.nudgeKeyboardBrightnessFine(steps: stepsToEmit)
                }
            }

            switch kind {
            case .volume:
                activeHUD = .volume(value: st.visualValue, muted: st.visualValue <= 0.004)
            case .brightness:
                activeHUD = .brightness(value: st.visualValue)
            case .keyboardBrightness:
                activeHUD = .keyboardBrightness(value: st.visualValue)
            }
            if abs(st.visualValue - prevVisual) > 0.0004 || stepsToEmit != 0 {
                needsDisplay = true
            }

            // Debounced single hardware sync (only fires 160ms AFTER movement stops — never fights live drag!)
            scheduleSliderHardwareSync(kind: kind)
        } else {
            switch kind {
            case .volume:
                AudioController.shared.setVolume(st.visualValue, showOSD: true)
                activeHUD = .volume(value: st.visualValue, muted: AudioController.shared.isMuted())
            case .brightness:
                let target = BrightnessController.shared.setDisplayBrightness(st.visualValue, showOSD: true)
                st.visualValue = target
                activeHUD = .brightness(value: target)
            case .keyboardBrightness:
                let target = BrightnessController.shared.setKeyboardBrightness(st.visualValue, showOSD: true)
                st.visualValue = target
                activeHUD = .keyboardBrightness(value: target)
            }
            needsDisplay = true
        }
    }

    /// Reconciles the Touch Bar slider with the true hardware value ONCE after the user pauses or lifts,
    /// using a silky 90ms ease so tiny HID curve differences settle invisibly with zero snap-back.
    private func scheduleSliderHardwareSync(kind: SliderKind) {
        sliderSyncWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.sliderSyncWorkItem = nil

            let hwVal: Float
            let hwMuted: Bool
            let currentDisplayed: Float

            switch kind {
            case .volume:
                guard case .volume(let cur, _) = self.activeHUD else { return }
                currentDisplayed = cur
                hwVal = AudioController.shared.getVolume()
                hwMuted = AudioController.shared.isMuted()
                if case .volumeSlide(var st) = self.gestureMode {
                    st.visualValue = hwVal
                    st.stepCreditPx = 0
                    self.gestureMode = .volumeSlide(st)
                }
            case .brightness:
                guard case .brightness(let cur) = self.activeHUD else { return }
                currentDisplayed = cur
                hwVal = BrightnessController.shared.getDisplayBrightness()
                hwMuted = false
                if case .brightnessSlide(var st) = self.gestureMode {
                    st.visualValue = hwVal
                    st.stepCreditPx = 0
                    self.gestureMode = .brightnessSlide(st)
                }
            case .keyboardBrightness:
                guard case .keyboardBrightness(let cur) = self.activeHUD else { return }
                currentDisplayed = cur
                hwVal = BrightnessController.shared.getKeyboardBrightness()
                hwMuted = false
                if case .keyboardBrightnessSlide(var st) = self.gestureMode {
                    st.visualValue = hwVal
                    st.stepCreditPx = 0
                    self.gestureMode = .keyboardBrightnessSlide(st)
                }
            }

            if abs(hwVal - currentDisplayed) <= 0.008 || hwMuted {
                switch kind {
                case .volume:
                    self.activeHUD = .volume(value: hwVal, muted: hwMuted)
                case .brightness:
                    self.activeHUD = .brightness(value: hwVal)
                case .keyboardBrightness:
                    self.activeHUD = .keyboardBrightness(value: hwVal)
                }
                self.needsDisplay = true
                return
            }

            // Smooth 90ms ease (6 steps @ ~66Hz) to reconcile any tiny non-linear HID curve offset
            self.sliderEaseTimer?.invalidate()
            let totalSteps = 6
            var step = 0
            let startVal = currentDisplayed
            let timer = Timer(timeInterval: 0.015, repeats: true) { [weak self] t in
                guard let self = self else { t.invalidate(); return }
                step += 1
                let progress = min(1.0, Float(step) / Float(totalSteps))
                // Ease-out quadratic
                let eased = 1.0 - (1.0 - progress) * (1.0 - progress)
                let val = startVal + (hwVal - startVal) * eased

                switch kind {
                case .volume:
                    guard case .volume = self.activeHUD else { t.invalidate(); self.sliderEaseTimer = nil; return }
                    self.activeHUD = .volume(value: val, muted: hwMuted)
                case .brightness:
                    guard case .brightness = self.activeHUD else { t.invalidate(); self.sliderEaseTimer = nil; return }
                    self.activeHUD = .brightness(value: val)
                case .keyboardBrightness:
                    guard case .keyboardBrightness = self.activeHUD else { t.invalidate(); self.sliderEaseTimer = nil; return }
                    self.activeHUD = .keyboardBrightness(value: val)
                }
                self.needsDisplay = true

                if step >= totalSteps {
                    t.invalidate()
                    self.sliderEaseTimer = nil
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.sliderEaseTimer = timer
        }
        sliderSyncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    private func handleMediaButton(_ button: MediaButton) {
        switch button {
        case .close:
            dismissActiveHUD(animated: true)
        case .playPause:
            resetMediaAutoDismissIfNeeded()
            mediaState.isPlaying.toggle()
            mediaState.fetchedAt = Date()
            needsDisplay = true
            MediaController.shared.togglePlayPause { [weak self] state in
                self?.applyExternalMediaState(state)
            }
        case .skipBack:
            resetMediaAutoDismissIfNeeded()
            MediaController.shared.seekRelative(deltaSeconds: -10.0)
        case .skipFwd:
            resetMediaAutoDismissIfNeeded()
            MediaController.shared.seekRelative(deltaSeconds: 10.0)
        }
    }

    // MARK: - Expanded Live Panel Inspector (stays open until manually tapped/closed)
    private func openInspector(_ kind: InspectorKind, animated: Bool = true) {
        cancelLongPress()
        let wasHome: Bool = {
            if case .none = activeHUD { return true }
            return false
        }()
        let homeSnap: CGImage? = (animated && wasHome && isMascotAnimationAllowed && previewTimeOverride == nil)
            ? captureViewSnapshot(for: .none)
            : nil

        hudDismissTimer?.invalidate()
        hudDismissTimer = nil
        mediaTickTimer?.invalidate()
        mediaTickTimer = nil
        mediaTickInterval = 0
        lyricTransitionTimer?.invalidate()
        lyricTransitionTimer = nil
        previousLyricText = nil
        lyricTransitionStart = 0
        flashAnimTimer?.invalidate()
        flashAnimTimer = nil
        airpodsAnimTimer?.invalidate()
        airpodsAnimTimer = nil
        AudioController.shared.stopObservingAirPodsControl()
        if kind != .airpods && connectedAirPodsName == nil {
            airpodsSpriteSheet = nil
        }
        cancelSliderSyncAndEase()
        inspectorTickCount = 0
        stopNumericRollBurst()
        numericRoller.resetPrefix("inspector.")

        if kind == .airpods {
            if airpodsSpriteSheet == nil {
                airpodsSpriteSheet = Self.loadAirPodsSpriteSheet()
            }
            airpodsInspectorStartTime = CFAbsoluteTimeGetCurrent()
            airpodsPressedMode = nil
            airpodsClosePressed = false
            airpodsControlSnapshot = AudioController.shared.readAirPodsControlSnapshot()
            AudioController.shared.refreshConnectedAirPodsBatteryNow()
            AudioController.shared.startObservingAirPodsControl(deviceID: airpodsControlSnapshot?.deviceID) { [weak self] snap in
                guard let self = self, case .inspector(.airpods) = self.activeHUD else { return }
                if let snap = snap {
                    self.airpodsControlSnapshot = snap
                    self.needsDisplay = true
                }
            }
            startAirPodsInspectorAnimTimer()
        }

        activeHUD = .inspector(kind)
        configureMascotTimer()

        let (originRect, accent) = originAndAccent(for: kind)
        lastExpandedOriginRect = originRect
        lastExpandedAccent = accent

        if let homeSnap = homeSnap, let expSnap = captureViewSnapshot(for: .inspector(kind)) {
            startHUDMorphTransition(
                homeImage: homeSnap,
                expandedImage: expSnap,
                originRect: originRect,
                accent: accent,
                opening: true
            )
        } else {
            cancelHUDTransition()
            needsDisplay = true
        }

        if kind == .cpu {
            refreshTopProcesses(isCPU: true)
        } else if kind == .ram {
            refreshTopProcesses(isCPU: false)
        } else if kind == .thermal {
            fanPressedPill = nil
            onRefreshFanState?()
        } else if kind == .agent {
            onRefreshAgentStats?()
        }
    }

    private func openFanSliderHUD() {
        let minR = fanControlState.minRPM > 0 ? fanControlState.minRPM : max(1000.0, metrics.fanMinRPM)
        let maxR = fanControlState.maxRPM > minR ? fanControlState.maxRPM : max(minR + 500.0, metrics.fanMaxRPM)
        let initial: Double
        switch fanControlState.mode {
        case .custom(let rpm):
            initial = rpm
        case .fullBlast:
            initial = maxR
        case .auto:
            let cur = metrics.fanRPM > minR ? metrics.fanRPM : (minR + (maxR - minR) * 0.35)
            initial = round(cur / 50.0) * 50.0
        }
        fanSliderTargetRPM = max(minR, min(maxR, initial))
        fanSliderDragging = false
        fanSliderPressedButton = nil
        fanPressedPill = nil
        hudDismissTimer?.invalidate()
        cancelHUDTransition()
        numericRoller.resetPrefix("fanslider.")
        activeHUD = .fanSlider
        configureMascotTimer()
        startFanSliderAnimTimer()
        onRefreshFanState?()
        needsDisplay = true
    }

    private func startFanSliderAnimTimer() {
        fanSliderAnimTimer?.invalidate()
        guard isMascotAnimationAllowed, previewTimeOverride == nil else { return }
        fanAnimLastTime = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, case .fanSlider = self.activeHUD else {
                t.invalidate()
                self?.fanSliderAnimTimer = nil
                return
            }
            let now = CFAbsoluteTimeGetCurrent()
            let dt = min(0.05, max(0.001, now - self.fanAnimLastTime))
            self.fanAnimLastTime = now

            let minR = self.fanControlState.minRPM > 0 ? self.fanControlState.minRPM : max(1000.0, self.metrics.fanMinRPM)
            let maxR = self.fanControlState.maxRPM > minR ? self.fanControlState.maxRPM : max(minR + 500.0, self.metrics.fanMaxRPM)
            let span = max(1.0, maxR - minR)
            // Blend visual spin speed slightly toward target RPM while dragging so it responds instantaneously!
            let effRPM = self.fanSliderDragging ? self.fanSliderTargetRPM : max(self.metrics.fanRPM, self.fanSliderTargetRPM * 0.85)
            let speedFrac = max(0.0, min(1.0, (effRPM - minR) / span))

            // Smooth phase-integrated turbine rotation (0.75 rev/s at idle -> 4.6 rev/s at full blast)
            let revsPerSec = 0.75 + 3.85 * speedFrac
            self.fanSpinAngle = (self.fanSpinAngle - CGFloat(dt * revsPerSec * 2.0 * .pi))
                .truncatingRemainder(dividingBy: CGFloat(2.0 * .pi))
            // Smooth wind-tunnel slipstream velocity (calm breeze -> screaming jet stream!)
            self.fanFlowPhase += dt * (3.2 + 12.8 * speedFrac)

            let layout = self.fanSliderLayout(for: self.bounds)
            self.setNeedsDisplay(layout.iconRect.union(layout.trackHitRect))
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        fanSliderAnimTimer = timer
    }

    private func stopFanSliderAnimTimer() {
        fanSliderAnimTimer?.invalidate()
        fanSliderAnimTimer = nil
    }

    private func refreshTopProcesses(isCPU: Bool) {
        guard !isFetchingTopProcesses else { return }
        isFetchingTopProcesses = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if isCPU {
                let top = CPUSampler.fetchTopProcesses(limit: 3)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.isFetchingTopProcesses = false
                    self.topCPUProcesses = top
                    if case .inspector(.cpu) = self.activeHUD {
                        self.needsDisplay = true
                    }
                }
            } else {
                let top = MemorySampler.fetchTopRAMProcesses(limit: 3)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.isFetchingTopProcesses = false
                    self.topRAMProcesses = top
                    if case .inspector(.ram) = self.activeHUD {
                        self.needsDisplay = true
                    }
                }
            }
        }
    }

    // MARK: - Single Tap Panel Interactions
    private func handleSingleTap(at point: NSPoint) {
        // Keep Media Overlay active if user taps track info or lyrics area (close via X button)
        if case .media = activeHUD {
            resetMediaAutoDismissIfNeeded()
            return
        }
        // Dismiss any active toast, inspector, or flash if tapped
        if case .infoToast = activeHUD {
            dismissActiveHUD()
            return
        }
        if case .airpodsToast = activeHUD {
            beginEarlyAirPodsToastExit()
            return
        }
        if case .inspector(let kind) = activeHUD {
            // In Agent Inspector with 2+ running harnesses, tapping the left harness pill cycles harnesses!
            if kind == .agent, agentState.runningHarnesses.count > 1, point.x <= 92 {
                onCycleAgentHarness?()
                return
            }
            // In AirPods Inspector, tapping the left info/battery zone closes; avoid accidental closes on tiny gaps between mode pills
            if kind == .airpods {
                if point.x < 436 {
                    dismissActiveHUD(animated: true)
                }
                return
            }
            // In Thermal Inspector with Fan Controls enabled, avoid accidental close when tapping tiny gaps between AUTO/MAX/CUSTOM pills
            if kind == .thermal, fanControlState.enabled, metrics.fanAvailable {
                let pills = thermalFanPillRects(in: bounds)
                let closeRect = NSRect(x: bounds.width - 34, y: 0, width: 34, height: bounds.height)
                if closeRect.contains(point) || point.x < pills.groupMinX - 4.0 {
                    dismissActiveHUD(animated: true)
                }
                return
            }
            dismissActiveHUD(animated: true)
            return
        }
        if case .fanSlider = activeHUD {
            return
        }
        if case .agentFlash = activeHUD {
            dismissActiveHUD()
            return
        }
        if case .commandFlash = activeHUD {
            dismissActiveHUD()
            return
        }
        if case .micRequestFlash = activeHUD {
            let unmuteHit = micRequestFlashUnmuteRect(in: bounds).insetBy(dx: -5.0, dy: -3.0)
            if unmuteHit.contains(point) {
                onUnmuteMic?()
            }
            dismissActiveHUD()
            return
        }

        let rects = panelRects(for: bounds)
        if rects.cpu.contains(point) {
            openInspector(.cpu)
        } else if rects.ram.contains(point) {
            openInspector(.ram)
        } else if rects.thermal.contains(point) {
            if waitingAgentName != nil {
                clearWaitingAgent()
                onFocusTerminal?()
                return
            }
            if agentState.activeHarness != nil {
                let splitX = thermalSplitX(in: rects.thermal)
                if point.x >= splitX {
                    openInspector(.agent)
                    return
                }
            }
            openInspector(.thermal)
        } else if rects.power.contains(point) {
            openInspector(.power)
        } else if rects.network.contains(point) {
            if connectedAirPodsName != nil {
                let splitX = floor(rects.network.minX + rects.network.width * 0.70)
                if point.x >= splitX {
                    openInspector(.airpods)
                    return
                }
            }
            openInspector(.network)
        } else if rects.clock.contains(point) {
            openMediaOverlay(togglePlayback: false, pinned: true)
        } else if rects.mic.width > 0 && rects.mic.contains(point) {
            onToggleMicMute?()
        }
    }

    // MARK: - Panel Layout Geometry
    private struct PanelRects {
        let cpu: NSRect
        let ram: NSRect
        let thermal: NSRect
        let power: NSRect
        let network: NSRect
        let clock: NSRect
        let mic: NSRect
    }

    private func panelRects(for rect: NSRect) -> PanelRects {
        let totalW = rect.width
        let h = rect.height
        // Reserve a crisp 78pt eyes-free OS Mic Mute button on the far right ONLY while on a call (mic active)
        let micW: CGFloat = isMicInUse ? 78.0 : 0.0
        let w = max(1, totalW - micW)
        // Zero-allocation direct geometry (rebalanced weights: textless harness logo gives space to Network + AirPods!)
        let w0 = floor(w * 0.222)
        let w1 = floor(w * 0.158)
        let w2 = floor(w * 0.165)
        let w3 = floor(w * 0.162)
        let w4 = floor(w * 0.208)
        let x1 = w0
        let x2 = x1 + w1
        let x3 = x2 + w2
        let x4 = x3 + w3
        let x5 = x4 + w4
        let clockW = w - x5
        let micRect = micW > 0 ? NSRect(x: w, y: 0, width: micW, height: h) : .zero
        return PanelRects(
            cpu: NSRect(x: 0, y: 0, width: w0, height: h),
            ram: NSRect(x: x1, y: 0, width: w1, height: h),
            thermal: NSRect(x: x2, y: 0, width: w2, height: h),
            power: NSRect(x: x3, y: 0, width: w3, height: h),
            network: NSRect(x: x4, y: 0, width: w4, height: h),
            clock: NSRect(x: x5, y: 0, width: clockW, height: h),
            mic: micRect
        )
    }

    // MARK: - CoreGraphics OLED Rendering
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Pure OLED Black Background (clipped to dirtyRect for fast partial redraws)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(dirtyRect)

        // 60 FPS Hero-Morph Transition Overlay (Home Panel <-> Expanded Inspector / Media Overlay)
        if let tr = hudTransition {
            let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
            drawHUDMorphTransition(ctx: ctx, tr: tr, now: now)
            return
        }

        switch activeHUD {
        case .volume(let value, let muted):
            drawSliderHUD(
                ctx: ctx,
                iconName: muted || value <= 0.005 ? "speaker.slash.fill" : (value < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"),
                label: muted ? "MUTED" : "\(Int(round(value * 100)))%",
                rollerKey: "slider.volume",
                animateLabel: !muted,
                fraction: muted ? 0 : CGFloat(value),
                accent: muted ? NSColor.systemRed : NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.98, alpha: 1.0),
                dirtyRect: dirtyRect
            )
            return

        case .brightness(let value):
            drawSliderHUD(
                ctx: ctx,
                iconName: value < 0.4 ? "sun.min.fill" : "sun.max.fill",
                label: "\(Int(round(value * 100)))%",
                rollerKey: "slider.brightness",
                animateLabel: true,
                fraction: CGFloat(value),
                accent: NSColor(calibratedRed: 0.99, green: 0.80, blue: 0.26, alpha: 1.0),
                dirtyRect: dirtyRect
            )
            return

        case .keyboardBrightness(let value):
            drawSliderHUD(
                ctx: ctx,
                iconName: value < 0.4 ? "light.min" : "light.max",
                label: "\(Int(round(value * 100)))%",
                rollerKey: "slider.keyboard",
                animateLabel: true,
                fraction: CGFloat(value),
                accent: NSColor(calibratedRed: 0.82, green: 0.76, blue: 1.0, alpha: 1.0),
                dirtyRect: dirtyRect
            )
            return

        case .infoToast(let title, let detail, let accent):
            drawToastHUD(ctx: ctx, title: title, detail: detail, accent: accent)
            return

        case .airpodsToast(let name, let battery, let startTime, let duration):
            let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
            drawAirPodsBatteryToast(ctx: ctx, name: name, battery: battery, elapsed: now - startTime, duration: duration, dirtyRect: dirtyRect)
            return

        case .inspector(let kind):
            drawInspectorHUD(ctx: ctx, kind: kind, dirtyRect: dirtyRect)
            return

        case .fanSlider:
            drawFanSliderHUD(ctx: ctx, dirtyRect: dirtyRect)
            return

        case .media:
            drawMediaOverlay(ctx: ctx, dirtyRect: dirtyRect)
            return

        case .agentFlash(let agent, let startTime):
            drawAgentAmberFlash(ctx: ctx, agent: agent, elapsed: CFAbsoluteTimeGetCurrent() - startTime)
            return

        case .commandFlash(let ok, let command, let duration, let startTime):
            drawCommandCompletionFlash(ctx: ctx, ok: ok, command: command, duration: duration, elapsed: CFAbsoluteTimeGetCurrent() - startTime)
            return

        case .micRequestFlash(let appName, let startTime):
            let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
            drawMicRequestFlash(ctx: ctx, appName: appName, elapsed: now - startTime)
            return

        case .none:
            break
        }

        // Draw 6-Panel Info-Dense Cockpit (uses exact disjoint needsToDraw rects so rolling CPU + Clock skips RAM/Thermal/Network!)
        let rects = panelRects(for: bounds)

        if regionNeedsDraw(rects.cpu, dirtyRect: dirtyRect) {
            drawCPUPanel(ctx: ctx, rect: rects.cpu, dirtyRect: dirtyRect)
        }
        if regionNeedsDraw(rects.ram, dirtyRect: dirtyRect) {
            drawRAMPanel(ctx: ctx, rect: rects.ram, dirtyRect: dirtyRect)
        }
        if regionNeedsDraw(rects.thermal, dirtyRect: dirtyRect) {
            drawThermalPanel(ctx: ctx, rect: rects.thermal, dirtyRect: dirtyRect)
        }
        if regionNeedsDraw(rects.power, dirtyRect: dirtyRect) {
            drawPowerPanel(ctx: ctx, rect: rects.power, dirtyRect: dirtyRect)
        }
        if regionNeedsDraw(rects.network, dirtyRect: dirtyRect) {
            drawNetworkPanel(ctx: ctx, rect: rects.network, dirtyRect: dirtyRect)
        }
        if regionNeedsDraw(rects.clock, dirtyRect: dirtyRect) {
            drawClockPanel(ctx: ctx, rect: rects.clock)
        }
        if rects.mic.width > 0 && regionNeedsDraw(rects.mic, dirtyRect: dirtyRect) {
            drawMicMuteButton(ctx: ctx, rect: rects.mic)
        }

        // Draw any 1pt section divider whose strip intersects the dirty region so partial-rect
        // updates (e.g. 20 FPS waveform in Clock slot or 15 FPS Clawd mascot) never erase adjacent dividers!
        for divX in [rects.cpu.maxX, rects.ram.maxX, rects.thermal.maxX, rects.power.maxX, rects.network.maxX] {
            if regionNeedsDraw(NSRect(x: divX, y: 0, width: 1, height: bounds.height), dirtyRect: dirtyRect) {
                drawDivider(ctx: ctx, x: divX, height: bounds.height)
            }
        }
        if rects.mic.width > 0 && regionNeedsDraw(NSRect(x: rects.clock.maxX, y: 0, width: 1, height: bounds.height), dirtyRect: dirtyRect) {
            drawDivider(ctx: ctx, x: rects.clock.maxX, height: bounds.height)
        }
    }

    // MARK: - 60 FPS Hero-Morph Transition Renderer (Home Panel <-> Expanded View)
    private func drawHUDMorphTransition(ctx: CGContext, tr: HUDMorphTransition, now: CFAbsoluteTime) {
        let rawT = min(1.0, max(0.0, (now - tr.startTime) / max(0.05, tr.duration)))

        let expandFrac: CGFloat
        if tr.opening {
            // Snappy Apple spring-out deceleration for instant tactile lift
            expandFrac = CGFloat(1.0 - pow(1.0 - rawT, 3.6))
        } else {
            // Velvety ease-out with zero abrupt stop at landing
            let e = 1.0 - pow(1.0 - rawT, 3.0)
            expandFrac = CGFloat(1.0 - e)
        }

        // Smoothstep helper for buttery-clean opacity curves
        @inline(__always)
        func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> CGFloat {
            let t = min(1.0, max(0.0, (x - edge0) / max(0.0001, edge1 - edge0)))
            return CGFloat(t * t * (3.0 - 2.0 * t))
        }

        let ef = Double(expandFrac)

        // 1. Home Cockpit Backdrop: settles to exact 1.0 opacity & 1.0 scale BEFORE collapse finishes (zero pop!)
        let homeAlpha: CGFloat
        let homeScaleX: CGFloat
        if tr.opening {
            homeAlpha = 1.0 - smoothstep(0.0, 0.76, ef)
            homeScaleX = 1.0 - 0.032 * expandFrac
        } else {
            // Reaches full 100% opacity & native scale smoothly by the final 22% of collapse
            homeAlpha = 1.0 - smoothstep(0.22, 0.92, ef)
            homeScaleX = 1.0 - 0.024 * smoothstep(0.18, 1.0, ef)
        }

        if homeAlpha > 0.005 {
            let anchorX = tr.originRect.midX
            ctx.saveGState()
            ctx.setAlpha(homeAlpha)
            if abs(homeScaleX - 1.0) > 0.0005 {
                ctx.translateBy(x: anchorX, y: bounds.midY)
                ctx.scaleBy(x: homeScaleX, y: 1.0)
                ctx.translateBy(x: -anchorX, y: -bounds.midY)
            }
            ctx.interpolationQuality = .high
            ctx.draw(tr.homeImage, in: bounds)
            ctx.restoreGState()
        }

        // 2. Morphing Hero Pill expanding from / collapsing into originRect
        let curMinX = tr.originRect.minX * (1.0 - expandFrac)
        let curMaxX = tr.originRect.maxX + (bounds.width - tr.originRect.maxX) * expandFrac
        let pillRect = CGRect(x: curMinX, y: 0, width: max(12.0, curMaxX - curMinX), height: bounds.height)
        let cornerR: CGFloat = 6.5 * (1.0 - expandFrac)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

        // Key smoothness polish: fade the pill's black backdrop smoothly to 0 on the final leg of collapse
        // so the real home panel underneath is seamlessly revealed with 0% pixel pop on the last frame!
        let pillBgAlpha: CGFloat = tr.opening
            ? smoothstep(0.0, 0.26, ef)
            : smoothstep(0.02, 0.42, ef)

        if pillBgAlpha > 0.005 {
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(pillBgAlpha).cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Crossfading Expanded View clipped inside the morphing pill (fades out cleanly before pill gets tiny)
        let expAlpha: CGFloat = tr.opening
            ? smoothstep(0.08, 0.80, ef)
            : smoothstep(0.18, 0.88, ef)

        if expAlpha > 0.005 {
            let expScaleX: CGFloat = 0.95 + 0.05 * expandFrac
            let pivotX = pillRect.midX
            ctx.saveGState()
            ctx.addPath(pillPath)
            ctx.clip()
            ctx.setAlpha(expAlpha)
            ctx.translateBy(x: pivotX, y: bounds.midY)
            ctx.scaleBy(x: expScaleX, y: 1.0)
            ctx.translateBy(x: -pivotX, y: -bounds.midY)
            ctx.interpolationQuality = .high
            ctx.draw(tr.expandedImage, in: bounds)
            ctx.restoreGState()
        }

        // Subtle luminous accent rim pulse during mid-flight (fades cleanly to 0 before landing!)
        let rimEnv = smoothstep(0.05, 0.35, ef) * (1.0 - smoothstep(0.68, 0.98, ef))
        let rimAlpha = rimEnv * (tr.opening ? 0.58 : 0.42)
        if rimAlpha > 0.01 {
            let strokeRect = pillRect.insetBy(dx: 0.5, dy: 0.5)
            let strokePath = CGPath(roundedRect: strokeRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
            ctx.saveGState()
            ctx.setStrokeColor(tr.accent.withAlphaComponent(rimAlpha).cgColor)
            ctx.setLineWidth(1.0)
            ctx.addPath(strokePath)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    // MARK: - Divider
    private func drawDivider(ctx: CGContext, x: CGFloat, height: CGFloat) {
        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedWhite: 0.16, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: x, y: 4, width: 1, height: height - 8))
        ctx.restoreGState()
    }

    // MARK: - Panel 1: CPU Sparkline + 8 Per-Core P/E Bars
    private func drawCPUPanel(ctx: CGContext, rect: NSRect, dirtyRect: NSRect) {
        let padX: CGFloat = 7
        let innerW = rect.width - padX * 2

        let cpuColor: NSColor
        if metrics.cpuTotal >= 85 {
            cpuColor = NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.34, alpha: 1.0)
        } else if metrics.cpuTotal >= 55 {
            cpuColor = NSColor(calibratedRed: 0.99, green: 0.65, blue: 0.22, alpha: 1.0)
        } else {
            cpuColor = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.98, alpha: 1.0)
        }

        // Top-left: "CPU" + Rolling Percentage
        drawText("CPU", at: NSPoint(x: rect.minX + padX, y: 17), size: 9, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0))
        drawRollingNumeric(ctx: ctx, key: "home.cpu", text: String(format: "%2.0f%%", metrics.cpuTotal), anchorX: rect.minX + padX + 24, y: 16, alignment: .left, size: 11, weight: .bold, color: cpuColor)

        // Right-side per-core bars (8 cores on M2: 4 E-cores cyan, 4 P-cores orange/amber)
        let coreCount = max(1, metrics.coreLoads.count)
        let coreAreaW: CGFloat = min(56, CGFloat(coreCount) * 6.5)
        let coreStartX = rect.maxX - padX - coreAreaW
        let coreBounds = NSRect(x: coreStartX, y: 4, width: coreAreaW, height: 22)
        if regionNeedsDraw(coreBounds, dirtyRect: dirtyRect) {
            let barW: CGFloat = max(2.5, (coreAreaW - CGFloat(coreCount - 1) * 2.0) / CGFloat(coreCount))
            let maxBarH: CGFloat = 22

            for (idx, load) in metrics.coreLoads.enumerated() {
                let bx = coreStartX + CGFloat(idx) * (barW + 2.0)
                let frac = CGFloat(min(1.0, max(0.06, load / 100.0)))
                let isPCore = idx >= metrics.eCoreCount

                // Track
                ctx.setFillColor(NSColor(calibratedWhite: 0.13, alpha: 1.0).cgColor)
                ctx.fill(CGRect(x: bx, y: 4, width: barW, height: maxBarH))

                // Fill
                let barColor: NSColor
                if load >= 85 {
                    barColor = NSColor(calibratedRed: 1.0, green: 0.32, blue: 0.32, alpha: 1.0)
                } else if isPCore {
                    barColor = NSColor(calibratedRed: 0.99, green: 0.62, blue: 0.22, alpha: 1.0)
                } else {
                    barColor = NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.98, alpha: 1.0)
                }
                ctx.setFillColor(barColor.cgColor)
                ctx.fill(CGRect(x: bx, y: 4, width: barW, height: maxBarH * frac))
            }
        }

        // Bottom-left: 48-sample rolling area sparkline (skip during top-row numeric roll bursts)
        let sparkW = max(30, innerW - coreAreaW - 8)
        let sparkRect = CGRect(x: rect.minX + padX, y: 3, width: sparkW, height: 12)
        if regionNeedsDraw(sparkRect, dirtyRect: dirtyRect) {
            drawSparkline(ctx: ctx, values: metrics.cpuHistory, maxValue: 100.0, rect: sparkRect, strokeColor: cpuColor, fillAlpha: 0.26)
        }
    }

    // MARK: - Panel 2: Unified Memory & Swap
    private func drawRAMPanel(ctx: CGContext, rect: NSRect, dirtyRect: NSRect) {
        let padX: CGFloat = 7
        let innerW = rect.width - padX * 2

        drawText("RAM", at: NSPoint(x: rect.minX + padX, y: 17), size: 9, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0))

        let memStr = String(format: "%.1f/%.0fG", metrics.memUsedGB, metrics.memTotalGB)
        let usedRatio = metrics.memTotalGB > 0 ? (metrics.memUsedGB / metrics.memTotalGB) : 0
        let memColor = usedRatio > 0.85
            ? NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.34, alpha: 1.0)
            : (usedRatio > 0.70 ? NSColor(calibratedRed: 0.99, green: 0.74, blue: 0.24, alpha: 1.0) : NSColor.white)
        drawRollingNumeric(ctx: ctx, key: "home.ram", text: memStr, anchorX: rect.minX + padX + 25, y: 16, alignment: .left, size: 10.5, weight: .semibold, color: memColor)

        // Swap badge on top-right if actively swapping (>= 0.1 GB)
        if metrics.swapUsedGB >= 0.1 {
            let swText = String(format: "SW %.1f", metrics.swapUsedGB)
            let swColor = metrics.swapUsedGB >= 2.0
                ? NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.34, alpha: 1.0)
                : NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.20, alpha: 1.0)
            drawTextRight(swText, rightX: rect.maxX - padX, y: 17, size: 8.5, weight: .bold, color: swColor, mono: true)
        }

        // Segmented Memory Bar (Active / Wired / Compressed)
        let barRect = CGRect(x: rect.minX + padX, y: 5, width: innerW, height: 7)
        if regionNeedsDraw(barRect, dirtyRect: dirtyRect) {
            let clipPath = CGPath(roundedRect: barRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.saveGState()
            ctx.addPath(clipPath)
            ctx.clip()

            ctx.setFillColor(NSColor(calibratedWhite: 0.14, alpha: 1.0).cgColor)
            ctx.fill(barRect)

            var sx = barRect.minX
            let segs: [(CGFloat, NSColor)] = [
                (CGFloat(metrics.memActiveFrac), NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0)),
                (CGFloat(metrics.memWiredFrac), NSColor(calibratedRed: 0.36, green: 0.62, blue: 0.98, alpha: 1.0)),
                (CGFloat(metrics.memCompressedFrac), NSColor(calibratedRed: 0.98, green: 0.73, blue: 0.22, alpha: 1.0))
            ]
            for (frac, color) in segs {
                let sw = max(0, barRect.width * frac)
                if sw > 0.5 {
                    ctx.setFillColor(color.cgColor)
                    ctx.fill(CGRect(x: sx, y: barRect.minY, width: sw, height: barRect.height))
                    sx += sw
                }
            }
            ctx.restoreGState()
        }
    }

    // MARK: - Panel 3: M2 Thermal & Fan RPM (Splits 50/50 with Active Harness Logo/Mascot, or Amber Waiting Banner)
    private func drawThermalPanel(ctx: CGContext, rect: NSRect, dirtyRect: NSRect) {
        if let agent = waitingAgentName {
            let pillRect = rect.insetBy(dx: 4, dy: 2.5)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            let amber = NSColor(calibratedRed: 0.99, green: 0.66, blue: 0.14, alpha: 1.0)

            ctx.saveGState()
            ctx.setFillColor(amber.withAlphaComponent(0.24).cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.setStrokeColor(amber.withAlphaComponent(0.90).cgColor)
            ctx.setLineWidth(1.1)
            ctx.addPath(pillPath)
            ctx.strokePath()
            ctx.restoreGState()

            drawTextCentered("✦ \(agent.uppercased()) WAITING", centerX: rect.midX, y: 14.5, size: 9.5, weight: .bold, color: NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.42, alpha: 1.0))
            drawTextCentered("YOUR TURN · OPEN TERMINAL", centerX: rect.midX, y: 4.0, size: 7.2, weight: .semibold, color: amber.withAlphaComponent(0.85))
            return
        }

        let temp = metrics.socTempC
        let tempColor = tempColor(for: temp)
        let tempStr = temp > 0 ? String(format: "%.0f°C", temp) : "--°C"
        let tempFrac = temp > 0 ? CGFloat(min(1.0, max(0.0, (temp - 30.0) / 70.0))) : 0
        let fanFrac = (metrics.fanAvailable && metrics.fanMaxRPM > 0) ? CGFloat(min(1.0, max(0.0, metrics.fanRPM / metrics.fanMaxRPM))) : 0

        let fanColor: NSColor
        if !metrics.fanAvailable {
            fanColor = NSColor(calibratedWhite: 0.40, alpha: 1.0)
        } else if metrics.fanRPM < 100 {
            fanColor = NSColor(calibratedWhite: 0.45, alpha: 1.0)
        } else if metrics.fanRPM > 4000 {
            fanColor = NSColor(calibratedRed: 0.99, green: 0.62, blue: 0.24, alpha: 1.0)
        } else {
            fanColor = NSColor(calibratedWhite: 0.80, alpha: 1.0)
        }

        // Split with compact icon-only logo slot ONLY when an interactive agentic CLI harness (agy, claude, codex) is active!
        if let harness = agentState.activeHarness {
            let splitX = thermalSplitX(in: rect)
            let leftRect = NSRect(x: rect.minX, y: rect.minY, width: splitX - rect.minX, height: rect.height)
            let mascotRect = NSRect(x: splitX + 1, y: rect.minY, width: max(20, rect.maxX - splitX - 1), height: rect.height)

            // Left Half: Compact M2 Temp + Fan RPM + Dual Micro-Bars (skip if only right mascot slot is dirty!)
            if regionNeedsDraw(leftRect, dirtyRect: dirtyRect) {
                let padX: CGFloat = 6.0
                let innerW = max(24, leftRect.width - padX * 2)
                drawRollingNumeric(ctx: ctx, key: "home.temp", text: tempStr, anchorX: leftRect.minX + padX, y: 16.0, alignment: .left, size: 10.5, weight: .bold, color: tempColor)

                let compactFan: String
                if !metrics.fanAvailable {
                    compactFan = "--"
                } else if metrics.fanRPM < 100 {
                    compactFan = "0rpm"
                } else {
                    compactFan = String(format: "%.1fk", metrics.fanRPM / 1000.0)
                }
                drawTextRight(compactFan, rightX: leftRect.maxX - padX, y: 16.5, size: 8.5, weight: .medium, color: fanColor, mono: true)

                let barsArea = NSRect(x: leftRect.minX + padX, y: 3.5, width: innerW, height: 9.0)
                if regionNeedsDraw(barsArea, dirtyRect: dirtyRect) {
                    drawRoundedBar(ctx: ctx, rect: CGRect(x: leftRect.minX + padX, y: 8.5, width: innerW, height: 3.5), fraction: tempFrac, fillColor: tempColor)
                    drawRoundedBar(ctx: ctx, rect: CGRect(x: leftRect.minX + padX, y: 3.5, width: innerW, height: 3.0), fraction: fanFrac, fillColor: NSColor(calibratedRed: 0.56, green: 0.66, blue: 0.98, alpha: 0.9))
                }
            }

            if regionNeedsDraw(NSRect(x: splitX, y: rect.minY, width: 1, height: rect.height), dirtyRect: dirtyRect) {
                drawDivider(ctx: ctx, x: splitX, height: rect.height)
            }

            // Right Half: Official Static Logo (AGY / Codex) or Animated Clawd Mascot (Claude Code)
            if regionNeedsDraw(mascotRect, dirtyRect: dirtyRect) {
                let actState = agentState.activeStats?.activityState ?? .idle
                let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
                AgentMascotRenderer.drawMascot(ctx: ctx, in: mascotRect, harness: harness, state: actState, time: now)
            }
            return
        }

        let padX: CGFloat = 7
        let innerW = rect.width - padX * 2

        drawText("M2", at: NSPoint(x: rect.minX + padX, y: 17), size: 9, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0))
        drawRollingNumeric(ctx: ctx, key: "home.temp", text: tempStr, anchorX: rect.minX + padX + 20, y: 16, alignment: .left, size: 11, weight: .bold, color: tempColor)

        let fanStr: String
        if metrics.fanAvailable {
            fanStr = metrics.fanRPM < 100 ? "0 rpm" : String(format: "%.0frpm", metrics.fanRPM)
        } else {
            fanStr = "FAN --"
        }
        drawTextRight(fanStr, rightX: rect.maxX - padX, y: 16.5, size: 9.5, weight: .medium, color: fanColor, mono: true)

        // Dual micro-bars: Top = Temp (30..100C), Bottom = Fan RPM %
        let barsArea = NSRect(x: rect.minX + padX, y: 3.5, width: innerW, height: 9.0)
        if regionNeedsDraw(barsArea, dirtyRect: dirtyRect) {
            drawRoundedBar(ctx: ctx, rect: CGRect(x: rect.minX + padX, y: 8.5, width: innerW, height: 3.5), fraction: tempFrac, fillColor: tempColor)
            drawRoundedBar(ctx: ctx, rect: CGRect(x: rect.minX + padX, y: 3.5, width: innerW, height: 3.0), fraction: fanFrac, fillColor: NSColor(calibratedRed: 0.56, green: 0.66, blue: 0.98, alpha: 0.9))
        }
    }

    // MARK: - Panel 4: Live System Draw + Charger Power In + Battery (Always Full Width)
    private func drawPowerPanel(ctx: CGContext, rect: NSRect, dirtyRect: NSRect) {
        let padX: CGFloat = 7
        let sysWatts = metrics.powerWatts
        let inWatts = metrics.chargerInWatts

        let sysColor: NSColor
        if sysWatts >= 20.0 {
            sysColor = NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.34, alpha: 1.0)
        } else if sysWatts >= 12.0 {
            sysColor = NSColor(calibratedRed: 0.99, green: 0.68, blue: 0.24, alpha: 1.0)
        } else {
            sysColor = NSColor(calibratedRed: 0.28, green: 0.84, blue: 0.98, alpha: 1.0)
        }

        let inColor: NSColor
        if !metrics.isPluggedIn {
            inColor = NSColor(calibratedWhite: 0.40, alpha: 1.0)
        } else if metrics.isCharging || inWatts > sysWatts + 1.0 {
            inColor = NSColor(calibratedRed: 0.24, green: 0.90, blue: 0.54, alpha: 1.0)
        } else {
            inColor = NSColor(calibratedRed: 0.98, green: 0.82, blue: 0.25, alpha: 1.0)
        }

        let battColor: NSColor
        if metrics.batteryPercent <= 15 && !metrics.isPluggedIn {
            battColor = NSColor(calibratedRed: 1.0, green: 0.32, blue: 0.32, alpha: 1.0)
        } else if metrics.isCharging {
            battColor = NSColor(calibratedRed: 0.24, green: 0.90, blue: 0.54, alpha: 1.0)
        } else {
            battColor = NSColor(calibratedWhite: 0.86, alpha: 1.0)
        }

        // Row 1: System Draw (SYS 14.4W) + Battery %
        let row1Rect = NSRect(x: rect.minX, y: 15, width: rect.width, height: 15)
        if regionNeedsDraw(row1Rect, dirtyRect: dirtyRect) {
            drawText("SYS", at: NSPoint(x: rect.minX + padX, y: 17), size: 8.5, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0))
            drawRollingNumeric(ctx: ctx, key: "home.power.sys", text: String(format: "%.1fW", sysWatts), anchorX: rect.minX + padX + 24, y: 16, alignment: .left, size: 10, weight: .bold, color: sysColor)
            drawRollingNumeric(ctx: ctx, key: "home.power.batt", text: "\(metrics.batteryPercent)%", anchorX: rect.maxX - padX, y: 16, alignment: .right, size: 9.5, weight: .semibold, color: battColor)
        }

        // Row 2: Charger Power In (⚡IN 38.2W) + Compact Battery Bar
        let row2Rect = NSRect(x: rect.minX, y: 0, width: rect.width, height: 15)
        if regionNeedsDraw(row2Rect, dirtyRect: dirtyRect) {
            let inTag = metrics.isPluggedIn ? "⚡IN" : "IN"
            drawText(inTag, at: NSPoint(x: rect.minX + padX, y: 4.5), size: 8.5, weight: .semibold, color: metrics.isPluggedIn ? inColor.withAlphaComponent(0.85) : NSColor(calibratedWhite: 0.42, alpha: 1.0))
            drawRollingNumeric(ctx: ctx, key: "home.power.in", text: String(format: "%.1fW", inWatts), anchorX: rect.minX + padX + 24, y: 3.5, alignment: .left, size: 10, weight: .bold, color: inColor)

            // Right-aligned mini battery bar (or time remaining on battery)
            let barStart = rect.minX + padX + 68
            let barAvailW = max(18, (rect.maxX - padX) - barStart)
            if !metrics.isPluggedIn, let mins = metrics.minutesRemaining {
                let rem = String(format: "%dh%02d", mins / 60, mins % 60)
                drawTextRight(rem, rightX: rect.maxX - padX, y: 4.0, size: 8.5, weight: .semibold, color: NSColor(calibratedWhite: 0.55, alpha: 1.0), mono: true)
            } else {
                let battFrac = CGFloat(metrics.batteryPercent) / 100.0
                drawRoundedBar(ctx: ctx, rect: CGRect(x: barStart, y: 6.0, width: barAvailW, height: 5.5), fraction: battFrac, fillColor: battColor)
            }
        }
    }

    // MARK: - Panel 5: Network Sparkline + Tailscale/VPN/Proxy Dots (Splits 70/30 with AirPods Battery when connected)
    private func drawNetworkPanel(ctx: CGContext, rect: NSRect, dirtyRect: NSRect) {
        let isSplitForAirPods = (connectedAirPodsName != nil)
        let splitX = isSplitForAirPods ? floor(rect.minX + rect.width * 0.70) : rect.maxX
        let netRect = NSRect(x: rect.minX, y: rect.minY, width: splitX - rect.minX, height: rect.height)

        if regionNeedsDraw(netRect, dirtyRect: dirtyRect) {
            let padX: CGFloat = isSplitForAirPods ? 5.5 : 7.0
            let innerW = max(24.0, netRect.width - padX * 2)

            let downColor = NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0)
            let upColor = NSColor(calibratedRed: 0.68, green: 0.54, blue: 0.99, alpha: 1.0)

            let downStr = "↓" + formatSpeedCompact(metrics.netDownBps)
            let upStr = "↑" + formatSpeedCompact(metrics.netUpBps)

            let speedFontSize: CGFloat = isSplitForAirPods ? 8.6 : 9.0
            drawText(downStr, at: NSPoint(x: netRect.minX + padX, y: 16.5), size: speedFontSize, weight: .semibold, color: downColor, mono: true)
            drawText(upStr, at: NSPoint(x: netRect.minX + padX + (isSplitForAirPods ? 50.0 : 57.0), y: 16.5), size: speedFontSize, weight: .semibold, color: upColor, mono: true)

            // Status indicator dots on top-right (only bright when active)
            var dotX = netRect.maxX - padX
            let minPillX = netRect.minX + padX + (isSplitForAirPods ? 94.0 : 108.0)
            let indicators: [(Bool, String, NSColor)] = [
                (metrics.proxyActive, "P", NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.20, alpha: 1.0)),
                (metrics.vpnActive, "V", NSColor(calibratedRed: 0.24, green: 0.88, blue: 0.54, alpha: 1.0)),
                (metrics.tailscaleActive, "T", NSColor(calibratedRed: 0.24, green: 0.78, blue: 0.98, alpha: 1.0))
            ]
            let pillW: CGFloat = isSplitForAirPods ? 10.5 : 13.0
            let pillStep: CGFloat = isSplitForAirPods ? 12.5 : 16.0
            for (active, tag, color) in indicators where active {
                if dotX - pillW < minPillX { break }
                let pillRect = CGRect(x: dotX - pillW, y: 17, width: pillW, height: 10)
                let path = CGPath(roundedRect: pillRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.saveGState()
                ctx.setFillColor(color.withAlphaComponent(0.22).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(0.75)
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()
                drawTextCentered(tag, centerX: pillRect.midX, y: 16.8, size: isSplitForAirPods ? 6.8 : 7.5, weight: .bold, color: color)
                dotX -= pillStep
            }

            // Dynamic auto-scaled dual sparkline
            let peakVal = max(
                128 * 1024.0, // 128 KB/s floor so idle noise stays flat
                max(metrics.netDownHistory.max() ?? 0, metrics.netUpHistory.max() ?? 0)
            )
            let sparkRect = CGRect(x: netRect.minX + padX, y: 3, width: innerW, height: 11)
            drawSparkline(ctx: ctx, values: metrics.netDownHistory, maxValue: peakVal, rect: sparkRect, strokeColor: downColor, fillAlpha: 0.22)
            drawSparkline(ctx: ctx, values: metrics.netUpHistory, maxValue: peakVal, rect: sparkRect, strokeColor: upColor, fillAlpha: 0.14)
        }

        // Right 30%: Compact AirPods Battery Readout with 60 FPS rotating buds + case icons
        if isSplitForAirPods {
            let divRect = NSRect(x: splitX, y: rect.minY, width: 1, height: rect.height)
            if regionNeedsDraw(divRect, dirtyRect: dirtyRect) {
                drawDivider(ctx: ctx, x: splitX, height: rect.height)
            }
            let apRect = NSRect(x: splitX + 1, y: rect.minY, width: max(20, rect.maxX - splitX - 1), height: rect.height)
            if regionNeedsDraw(apRect, dirtyRect: dirtyRect) {
                drawCompactAirPodsSlot(ctx: ctx, rect: apRect, dirtyRect: dirtyRect)
            }
        }
    }

    // Tiny (~2 KB each) photorealistic AirPods Pro 2 buds & MagSafe Case crops extracted once from Frame 0
    private static var cachedAirPodsHomeIcons: (buds: CGImage?, caseImg: CGImage?)? = nil

    private static func airPodsHomeIcons(existingSheet: CGImage? = nil) -> (buds: CGImage?, caseImg: CGImage?) {
        if let hit = cachedAirPodsHomeIcons { return hit }
        guard let sheet = existingSheet ?? loadAirPodsSpriteSheet(),
              let frame0 = sheet.cropping(to: CGRect(x: 0, y: 0, width: airpodsFrameW, height: airpodsFrameH)) else {
            cachedAirPodsHomeIcons = (nil, nil)
            return (nil, nil)
        }
        // Frame 0 (112x56) has L+R AirPods Pro 2 buds in left half (x: 0..48) and MagSafe Case in right half (x: 52..112)
        let buds = extractTrimmedMiniIcon(from: frame0, region: CGRect(x: 0, y: 0, width: 48, height: 56))
        let caseImg = extractTrimmedMiniIcon(from: frame0, region: CGRect(x: 52, y: 0, width: 60, height: 56))
        cachedAirPodsHomeIcons = (buds, caseImg)
        return (buds, caseImg)
    }

    private static func extractTrimmedMiniIcon(from image: CGImage, region: CGRect) -> CGImage? {
        guard let sub = image.cropping(to: region) else { return nil }
        let w = sub.width
        let h = sub.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: rgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: w, height: h))

        var minX = w, maxX = 0, minY = h, maxY = 0
        for y in 0..<h {
            for x in 0..<w {
                if pixels[(y * w + x) * 4 + 3] > 20 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let trimW = maxX - minX + 1
        let trimH = maxY - minY + 1
        // Copy cropped region into a tiny standalone CGImage so the big sprite sheet can be freed immediately!
        guard let outCtx = CGContext(
            data: nil,
            width: trimW,
            height: trimH,
            bitsPerComponent: 8,
            bytesPerRow: trimW * 4,
            space: rgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cropped = sub.cropping(to: CGRect(x: minX, y: minY, width: trimW, height: trimH)) else {
            return nil
        }
        outCtx.draw(cropped, in: CGRect(x: 0, y: 0, width: trimW, height: trimH))
        return outCtx.makeImage()
    }

    private func drawCompactAirPodsSlot(ctx: CGContext, rect: NSRect, dirtyRect: NSRect) {
        let padX: CGFloat = 5.0
        let bat = connectedAirPodsBattery
        let leftPct = bat?.left.map { parsePercentInt($0) }
        let rightPct = bat?.right.map { parsePercentInt($0) }
        let mainPct = bat?.main.map { parsePercentInt($0) }
        let casePct = bat?.caseLevel.map { parsePercentInt($0) }

        // Buds percentage: display the lower of L/R so you never get surprised by a draining bud
        let budsPct: Int?
        if let l = leftPct, let r = rightPct {
            budsPct = min(l, r)
        } else {
            budsPct = leftPct ?? rightPct ?? mainPct
        }

        func batteryTint(_ pct: Int?) -> NSColor {
            guard let p = pct else { return NSColor(calibratedWhite: 0.65, alpha: 1.0) }
            if p < 18 { return NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.32, alpha: 1.0) }
            if p < 36 { return NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0) }
            return NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: 1.0)
        }

        let budsCharging = bat?.isAnyBudCharging ?? false
        let caseCharging = bat?.isCaseCharging ?? false
        let chargingGreen = NSColor(calibratedRed: 0.24, green: 0.94, blue: 0.56, alpha: 1.0)
        let budsColor = budsCharging ? chargingGreen : batteryTint(budsPct)
        let budsText = budsPct.map { "\($0)%" } ?? "--"
        let iconColW: CGFloat = 13.8
        let useGPUBudsLayer = (previewTimeOverride == nil && !homeAirPodsBudsLayer.isHidden)
        let useGPUCaseLayer = (previewTimeOverride == nil && !homeAirPodsCaseLayer.isHidden)

        let budsIconZone = NSRect(x: rect.minX + padX - 1.0, y: 15.0, width: iconColW + 2.0, height: 13.5)
        let budsTextZone = NSRect(x: rect.minX + padX + iconColW + 1.0, y: 15.0, width: max(1, rect.width - padX - iconColW - 1.0), height: 14.0)

        // Row 1: Mini AirPods Pro 2 buds (drawn via GPU CAKeyframeAnimation sublayer live, or static Frame 0 in snapshots) + Buds %
        if !useGPUBudsLayer && regionNeedsDraw(budsIconZone, dirtyRect: dirtyRect) {
            if let img = Self.airPodsHomeIcons(existingSheet: airpodsSpriteSheet).buds {
                let maxW: CGFloat = 12.4
                let maxH: CGFloat = 8.6
                let aspect = CGFloat(img.width) / max(1, CGFloat(img.height))
                let drawH = min(maxH, maxW / aspect)
                let drawW = drawH * aspect
                let ix = rect.minX + padX + (iconColW - drawW) / 2.0
                let iy = 16.2 + (10.5 - drawH) / 2.0
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.draw(img, in: CGRect(x: ix, y: iy, width: drawW, height: drawH))
                ctx.restoreGState()
            } else if let icon = cachedTintedSymbol("airpodspro", pointSize: 9.0, color: NSColor(calibratedRed: 0.32, green: 0.84, blue: 0.99, alpha: 1.0)) {
                let sz = icon.size
                icon.draw(in: NSRect(x: rect.minX + padX, y: 16.5 + (10.0 - sz.height) / 2.0, width: sz.width, height: sz.height))
            }
        }
        if regionNeedsDraw(budsTextZone, dirtyRect: dirtyRect) {
            let rightEdge = rect.maxX - padX
            drawTextRight(budsText, rightX: rightEdge, y: 16.2, size: 9.2, weight: .bold, color: budsColor, mono: true)
            if budsCharging, let bolt = cachedTintedSymbol("bolt.fill", pointSize: 7.4, color: chargingGreen) {
                let textW = numericRoller.measureStaticWidth(budsText, font: Self.cachedFont(size: 9.2, weight: .bold, mono: true))
                let sz = bolt.size
                let bx = max(rect.minX + padX + iconColW + 1.0, rightEdge - textW - 1.5 - sz.width)
                bolt.draw(in: NSRect(x: bx, y: 21.0 - sz.height * 0.5, width: sz.width, height: sz.height))
            }
        }

        // Row 2: Mini MagSafe Case (GPU CAKeyframeAnimation sublayer live, or static Frame 0 in snapshots) + Case %, otherwise sleek buds bar
        if let cPct = casePct {
            let cColor = caseCharging ? chargingGreen : batteryTint(cPct)
            let caseIconZone = NSRect(x: rect.minX + padX - 1.0, y: 2.0, width: iconColW + 2.0, height: 12.5)
            let caseTextZone = NSRect(x: rect.minX + padX + iconColW + 1.0, y: 2.0, width: max(1, rect.width - padX - iconColW - 1.0), height: 13.0)
            if !useGPUCaseLayer && regionNeedsDraw(caseIconZone, dirtyRect: dirtyRect) {
                if let img = Self.airPodsHomeIcons(existingSheet: airpodsSpriteSheet).caseImg {
                    let maxW: CGFloat = 10.9
                    let maxH: CGFloat = 8.2
                    let aspect = CGFloat(img.width) / max(1, CGFloat(img.height))
                    let drawH = min(maxH, maxW / aspect)
                    let drawW = drawH * aspect
                    let ix = rect.minX + padX + (iconColW - drawW) / 2.0
                    let iy = 3.2 + (10.0 - drawH) / 2.0
                    ctx.saveGState()
                    ctx.interpolationQuality = .high
                    ctx.draw(img, in: CGRect(x: ix, y: iy, width: drawW, height: drawH))
                    ctx.restoreGState()
                } else if let cIcon = cachedTintedSymbol("airpodspro.chargingcase.wireless.fill", pointSize: 8.2, color: NSColor(calibratedWhite: 0.62, alpha: 1.0)) {
                    let sz = cIcon.size
                    cIcon.draw(in: NSRect(x: rect.minX + padX + 1.0, y: 3.5 + (9.5 - sz.height) / 2.0, width: sz.width, height: sz.height))
                }
            }
            if regionNeedsDraw(caseTextZone, dirtyRect: dirtyRect) {
                let rightEdge = rect.maxX - padX
                let cText = "\(cPct)%"
                drawTextRight(cText, rightX: rightEdge, y: 3.5, size: 8.6, weight: .semibold, color: cColor.withAlphaComponent(caseCharging ? 1.0 : 0.92), mono: true)
                if caseCharging, let bolt = cachedTintedSymbol("bolt.fill", pointSize: 7.0, color: chargingGreen) {
                    let textW = numericRoller.measureStaticWidth(cText, font: Self.cachedFont(size: 8.6, weight: .semibold, mono: true))
                    let sz = bolt.size
                    let bx = max(rect.minX + padX + iconColW + 1.0, rightEdge - textW - 1.5 - sz.width)
                    bolt.draw(in: NSRect(x: bx, y: 8.2 - sz.height * 0.5, width: sz.width, height: sz.height))
                }
            }
        } else {
            let barZone = NSRect(x: rect.minX + padX, y: 3.0, width: max(14, rect.width - padX * 2), height: 9.5)
            if regionNeedsDraw(barZone, dirtyRect: dirtyRect) {
                let frac = CGFloat(budsPct ?? 0) / 100.0
                let barRect = CGRect(x: rect.minX + padX, y: 5.5, width: max(14, rect.width - padX * 2), height: 4.5)
                drawRoundedBar(ctx: ctx, rect: barRect, fraction: frac, fillColor: budsColor)
            }
        }
    }

    // MARK: - Panel 6: Live Dynamic Island Audio Waveform (album-tinted) / Track-Change Art Showcase / Clock
    private func drawClockPanel(ctx: CGContext, rect: NSRect) {
        let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
        if let art = homeArtFlashImage, homeArtFlashStart > 0 {
            let dt = now - homeArtFlashStart
            let total = Self.homeArtFlashDuration
            if dt >= 0 && dt < total {
                let fadeInDur = 0.32
                let fadeOutDur = 0.40
                let artAlpha: CGFloat
                let scale: CGFloat
                if dt < fadeInDur {
                    let p = CGFloat(dt / fadeInDur)
                    artAlpha = p * p * (3.0 - 2.0 * p)
                    let easeOut = 1.0 - pow(1.0 - p, 3.0)
                    scale = 0.82 + 0.18 * easeOut
                } else if dt > (total - fadeOutDur) {
                    let p = CGFloat((dt - (total - fadeOutDur)) / fadeOutDur)
                    let smooth = p * p * (3.0 - 2.0 * p)
                    artAlpha = 1.0 - smooth
                    scale = 1.0 - 0.14 * smooth
                } else {
                    artAlpha = 1.0
                    scale = 1.0
                }

                // Crossfade smoothly from/to the live album-tinted waveform underneath
                if isAudioPlaying && artAlpha < 0.99 {
                    drawDynamicIslandWaveform(ctx: ctx, rect: rect, masterAlpha: 1.0 - artAlpha)
                }

                // Centered 26x26pt rounded album art with soft album-colored OLED glow halo
                let accent = resolvedMediaAccent(at: now)
                let artDim: CGFloat = 25.0 * scale
                let artRect = CGRect(
                    x: rect.midX - artDim / 2.0,
                    y: rect.midY - artDim / 2.0,
                    width: artDim,
                    height: artDim
                )
                let artPath = CGPath(roundedRect: artRect, cornerWidth: 5.0 * scale, cornerHeight: 5.0 * scale, transform: nil)

                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 5.0, color: accent.withAlphaComponent(0.55 * artAlpha).cgColor)
                ctx.setFillColor(NSColor.black.withAlphaComponent(artAlpha).cgColor)
                ctx.addPath(artPath)
                ctx.fillPath()
                ctx.restoreGState()

                ctx.saveGState()
                ctx.addPath(artPath)
                ctx.clip()
                art.draw(in: artRect, from: .zero, operation: .sourceOver, fraction: artAlpha)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.setStrokeColor(accent.withAlphaComponent(0.65 * artAlpha).cgColor)
                ctx.setLineWidth(0.85)
                ctx.addPath(artPath)
                ctx.strokePath()
                if metrics.keepAwakeActive {
                    ctx.setFillColor(NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0).cgColor)
                    ctx.fillEllipse(in: CGRect(x: rect.maxX - 9, y: rect.maxY - 8, width: 4, height: 4))
                }
                ctx.restoreGState()
                return
            }
        }

        if isAudioPlaying {
            drawDynamicIslandWaveform(ctx: ctx, rect: rect, masterAlpha: 1.0)
            return
        }

        let centerX = rect.midX
        let epochSec = Int(metrics.timestamp.timeIntervalSince1970)
        if epochSec != cachedClockEpochSec {
            cachedClockEpochSec = epochSec
            cachedClockTimeStr = Self.timeFormatter.string(from: metrics.timestamp)
            cachedClockDayStr = Self.dayFormatter.string(from: metrics.timestamp).uppercased()
        }
        drawRollingNumeric(ctx: ctx, key: "home.clock", text: cachedClockTimeStr, anchorX: centerX, y: 13.5, alignment: .center, size: 11.5, weight: .semibold, color: .white)

        if metrics.keepAwakeActive {
            drawTextCentered("☕ AWAKE", centerX: centerX, y: 3.0, size: 7.5, weight: .bold, color: NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0))
        } else {
            drawTextCentered(cachedClockDayStr, centerX: centerX, y: 3.0, size: 7.5, weight: .medium, color: NSColor(calibratedWhite: 0.48, alpha: 1.0))
        }
    }

    private static func quantizedColorKey(_ color: NSColor) -> UInt32 {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        let r = UInt32(min(255, max(0, Int(round(rgb.redComponent * 255)))))
        let g = UInt32(min(255, max(0, Int(round(rgb.greenComponent * 255)))))
        let b = UInt32(min(255, max(0, Int(round(rgb.blueComponent * 255)))))
        let a = UInt32(min(255, max(0, Int(round(rgb.alphaComponent * 255)))))
        return (r << 24) | (g << 16) | (b << 8) | a
    }

    private func drawDynamicIslandWaveform(ctx: CGContext, rect: NSRect, masterAlpha: CGFloat = 1.0) {
        let count = waveformBands.count
        guard count > 0, masterAlpha > 0.01 else { return }

        let barW: CGFloat = 4.5
        let gap: CGFloat = 4.5
        let totalW = CGFloat(count) * barW + CGFloat(count - 1) * gap
        let startX = rect.midX - totalW / 2.0
        let midY = rect.midY
        let minH: CGFloat = 4.5
        let maxH: CGFloat = 22.0

        // Match Media Overlay's album-art dynamic accent palette whenever a track's artwork color is active (cached per accent RGB!)
        let palette: [NSColor]
        if mediaAccentHadArt {
            let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
            let accent = resolvedMediaAccent(at: now)
            let key = Self.quantizedColorKey(accent)
            if key != cachedWaveformPaletteKey {
                cachedWaveformPaletteKey = key
                var baseH: CGFloat = 0.42, baseS: CGFloat = 0.78, baseV: CGFloat = 0.90, baseA: CGFloat = 1.0
                (accent.usingColorSpace(.deviceRGB) ?? accent).getHue(&baseH, saturation: &baseS, brightness: &baseV, alpha: &baseA)
                let shifts: [CGFloat] = [-0.075, -0.045, -0.015, 0.015, 0.045, 0.075]
                cachedWaveformPalette = shifts.map { shift in
                    var h = (baseH + shift).truncatingRemainder(dividingBy: 1.0)
                    if h < 0 { h += 1.0 }
                    return NSColor(calibratedHue: h, saturation: min(0.92, max(0.60, baseS + 0.04)), brightness: min(1.0, max(0.84, baseV + 0.04)), alpha: 1.0)
                }
            }
            palette = cachedWaveformPalette
        } else {
            palette = Self.waveformPalette
        }

        ctx.saveGState()
        for i in 0..<count {
            let level = CGFloat(min(1.0, max(0.0, waveformBands[i])))
            let h = minH + level * (maxH - minH)
            let x = startX + CGFloat(i) * (barW + gap)
            let y = midY - h / 2.0
            let barRect = CGRect(x: x, y: y, width: barW, height: h)
            let path = CGPath(roundedRect: barRect, cornerWidth: barW / 2.0, cornerHeight: barW / 2.0, transform: nil)
            let baseColor = palette[i % palette.count]
            let alpha = (0.55 + 0.45 * level) * masterAlpha
            ctx.setFillColor(baseColor.withAlphaComponent(alpha).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }

        // Tiny amber dot in top-right corner if Keep Awake is active
        if metrics.keepAwakeActive {
            ctx.setFillColor(NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0).cgColor)
            ctx.fillEllipse(in: CGRect(x: rect.maxX - 9, y: rect.maxY - 8, width: 4, height: 4))
        }
        ctx.restoreGState()
    }

    // MARK: - On-Call One-Tap Entire-OS Mic Mute Pill (Far-Right Edge, Zero Idle Cost)
    private func drawMicMuteButton(ctx: CGContext, rect: NSRect) {
        let pillRect = CGRect(
            x: rect.minX + 4.0,
            y: 3.0,
            width: max(24.0, rect.width - 7.0),
            height: rect.height - 6.0
        )
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 7.0, cornerHeight: 7.0, transform: nil)

        let muted = isSystemMicMuted
        // Muted = unmistakable Apple crimson; Live = native macOS orange mic-active indicator
        let accent = muted
            ? NSColor(calibratedRed: 1.00, green: 0.30, blue: 0.28, alpha: 1.0)
            : NSColor(calibratedRed: 1.00, green: 0.60, blue: 0.16, alpha: 1.0)
        let topFill = accent.withAlphaComponent(muted ? 0.34 : 0.25).cgColor
        let botFill = accent.withAlphaComponent(muted ? 0.19 : 0.13).cgColor

        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.clip()
        if let grad = CGGradient(colorsSpace: Self.rgbColorSpace, colors: [botFill, topFill] as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: pillRect.midX, y: pillRect.minY),
                end: CGPoint(x: pillRect.midX, y: pillRect.maxY),
                options: []
            )
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(accent.withAlphaComponent(muted ? 0.88 : 0.78).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(pillPath)
        ctx.strokePath()
        ctx.restoreGState()

        let symbolName = muted ? "mic.slash.fill" : "mic.fill"
        let label = muted ? "MUTED" : "LIVE"
        let textColor = muted
            ? NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.87, alpha: 1.0)
            : NSColor(calibratedRed: 1.0, green: 0.92, blue: 0.78, alpha: 1.0)

        let labelSize: CGFloat = 8.5
        let labelW = measureTextWidth(label, size: labelSize, weight: .bold)
        let sym = cachedTintedSymbol(symbolName, pointSize: 10.0, color: accent)
        let symW = sym?.size.width ?? 0
        let gap: CGFloat = sym != nil ? 4.5 : 0
        let contentW = symW + gap + labelW
        let startX = floor(pillRect.midX - contentW / 2.0)

        if let sym = sym {
            let sz = sym.size
            let sy = pillRect.midY - sz.height / 2.0
            sym.draw(in: NSRect(x: startX, y: sy, width: sz.width, height: sz.height))
        }
        let textY = opticalTextY(size: labelSize, weight: .bold, centeredAt: pillRect.midY)
        drawText(label, at: NSPoint(x: startX + symW + gap, y: textY), size: labelSize, weight: .bold, color: textColor)
    }

    private func sliderDismissRect(for rect: NSRect) -> NSRect {
        let w: CGFloat = 82.0
        return NSRect(x: rect.width - w, y: 0, width: w, height: rect.height)
    }

    // MARK: - Full-Width OLED Gesture HUD (Volume / Display Brightness / Keyboard Backlight)
    private func drawSliderHUD(
        ctx: CGContext,
        iconName: String,
        label: String,
        rollerKey: String,
        animateLabel: Bool,
        fraction: CGFloat,
        accent: NSColor,
        dirtyRect: NSRect
    ) {
        let padX: CGFloat = 24
        let cy = bounds.midY

        // SF Symbol Icon (skip during 60 FPS right-hand odometer-only bursts!)
        let iconArea = NSRect(x: padX - 4, y: 0, width: 30, height: bounds.height)
        if dirtyRect.intersects(iconArea), let tinted = cachedTintedSymbol(iconName, pointSize: 15, color: accent) {
            let sz = tinted.size
            tinted.draw(in: NSRect(x: padX, y: cy - sz.height / 2, width: sz.width, height: sz.height))
        }

        // Right Percentage Label (60 FPS rolling odometer digits; tap anywhere here to dismiss immediately!)
        if animateLabel {
            drawRollingNumeric(
                ctx: ctx,
                key: rollerKey,
                text: label,
                anchorX: bounds.width - padX,
                y: cy - 7,
                alignment: .right,
                size: 13,
                weight: .bold,
                color: accent,
                animate: true
            )
        } else {
            drawTextRight(label, rightX: bounds.width - padX, y: cy - 7, size: 13, weight: .bold, color: accent, mono: true)
        }

        // Precision Full-Width Progress Track (skip when only right-hand % odometer is rolling)
        let barX = padX + 34
        let barW = bounds.width - barX - (padX + 54)
        let barRect = CGRect(x: barX, y: cy - 4.5, width: max(60, barW), height: 9)
        if dirtyRect.intersects(barRect) {
            drawRoundedBar(ctx: ctx, rect: barRect, fraction: fraction, fillColor: accent)

            // Subtle tick marks every 10%
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
            for i in 1..<10 {
                let tx = barRect.minX + barRect.width * CGFloat(i) / 10.0
                ctx.fill(CGRect(x: tx, y: barRect.minY, width: 1, height: barRect.height))
            }
            ctx.restoreGState()
        }
    }

    // MARK: - Inline Transient Toast HUD
    private func drawToastHUD(ctx: CGContext, title: String, detail: String, accent: NSColor) {
        let padX: CGFloat = 16
        let badgeRect = CGRect(x: padX, y: 6, width: 88, height: 18)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(accent.withAlphaComponent(0.20).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(accent.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        drawTextCentered(title, centerX: badgeRect.midX, y: 9.5, size: 9.5, weight: .bold, color: accent)
        drawText(detail, at: NSPoint(x: badgeRect.maxX + 14, y: 8.5), size: 11.5, weight: .medium, color: .white, mono: true)
    }

    // MARK: - Full-Width Expanded Live Telemetry Inspectors (1004x30pt)
    private func drawInspectorHUD(ctx: CGContext, kind: InspectorKind, dirtyRect: NSRect) {
        if kind == .airpods {
            drawAirPodsInspector(ctx: ctx, dirtyRect: dirtyRect)
            return
        }
        let h = bounds.height
        let isAgent = (kind == .agent)
        let badgeW: CGFloat = isAgent ? 82 : 56
        let badgeRect = CGRect(x: 6, y: 4, width: badgeW, height: h - 8)
        let closeW: CGFloat = 28
        let closeRect = NSRect(x: bounds.width - 6 - closeW, y: 3, width: closeW, height: h - 6)
        let contentRect = NSRect(x: badgeRect.maxX + 8, y: 0, width: max(200, closeRect.minX - badgeRect.maxX - 16), height: h)

        let title: String
        let accent: NSColor
        switch kind {
        case .cpu:
            title = "CPU"
            accent = metrics.cpuTotal >= 85
                ? NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.34, alpha: 1.0)
                : (metrics.cpuTotal >= 55
                    ? NSColor(calibratedRed: 0.99, green: 0.65, blue: 0.22, alpha: 1.0)
                    : NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.98, alpha: 1.0))
        case .ram:
            title = "RAM"
            accent = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0)
        case .thermal:
            title = "THERM"
            accent = tempColor(for: metrics.socTempC)
        case .power:
            title = "POWER"
            accent = NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.24, alpha: 1.0)
        case .network:
            title = "NET"
            accent = NSColor(calibratedRed: 0.65, green: 0.55, blue: 0.98, alpha: 1.0)
        case .agent:
            let hKind = agentState.activeHarness ?? .agy
            title = hKind.displayName
            accent = hKind.accentColor
        case .airpods:
            title = "AIRPODS"
            accent = NSColor(calibratedRed: 0.30, green: 0.84, blue: 0.99, alpha: 1.0)
        }

        // Left Accent Pill Badge (skip during partial dirtyRect bursts elsewhere)
        if dirtyRect.intersects(badgeRect) {
            let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(accent.withAlphaComponent(0.20).cgColor)
            ctx.addPath(badgePath)
            ctx.fillPath()
            ctx.setStrokeColor(accent.withAlphaComponent(0.80).cgColor)
            ctx.setLineWidth(0.9)
            ctx.addPath(badgePath)
            ctx.strokePath()
            ctx.restoreGState()

            if isAgent, let harness = agentState.activeHarness {
                let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
                AgentMascotRenderer.drawMiniIcon(ctx: ctx, center: CGPoint(x: badgeRect.minX + 14.5, y: badgeRect.midY), harness: harness, time: now)
                let multiCount = agentState.runningHarnesses.count
                if multiCount > 1, let idx = agentState.runningHarnesses.firstIndex(of: harness) {
                    drawText(title, at: NSPoint(x: badgeRect.minX + 26, y: 12.0), size: 8.8, weight: .bold, color: accent)
                    drawText("\(idx + 1)/\(multiCount) ↻", at: NSPoint(x: badgeRect.minX + 26, y: 4.5), size: 7.0, weight: .semibold, color: NSColor(calibratedWhite: 0.65, alpha: 1.0), mono: true)
                } else {
                    drawText(title, at: NSPoint(x: badgeRect.minX + 27, y: 9.0), size: 9.5, weight: .bold, color: accent)
                }
            } else {
                drawTextCentered(title, centerX: badgeRect.midX, y: 9.0, size: 9.5, weight: .bold, color: accent)
            }
        }

        // Right Compact Close Button
        if dirtyRect.intersects(closeRect) {
            drawMediaButton(ctx: ctx, rect: closeRect, symbol: "xmark", pressed: false, accent: nil)
        }

        guard dirtyRect.intersects(contentRect) else { return }

        switch kind {
        case .cpu:
            drawCPUInspector(ctx: ctx, rect: contentRect, accent: accent, dirtyRect: dirtyRect)
        case .ram:
            drawRAMInspector(ctx: ctx, rect: contentRect, accent: accent, dirtyRect: dirtyRect)
        case .thermal:
            drawThermalInspector(ctx: ctx, rect: contentRect, accent: accent, dirtyRect: dirtyRect)
        case .power:
            drawPowerInspector(ctx: ctx, rect: contentRect, accent: accent, dirtyRect: dirtyRect)
        case .network:
            drawNetworkInspector(ctx: ctx, rect: contentRect, accent: accent)
        case .agent:
            drawAgentInspector(ctx: ctx, rect: contentRect, accent: accent)
        case .airpods:
            break
        }
    }

    // MARK: - 7. Interactive AirPods Pro 2 Control Inspector (60 FPS Rotating Model · L/R/Case + Ear Status · Listening Modes)
    private struct AirPodsInspectorLayout {
        let spriteRect: CGRect
        let infoRect: NSRect
        let divider1X: CGFloat
        let batteryZone: NSRect
        let divider2X: CGFloat
        let modeButtons: [(mode: AirPodsListeningMode, rect: NSRect)]
        let closeRect: NSRect
    }

    private func startAirPodsInspectorAnimTimer() {
        airpodsAnimTimer?.invalidate()
        guard isMascotAnimationAllowed, previewTimeOverride == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, case .inspector(.airpods) = self.activeHUD else {
                t.invalidate()
                self?.airpodsAnimTimer = nil
                return
            }
            // Only dirty the 60x30pt rotating AirPods slot on the far left (zero redraws for chips/buttons!)
            if self.hudTransition == nil {
                self.setNeedsDisplay(NSRect(x: 6, y: 0, width: 60, height: self.bounds.height))
            }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        airpodsAnimTimer = timer
    }

    private func airPodsInspectorLayout(for rect: NSRect) -> AirPodsInspectorLayout {
        let h = rect.height
        let spriteR = CGRect(x: 8, y: 1, width: 56, height: h - 2)
        let infoR = NSRect(x: spriteR.maxX + 6, y: 0, width: 132, height: h)
        let div1X: CGFloat = infoR.maxX + 4
        let batZone = NSRect(x: div1X + 7, y: 0, width: 216, height: h)
        let div2X: CGFloat = batZone.maxX + 7

        let closeW: CGFloat = 36
        let closeR = NSRect(x: rect.width - 8 - closeW, y: 2, width: closeW, height: h - 4)

        let modes = airpodsControlSnapshot?.supportedModes.isEmpty == false
            ? airpodsControlSnapshot!.supportedModes
            : AirPodsListeningMode.displayOrder

        let modesStartX: CGFloat = div2X + 8
        let modesEndX: CGFloat = closeR.minX - 8
        let modesAvailW = max(120, modesEndX - modesStartX)
        let gap: CGFloat = 6
        let btnW = floor((modesAvailW - gap * CGFloat(max(0, modes.count - 1))) / CGFloat(max(1, modes.count)))

        var buttons: [(mode: AirPodsListeningMode, rect: NSRect)] = []
        var bx = modesStartX
        for (i, m) in modes.enumerated() {
            let w = (i == modes.count - 1) ? max(40, modesEndX - bx) : btnW
            buttons.append((m, NSRect(x: bx, y: 2, width: w, height: h - 4)))
            bx += w + gap
        }

        return AirPodsInspectorLayout(
            spriteRect: spriteR,
            infoRect: infoR,
            divider1X: div1X,
            batteryZone: batZone,
            divider2X: div2X,
            modeButtons: buttons,
            closeRect: closeR
        )
    }

    private func drawAirPodsInspector(ctx: CGContext, dirtyRect: NSRect) {
        let layout = airPodsInspectorLayout(for: bounds)
        let now = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
        let elapsed = max(0, now - airpodsInspectorStartTime)

        // Zone 1a: 60 FPS Realistic Rotating AirPods Pro 2 + MagSafe Case
        if dirtyRect.intersects(layout.spriteRect) {
            if let sheet = airpodsSpriteSheet {
                let frameIdx = Int(elapsed * 60.0) % Self.airpodsTotalFrames
                let col = frameIdx % Self.airpodsSheetCols
                let row = frameIdx / Self.airpodsSheetCols
                let cropRect = CGRect(
                    x: col * Self.airpodsFrameW,
                    y: row * Self.airpodsFrameH,
                    width: Self.airpodsFrameW,
                    height: Self.airpodsFrameH
                )
                if let frameImg = sheet.cropping(to: cropRect) {
                    ctx.saveGState()
                    ctx.interpolationQuality = .high
                    ctx.draw(frameImg, in: layout.spriteRect)
                    ctx.restoreGState()
                }
            } else if let fallback = cachedTintedSymbol("airpodspro", pointSize: 16.0, color: .white) {
                let sz = fallback.size
                fallback.draw(in: NSRect(x: layout.spriteRect.midX - sz.width / 2, y: layout.spriteRect.midY - sz.height / 2, width: sz.width, height: sz.height))
            }
        }

        // Zone 1b: Device Name + Live In-Ear Detection Status
        if dirtyRect.intersects(layout.infoRect) {
            let name = connectedAirPodsName ?? "AirPods Pro"
            drawText(truncateText(name, maxWidth: layout.infoRect.width - 2, size: 10.2, weight: .bold), at: NSPoint(x: layout.infoRect.minX, y: 15.0), size: 10.2, weight: .bold, color: .white)

            let snap = airpodsControlSnapshot
            let lIn = (snap?.leftPlacement == .inEar)
            let rIn = (snap?.rightPlacement == .inEar)
            let statusText: String
            let dotColor: NSColor
            if lIn && rIn {
                statusText = "BOTH IN EAR"
                dotColor = NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: 1.0)
            } else if lIn {
                statusText = "LEFT IN EAR"
                dotColor = NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: 1.0)
            } else if rIn {
                statusText = "RIGHT IN EAR"
                dotColor = NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: 1.0)
            } else {
                statusText = "CONNECTED"
                dotColor = NSColor(calibratedRed: 0.30, green: 0.84, blue: 0.99, alpha: 1.0)
            }

            ctx.saveGState()
            ctx.setFillColor(dotColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: layout.infoRect.minX, y: 6.2, width: 4.5, height: 4.5))
            ctx.restoreGState()
            drawText(statusText, at: NSPoint(x: layout.infoRect.minX + 7.5, y: 3.8), size: 7.6, weight: .bold, color: NSColor(calibratedWhite: 0.62, alpha: 1.0), mono: true)
        }

        if dirtyRect.intersects(CGRect(x: layout.divider1X, y: 0, width: 1, height: bounds.height)) {
            drawDivider(ctx: ctx, x: layout.divider1X, height: bounds.height)
        }

        // Zone 2: Live Battery Chips (L / R / CASE) with In-Ear & Charging Indicators
        if dirtyRect.intersects(layout.batteryZone) {
            let bat = connectedAirPodsBattery
            let snap = airpodsControlSnapshot
            let chargingGreen = NSColor(calibratedRed: 0.24, green: 0.94, blue: 0.56, alpha: 1.0)
            let chips: [(label: String, pctStr: String, pctVal: Int?, placement: AirPodsEarPlacement?, isCharging: Bool)] = [
                ("L", bat?.left ?? "--", bat?.left.map { parsePercentInt($0) }, snap?.leftPlacement, bat?.isLeftCharging ?? false),
                ("R", bat?.right ?? "--", bat?.right.map { parsePercentInt($0) }, snap?.rightPlacement, bat?.isRightCharging ?? false),
                ("CASE", bat?.caseLevel ?? "--", bat?.caseLevel.map { parsePercentInt($0) }, nil, bat?.isCaseCharging ?? false)
            ]
            let chipW: CGFloat = 68.0
            let chipGap: CGFloat = 6.0
            var cx = layout.batteryZone.minX
            for chip in chips {
                let cr = CGRect(x: cx, y: 3.5, width: chipW, height: 23.0)
                let cp = CGPath(roundedRect: cr, cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
                let pct = chip.pctVal ?? 0
                let fillCol: NSColor
                if chip.pctVal == nil {
                    fillCol = NSColor(calibratedWhite: 0.32, alpha: 1.0)
                } else if chip.isCharging {
                    fillCol = chargingGreen
                } else if pct < 18 {
                    fillCol = NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.32, alpha: 1.0)
                } else if pct < 36 {
                    fillCol = NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0)
                } else {
                    fillCol = NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: 1.0)
                }

                ctx.saveGState()
                ctx.setFillColor(NSColor(calibratedWhite: 0.125, alpha: 1.0).cgColor)
                ctx.addPath(cp)
                ctx.fillPath()
                if chip.isCharging {
                    ctx.setStrokeColor(chargingGreen.withAlphaComponent(0.55).cgColor)
                    ctx.setLineWidth(0.8)
                    ctx.addPath(cp)
                    ctx.strokePath()
                }
                ctx.restoreGState()

                drawText(chip.label, at: NSPoint(x: cr.minX + 5.5, y: cr.minY + 11.0), size: 7.5, weight: .bold, color: NSColor(calibratedWhite: 0.62, alpha: 1.0), mono: true)

                // Tiny in-ear indicator dot right beside L / R tag when actively worn (unless charging in case)
                if !chip.isCharging, let p = chip.placement, p == .inEar {
                    ctx.saveGState()
                    ctx.setFillColor(NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: 0.95).cgColor)
                    ctx.fillEllipse(in: CGRect(x: cr.minX + 14.5, y: cr.minY + 13.5, width: 3.6, height: 3.6))
                    ctx.restoreGState()
                }

                let pctRightX = cr.maxX - 5.5
                drawTextRight(
                    chip.pctStr,
                    rightX: pctRightX,
                    y: cr.minY + 10.5,
                    size: 8.6,
                    weight: .bold,
                    color: chip.isCharging ? chargingGreen : (chip.pctVal != nil ? .white : NSColor(calibratedWhite: 0.45, alpha: 1.0)),
                    mono: true
                )
                if chip.isCharging, let bolt = cachedTintedSymbol("bolt.fill", pointSize: 7.4, color: chargingGreen) {
                    let pctW = numericRoller.measureStaticWidth(chip.pctStr, font: Self.cachedFont(size: 8.6, weight: .bold, mono: true))
                    let sz = bolt.size
                    bolt.draw(in: NSRect(x: pctRightX - pctW - 1.5 - sz.width, y: cr.minY + 15.2 - sz.height * 0.5, width: sz.width, height: sz.height))
                }

                let barR = CGRect(x: cr.minX + 5.5, y: cr.minY + 4.0, width: cr.width - 11.0, height: 3.8)
                drawRoundedBar(ctx: ctx, rect: barR, fraction: CGFloat(pct) / 100.0, fillColor: fillCol)

                cx += chipW + chipGap
            }
        }

        if dirtyRect.intersects(CGRect(x: layout.divider2X, y: 0, width: 1, height: bounds.height)) {
            drawDivider(ctx: ctx, x: layout.divider2X, height: bounds.height)
        }

        // Zone 3: Interactive Listening Mode Pills (Off · Transparent · Adaptive · Noise Cancel)
        let activeMode = airpodsControlSnapshot?.currentMode
        for item in layout.modeButtons {
            guard dirtyRect.intersects(item.rect) else { continue }
            let mode = item.mode
            let isSelected = (activeMode == mode)
            let isPressed = (airpodsPressedMode == mode)
            let modeAccent: NSColor
            switch mode {
            case .off:               modeAccent = NSColor(calibratedRed: 0.78, green: 0.82, blue: 0.88, alpha: 1.0)
            case .transparency:      modeAccent = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.99, alpha: 1.0)
            case .adaptive:          modeAccent = NSColor(calibratedRed: 0.20, green: 0.88, blue: 0.60, alpha: 1.0)
            case .noiseCancellation: modeAccent = NSColor(calibratedRed: 0.48, green: 0.56, blue: 1.00, alpha: 1.0)
            }

            let path = CGPath(roundedRect: item.rect, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)
            ctx.saveGState()
            if isPressed {
                ctx.setFillColor(modeAccent.withAlphaComponent(0.46).cgColor)
            } else if isSelected {
                ctx.setFillColor(modeAccent.withAlphaComponent(0.26).cgColor)
            } else {
                ctx.setFillColor(NSColor(calibratedWhite: 0.115, alpha: 1.0).cgColor)
            }
            ctx.addPath(path)
            ctx.fillPath()

            if isSelected || isPressed {
                ctx.setStrokeColor(modeAccent.withAlphaComponent(0.92).cgColor)
                ctx.setLineWidth(1.1)
            } else {
                ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.08).cgColor)
                ctx.setLineWidth(0.75)
            }
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            let iconColor = (isSelected || isPressed) ? modeAccent : NSColor(calibratedWhite: 0.52, alpha: 1.0)
            let textColor = (isSelected || isPressed) ? NSColor.white : NSColor(calibratedWhite: 0.58, alpha: 1.0)
            let label = mode.shortLabel
            let textW = measureTextWidth(label, size: 8.6, weight: .bold)
            let symImg = cachedTintedSymbol(mode.sfSymbol, pointSize: 10.5, color: iconColor)
            let symW = symImg?.size.width ?? 0
            let symGap: CGFloat = symImg != nil ? 5.0 : 0
            let totalContentW = symW + symGap + textW
            let contentStartX = floor(item.rect.midX - totalContentW / 2.0)

            if let img = symImg {
                let sz = img.size
                img.draw(in: NSRect(x: contentStartX, y: item.rect.midY - sz.height / 2.0, width: sz.width, height: sz.height))
            }
            drawText(label, at: NSPoint(x: contentStartX + symW + symGap, y: item.rect.minY + 7.2), size: 8.6, weight: .bold, color: textColor)
        }

        // Zone 4: Close Button
        if dirtyRect.intersects(layout.closeRect) {
            drawMediaButton(ctx: ctx, rect: layout.closeRect, symbol: "xmark", pressed: airpodsClosePressed, accent: nil)
        }
    }

    private func tempColor(for temp: Double) -> NSColor {
        if temp < 0 { return NSColor(calibratedWhite: 0.55, alpha: 1.0) }
        if temp >= 80 { return NSColor(calibratedRed: 1.0, green: 0.32, blue: 0.32, alpha: 1.0) }
        if temp >= 62 { return NSColor(calibratedRed: 0.99, green: 0.66, blue: 0.22, alpha: 1.0) }
        if temp >= 48 { return NSColor(calibratedRed: 0.26, green: 0.85, blue: 0.62, alpha: 1.0) }
        return NSColor(calibratedRed: 0.36, green: 0.78, blue: 0.99, alpha: 1.0)
    }

    private func drawExpandedGraph(
        ctx: CGContext,
        values: [Double],
        secondaryValues: [Double]? = nil,
        minValue: Double = 0,
        maxValue: Double,
        rect: CGRect,
        strokeColor: NSColor,
        secondaryColor: NSColor? = nil,
        fillAlpha: CGFloat = 0.26,
        guideFrac: CGFloat? = 0.5,
        leftTag: String? = nil,
        rightTag: String? = nil,
        rightTagColor: NSColor? = nil
    ) {
        let bgPath = CGPath(roundedRect: rect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 1.0).cgColor)
        ctx.addPath(bgPath)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.clip()

        if let gf = guideFrac {
            let gy = rect.minY + rect.height * gf
            ctx.setStrokeColor(NSColor(calibratedWhite: 0.22, alpha: 1.0).cgColor)
            ctx.setLineWidth(0.5)
            ctx.setLineDash(phase: 0, lengths: [2, 2])
            ctx.move(to: CGPoint(x: rect.minX, y: gy))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: gy))
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }

        let span = max(0.0001, maxValue - minValue)
        let inner = rect.insetBy(dx: 1, dy: 1)

        if values.count >= 2 {
            let stepX = inner.width / CGFloat(values.count - 1)
            let linePath = CGMutablePath()
            let fillPath = CGMutablePath()
            for (i, v) in values.enumerated() {
                let x = inner.minX + CGFloat(i) * stepX
                let norm = CGFloat(min(1.0, max(0.0, (v - minValue) / span)))
                let y = inner.minY + norm * (inner.height - 1.5) + 0.5
                if i == 0 {
                    linePath.move(to: CGPoint(x: x, y: y))
                    fillPath.move(to: CGPoint(x: x, y: inner.minY))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                } else {
                    linePath.addLine(to: CGPoint(x: x, y: y))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fillPath.addLine(to: CGPoint(x: inner.maxX, y: inner.minY))
            fillPath.closeSubpath()

            ctx.setFillColor(strokeColor.withAlphaComponent(fillAlpha).cgColor)
            ctx.addPath(fillPath)
            ctx.fillPath()

            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setLineWidth(1.4)
            ctx.setLineJoin(.round)
            ctx.addPath(linePath)
            ctx.strokePath()
        }

        if let sec = secondaryValues, let secColor = secondaryColor, sec.count >= 2 {
            let stepX = inner.width / CGFloat(sec.count - 1)
            let linePath = CGMutablePath()
            for (i, v) in sec.enumerated() {
                let x = inner.minX + CGFloat(i) * stepX
                let norm = CGFloat(min(1.0, max(0.0, (v - minValue) / span)))
                let y = inner.minY + norm * (inner.height - 1.5) + 0.5
                if i == 0 { linePath.move(to: CGPoint(x: x, y: y)) }
                else { linePath.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.setStrokeColor(secColor.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(1.25)
            ctx.setLineJoin(.round)
            ctx.addPath(linePath)
            ctx.strokePath()
        }

        ctx.restoreGState()

        if let lt = leftTag {
            let font = Self.cachedFont(size: 7.5, weight: .semibold, mono: true)
            let tw = (lt as NSString).size(withAttributes: [.font: font]).width
            let pill = CGRect(x: rect.minX + 2.5, y: rect.maxY - 10.5, width: tw + 5, height: 9.0)
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.62).cgColor)
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
            drawText(lt, at: NSPoint(x: rect.minX + 5.0, y: rect.maxY - 10.5), size: 7.5, weight: .semibold, color: NSColor(calibratedWhite: 0.62, alpha: 1.0), mono: true)
        }
        if let rt = rightTag {
            let font = Self.cachedFont(size: 7.5, weight: .bold, mono: true)
            let tw = (rt as NSString).size(withAttributes: [.font: font]).width
            let pill = CGRect(x: rect.maxX - tw - 7.5, y: rect.maxY - 10.5, width: tw + 5, height: 9.0)
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.62).cgColor)
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
            drawTextRight(rt, rightX: rect.maxX - 5.0, y: rect.maxY - 10.5, size: 7.5, weight: .bold, color: rightTagColor ?? strokeColor, mono: true)
        }
    }

    private func drawTopProcessColumn(ctx: CGContext, rect: NSRect, rows: [(name: String, value: String)], accent: NSColor, emptyText: String) {
        if rows.isEmpty {
            drawTextCentered(isFetchingTopProcesses ? "Scanning…" : emptyText, centerX: rect.midX, y: 10.5, size: 8.5, weight: .medium, color: NSColor(calibratedWhite: 0.48, alpha: 1.0))
            return
        }
        let ys: [CGFloat] = [20.0, 10.5, 1.0]
        let nameMaxW = max(50, rect.width - 52)
        for (i, row) in rows.prefix(3).enumerated() {
            let y = ys[i]
            let rankColor = NSColor(calibratedWhite: i == 0 ? 0.62 : 0.42, alpha: 1.0)
            let nameColor = NSColor(calibratedWhite: i == 0 ? 0.94 : 0.72, alpha: 1.0)
            let valColor = (i == 0) ? accent : accent.withAlphaComponent(0.75)

            drawText("\(i + 1)", at: NSPoint(x: rect.minX, y: y), size: 7.8, weight: .bold, color: rankColor, mono: true)
            let cleanName = (row.name as NSString).lastPathComponent
            let trimmed = truncateText(cleanName, maxWidth: nameMaxW, size: 8.0, weight: i == 0 ? .semibold : .medium)
            drawText(trimmed, at: NSPoint(x: rect.minX + 10, y: y), size: 8.0, weight: i == 0 ? .semibold : .medium, color: nameColor)
            drawTextRight(row.value, rightX: rect.maxX, y: y, size: 8.0, weight: .bold, color: valColor, mono: true)
        }
    }

    // MARK: - 1. CPU Expanded Inspector (Total/Usr/Sys + 48s Graph + Per-Core E/P Grid + Top 3)
    private func drawCPUInspector(ctx: CGContext, rect: NSRect, accent: NSColor, dirtyRect: NSRect) {
        let w = rect.width
        let x0 = rect.minX
        let cyan = NSColor(calibratedRed: 0.24, green: 0.82, blue: 0.98, alpha: 1.0)
        let orange = NSColor(calibratedRed: 0.99, green: 0.62, blue: 0.22, alpha: 1.0)

        let z1W = floor(w * 0.180) // Overall + User/Sys + Load
        let z2W = floor(w * 0.245) // Expanded 48s Sparkline
        let z3W = floor(w * 0.325) // Per-core live breakdown
        let z4W = w - z1W - z2W - z3W // Top 3 CPU processes

        // Zone 1: Overall Load + User/Sys Split + 1m Load Avg
        let z1 = NSRect(x: x0, y: 0, width: z1W - 6, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0, y: 0, width: z1W, height: rect.height)) {
            drawRollingNumeric(ctx: ctx, key: "inspector.cpu", text: String(format: "%.0f%%", metrics.cpuTotal), anchorX: z1.minX, y: 15.5, alignment: .left, size: 12, weight: .bold, color: accent)
            let usrSys = String(format: "U%.0f S%.0f", metrics.cpuUser, metrics.cpuSystem)
            drawTextRight(usrSys, rightX: z1.maxX, y: 17.0, size: 8.5, weight: .semibold, color: NSColor(calibratedWhite: 0.72, alpha: 1.0), mono: true)

            let barW = max(44, z1.width - 54)
            let barRect = CGRect(x: z1.minX, y: 6.0, width: barW, height: 5.5)
            if dirtyRect.intersects(NSRect(x: z1.minX, y: 0, width: z1.width, height: 14)) {
                let barPath = CGPath(roundedRect: barRect, cornerWidth: 2.75, cornerHeight: 2.75, transform: nil)
                ctx.saveGState()
                ctx.addPath(barPath)
                ctx.clip()
                ctx.setFillColor(NSColor(calibratedWhite: 0.16, alpha: 1.0).cgColor)
                ctx.fill(barRect)
                let uFrac = CGFloat(min(1.0, max(0.0, metrics.cpuUser / 100.0)))
                let sFrac = CGFloat(min(1.0 - uFrac, max(0.0, metrics.cpuSystem / 100.0)))
                ctx.setFillColor(cyan.cgColor)
                ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width * uFrac, height: barRect.height))
                ctx.setFillColor(orange.cgColor)
                ctx.fill(CGRect(x: barRect.minX + barRect.width * uFrac, y: barRect.minY, width: barRect.width * sFrac, height: barRect.height))
                ctx.restoreGState()
                drawTextRight(String(format: "LD %.2f", metrics.loadAvg1m), rightX: z1.maxX, y: 4.0, size: 8.2, weight: .medium, color: NSColor(calibratedWhite: 0.56, alpha: 1.0), mono: true)
            }
            drawDivider(ctx: ctx, x: x0 + z1W - 2, height: rect.height)
        }

        // Zone 2: Expanded 48s CPU History Graph
        let z2 = CGRect(x: x0 + z1W + 4, y: 3, width: z2W - 10, height: rect.height - 6)
        if dirtyRect.intersects(NSRect(x: x0 + z1W, y: 0, width: z2W, height: rect.height)) {
            let peakCPU = metrics.cpuHistory.max() ?? metrics.cpuTotal
            drawExpandedGraph(
                ctx: ctx,
                values: metrics.cpuHistory,
                maxValue: 100.0,
                rect: z2,
                strokeColor: accent,
                fillAlpha: 0.28,
                guideFrac: 0.5,
                leftTag: "48s",
                rightTag: String(format: "PK %.0f%%", peakCPU)
            )
            drawDivider(ctx: ctx, x: x0 + z1W + z2W - 2, height: rect.height)
        }

        // Zone 3: Per-Core Live E/P Breakdown Grid
        let z3 = NSRect(x: x0 + z1W + z2W + 5, y: 0, width: z3W - 12, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0 + z1W + z2W, y: 0, width: z3W, height: rect.height)) {
            let loads = metrics.coreLoads
            let count = loads.count
            if count > 0 {
                let eCount = min(metrics.eCoreCount, count)
                let hasClusterGap = (eCount > 0 && eCount < count)
                let clusterGap: CGFloat = hasClusterGap ? 6.0 : 0.0
                let colGap: CGFloat = count <= 10 ? 3.5 : 2.0
                let totalGaps = CGFloat(max(0, count - 1)) * colGap + clusterGap
                let colW = max(12, (z3.width - totalGaps) / CGFloat(count))
                let showPctSign = colW >= 26

                var cx = z3.minX
                for i in 0..<count {
                    if hasClusterGap && i == eCount {
                        ctx.saveGState()
                        ctx.setFillColor(NSColor(calibratedWhite: 0.22, alpha: 1.0).cgColor)
                        ctx.fill(CGRect(x: cx + 1.0, y: 5, width: 1, height: rect.height - 10))
                        ctx.restoreGState()
                        cx += clusterGap
                    }
                    let load = loads[i]
                    let isE = i < eCount
                    let baseColor = isE ? cyan : orange
                    let coreColor = load >= 85 ? NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.34, alpha: 1.0) : baseColor
                    let pctStr = showPctSign ? String(format: "%.0f%%", load) : String(format: "%.0f", load)
                    let labelStr = isE ? "E\(i + 1)" : "P\(i - eCount + 1)"

                    drawTextCentered(pctStr, centerX: cx + colW / 2.0, y: 18.0, size: colW >= 24 ? 8.2 : 7.2, weight: .bold, color: coreColor, mono: true)
                    drawRoundedBar(ctx: ctx, rect: CGRect(x: cx + 1, y: 11.5, width: max(8, colW - 2), height: 4.5), fraction: CGFloat(load / 100.0), fillColor: coreColor)
                    drawTextCentered(labelStr, centerX: cx + colW / 2.0, y: 1.5, size: 7.2, weight: .semibold, color: NSColor(calibratedWhite: 0.50, alpha: 1.0), mono: true)

                    cx += colW + colGap
                }
            }
            drawDivider(ctx: ctx, x: x0 + z1W + z2W + z3W - 2, height: rect.height)
        }

        // Zone 4: Rightmost Top-3 CPU Processes
        let z4 = NSRect(x: x0 + z1W + z2W + z3W + 5, y: 0, width: max(80, z4W - 5), height: rect.height)
        if dirtyRect.intersects(z4) {
            let rows = topCPUProcesses.map { (name: $0.name, value: String(format: "%.0f%%", $0.pct)) }
            drawTopProcessColumn(ctx: ctx, rect: z4, rows: rows, accent: orange, emptyText: "No CPU procs")
        }
    }

    // MARK: - 2. RAM Expanded Inspector (Used/Total + App/Wired/Comp/Cache/Swap + 48s Graph + Top 3)
    private func drawRAMInspector(ctx: CGContext, rect: NSRect, accent: NSColor, dirtyRect: NSRect) {
        let w = rect.width
        let x0 = rect.minX
        let green = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0)
        let blue = NSColor(calibratedRed: 0.36, green: 0.62, blue: 0.98, alpha: 1.0)
        let amber = NSColor(calibratedRed: 0.98, green: 0.73, blue: 0.22, alpha: 1.0)
        let purple = NSColor(calibratedRed: 0.66, green: 0.56, blue: 0.92, alpha: 1.0)
        let coral = NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.38, alpha: 1.0)

        let z1W = floor(w * 0.195) // Total + Segmented Bar
        let z2W = floor(w * 0.290) // 3x2 Breakdown Grid
        let z3W = floor(w * 0.265) // 48s History Graph
        let z4W = w - z1W - z2W - z3W // Top 3 RAM Processes

        let pct = metrics.memTotalGB > 0 ? (metrics.memUsedGB / metrics.memTotalGB) * 100.0 : 0

        // Zone 1: Used / Total + 4-Segment Bar
        let z1 = NSRect(x: x0, y: 0, width: z1W - 6, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0, y: 0, width: z1W, height: rect.height)) {
            drawRollingNumeric(ctx: ctx, key: "inspector.ram.gb", text: String(format: "%.1f", metrics.memUsedGB), anchorX: z1.minX, y: 15.5, alignment: .left, size: 11.5, weight: .bold, color: green)
            drawText(String(format: "/%.0fG", metrics.memTotalGB), at: NSPoint(x: z1.minX + 33, y: 16.5), size: 9.0, weight: .medium, color: NSColor(calibratedWhite: 0.54, alpha: 1.0), mono: true)
            drawRollingNumeric(ctx: ctx, key: "inspector.ram.pct", text: String(format: "%.0f%%", pct), anchorX: z1.maxX, y: 16.0, alignment: .right, size: 10.0, weight: .bold, color: pct >= 85 ? coral : NSColor(calibratedWhite: 0.88, alpha: 1.0))

            let barRect = CGRect(x: z1.minX, y: 5.5, width: z1.width, height: 6.5)
            if dirtyRect.intersects(barRect) {
                let barPath = CGPath(roundedRect: barRect, cornerWidth: 3.25, cornerHeight: 3.25, transform: nil)
                ctx.saveGState()
                ctx.addPath(barPath)
                ctx.clip()
                ctx.setFillColor(NSColor(calibratedWhite: 0.15, alpha: 1.0).cgColor)
                ctx.fill(barRect)
                let cacheFrac = metrics.memTotalGB > 0 ? min(1.0, metrics.memCachedGB / metrics.memTotalGB) : 0
                var sx = barRect.minX
                for (frac, col) in [(CGFloat(metrics.memActiveFrac), green), (CGFloat(metrics.memWiredFrac), blue), (CGFloat(metrics.memCompressedFrac), amber), (CGFloat(cacheFrac), purple.withAlphaComponent(0.55))] {
                    let sw = max(0, min(barRect.maxX - sx, barRect.width * frac))
                    if sw > 0.5 {
                        ctx.setFillColor(col.cgColor)
                        ctx.fill(CGRect(x: sx, y: barRect.minY, width: sw, height: barRect.height))
                        sx += sw
                    }
                }
                ctx.restoreGState()
            }
            drawDivider(ctx: ctx, x: x0 + z1W - 2, height: rect.height)
        }

        // Zone 2: Detailed 3x2 Breakdown Grid (App, Wired, Compressed, Cached, Free, Swap)
        let z2 = NSRect(x: x0 + z1W + 5, y: 0, width: z2W - 11, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0 + z1W, y: 0, width: z2W, height: rect.height)) {
            let colW = z2.width / 3.0
            let freeGB = max(0, metrics.memTotalGB - metrics.memUsedGB)
            let items: [(Int, Int, String, String, NSColor)] = [
                (0, 0, "APP", String(format: "%.1fG", metrics.memAppGB), green),
                (0, 1, "WIR", String(format: "%.1fG", metrics.memWiredGB), blue),
                (1, 0, "CMP", String(format: "%.1fG", metrics.memCompressedGB), amber),
                (1, 1, "CCH", String(format: "%.1fG", metrics.memCachedGB), purple),
                (2, 0, "FRE", String(format: "%.1fG", freeGB), NSColor(calibratedWhite: 0.85, alpha: 1.0)),
                (2, 1, "SWP", String(format: "%.1fG", metrics.swapUsedGB), metrics.swapUsedGB > 0.05 ? coral : NSColor(calibratedWhite: 0.48, alpha: 1.0))
            ]
            for (col, row, tag, val, color) in items {
                let cx = z2.minX + CGFloat(col) * colW
                let y: CGFloat = (row == 0) ? 16.5 : 4.0
                ctx.saveGState()
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: CGRect(x: cx, y: y + 3.0, width: 4.5, height: 4.5))
                ctx.restoreGState()
                drawText(tag, at: NSPoint(x: cx + 7, y: y + 0.5), size: 7.8, weight: .semibold, color: NSColor(calibratedWhite: 0.54, alpha: 1.0), mono: true)
                drawText(val, at: NSPoint(x: cx + 31, y: y), size: 8.8, weight: .bold, color: color, mono: true)
            }
            drawDivider(ctx: ctx, x: x0 + z1W + z2W - 2, height: rect.height)
        }

        // Zone 3: Expanded 48s RAM History Graph
        let z3 = CGRect(x: x0 + z1W + z2W + 4, y: 3, width: z3W - 10, height: rect.height - 6)
        if dirtyRect.intersects(NSRect(x: x0 + z1W + z2W, y: 0, width: z3W, height: rect.height)) {
            let peakRAM = metrics.memHistory.max() ?? pct
            drawExpandedGraph(
                ctx: ctx,
                values: metrics.memHistory,
                maxValue: 100.0,
                rect: z3,
                strokeColor: green,
                fillAlpha: 0.26,
                guideFrac: 0.75,
                leftTag: "48s",
                rightTag: String(format: "PK %.0f%%", peakRAM)
            )
            drawDivider(ctx: ctx, x: x0 + z1W + z2W + z3W - 2, height: rect.height)
        }

        // Zone 4: Rightmost Top-3 RAM Processes
        let z4 = NSRect(x: x0 + z1W + z2W + z3W + 5, y: 0, width: max(80, z4W - 5), height: rect.height)
        if dirtyRect.intersects(z4) {
            let rows = topRAMProcesses.map { proc -> (name: String, value: String) in
                let v = proc.mb >= 1024 ? String(format: "%.1fG", proc.mb / 1024.0) : String(format: "%.0fM", proc.mb)
                return (name: proc.name, value: v)
            }
            drawTopProcessColumn(ctx: ctx, rect: z4, rows: rows, accent: green, emptyText: "No RAM procs")
        }
    }

    private struct ThermalFanPillRects {
        let auto: CGRect
        let fullBlast: CGRect
        let custom: CGRect
        let groupMinX: CGFloat
    }

    private func thermalFanPillRects(in boundsRect: NSRect) -> ThermalFanPillRects {
        let h = boundsRect.height
        let closeW: CGFloat = 28
        let closeMinX = boundsRect.width - 6 - closeW
        let rightEdge = closeMinX - 8.0
        let customW: CGFloat = 68.0
        let maxW: CGFloat = 46.0
        let autoW: CGFloat = 50.0
        let gap: CGFloat = 5.0
        let pillH: CGFloat = 22.0
        let pillY: CGFloat = (h - pillH) * 0.5

        let customRect = CGRect(x: rightEdge - customW, y: pillY, width: customW, height: pillH)
        let maxRect = CGRect(x: customRect.minX - gap - maxW, y: pillY, width: maxW, height: pillH)
        let autoRect = CGRect(x: maxRect.minX - gap - autoW, y: pillY, width: autoW, height: pillH)
        return ThermalFanPillRects(auto: autoRect, fullBlast: maxRect, custom: customRect, groupMinX: autoRect.minX)
    }

    private func drawFanControlPill(ctx: CGContext, rect: CGRect, title: String, active: Bool, pressed: Bool, accent: NSColor) {
        let path = CGPath(roundedRect: rect, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)
        ctx.saveGState()
        if active {
            let bot = accent.withAlphaComponent(pressed ? 0.42 : 0.24).cgColor
            let top = accent.withAlphaComponent(pressed ? 0.54 : 0.36).cgColor
            ctx.addPath(path)
            ctx.clip()
            if let grad = CGGradient(colorsSpace: Self.rgbColorSpace, colors: [bot, top] as CFArray, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.midX, y: rect.minY),
                    end: CGPoint(x: rect.midX, y: rect.maxY),
                    options: []
                )
            }
        } else {
            let bgAlpha: CGFloat = pressed ? 0.22 : 0.10
            ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: bgAlpha).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }
        ctx.restoreGState()

        ctx.saveGState()
        let strokeColor = active
            ? accent.withAlphaComponent(0.92).cgColor
            : NSColor(calibratedWhite: 1.0, alpha: pressed ? 0.42 : 0.20).cgColor
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(active ? 1.05 : 0.8)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        let textColor = active
            ? NSColor(calibratedWhite: 0.99, alpha: 1.0)
            : NSColor(calibratedWhite: 0.72, alpha: 1.0)
        let fontSize: CGFloat = 8.4
        let textW = measureTextWidth(title, size: fontSize, weight: .bold)
        let textY = opticalTextY(size: fontSize, weight: .bold, centeredAt: rect.midY)
        drawText(title, at: NSPoint(x: floor(rect.midX - textW * 0.5), y: textY), size: fontSize, weight: .bold, color: textColor)
    }

    // MARK: - 3. M2 Thermal & Fan Expanded Inspector (Die Avg/Peak + P/E/SoC Clusters + Temp Graph + Fan Gauge & Controls)
    private func drawThermalInspector(ctx: CGContext, rect: NSRect, accent: NSColor, dirtyRect: NSRect) {
        let w = rect.width
        let x0 = rect.minX
        let showFanControls = fanControlState.enabled && metrics.fanAvailable

        let z1W = floor(w * (showFanControls ? 0.175 : 0.195)) // Die Avg + Peak + Thermal State
        let z2W = floor(w * (showFanControls ? 0.220 : 0.245)) // P-Core / E-Core / SoC Cluster Temps
        let z3W = floor(w * (showFanControls ? 0.205 : 0.290)) // Thermal History Sparkline
        let z4W = w - z1W - z2W - z3W                          // Fan Telemetry Gauge (+ AUTO/MAX/CUSTOM when enabled)

        // Zone 1: Avg & Peak + Thermal State
        let z1 = NSRect(x: x0, y: 0, width: z1W - 6, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0, y: 0, width: z1W, height: rect.height)) {
            let avgStr = metrics.socTempC > 0 ? String(format: "%.0f°C", metrics.socTempC) : "--°C"
            drawRollingNumeric(ctx: ctx, key: "inspector.temp", text: avgStr, anchorX: z1.minX, y: 15.5, alignment: .left, size: 12, weight: .bold, color: accent)
            if metrics.socPeakTempC > 0 {
                drawTextRight(String(format: "PK %.0f°", metrics.socPeakTempC), rightX: z1.maxX, y: 16.5, size: 9.0, weight: .semibold, color: tempColor(for: metrics.socPeakTempC), mono: true)
            }

            let (stateLabel, stateColor): (String, NSColor) = {
                switch metrics.thermalStateRaw {
                case 0: return ("NOMINAL", NSColor(calibratedRed: 0.24, green: 0.88, blue: 0.56, alpha: 1.0))
                case 1: return ("FAIR", NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.22, alpha: 1.0))
                case 2: return ("SERIOUS", NSColor(calibratedRed: 0.99, green: 0.54, blue: 0.20, alpha: 1.0))
                default: return ("CRITICAL", NSColor(calibratedRed: 1.0, green: 0.30, blue: 0.30, alpha: 1.0))
                }
            }()
            drawText(stateLabel, at: NSPoint(x: z1.minX, y: 4.5), size: 8.2, weight: .bold, color: stateColor, mono: true)
            if metrics.batteryTempC > 0 {
                drawTextRight(String(format: "BAT %.0f°", metrics.batteryTempC), rightX: z1.maxX, y: 4.5, size: 8.2, weight: .medium, color: NSColor(calibratedWhite: 0.56, alpha: 1.0), mono: true)
            }
            drawDivider(ctx: ctx, x: x0 + z1W - 2, height: rect.height)
        }

        // Zone 2: Cluster Temps (P-Core, E-Core, SoC Die)
        let z2 = NSRect(x: x0 + z1W + 5, y: 0, width: z2W - 11, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0 + z1W, y: 0, width: z2W, height: rect.height)) {
            let clusters: [(String, Double)] = [
                ("P-CORE", metrics.pCoreTempC > 0 ? metrics.pCoreTempC : metrics.socPeakTempC),
                ("E-CORE", metrics.eCoreTempC > 0 ? metrics.eCoreTempC : metrics.socTempC),
                ("SoC DIE", metrics.socClusterTempC > 0 ? metrics.socClusterTempC : metrics.socTempC)
            ]
            let colGap: CGFloat = 6
            let colW = (z2.width - colGap * 2) / 3.0
            for (i, (label, t)) in clusters.enumerated() {
                let cx = z2.minX + CGFloat(i) * (colW + colGap)
                let col = tempColor(for: t)
                let tStr = t > 0 ? String(format: "%.0f°C", t) : "--"
                drawTextCentered(tStr, centerX: cx + colW / 2.0, y: 18.0, size: 9.0, weight: .bold, color: col, mono: true)
                let frac = t > 0 ? CGFloat(min(1.0, max(0.0, (t - 25.0) / 75.0))) : 0
                drawRoundedBar(ctx: ctx, rect: CGRect(x: cx, y: 11.5, width: colW, height: 4.5), fraction: frac, fillColor: col)
                drawTextCentered(label, centerX: cx + colW / 2.0, y: 1.5, size: 7.2, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0), mono: true)
            }
            drawDivider(ctx: ctx, x: x0 + z1W + z2W - 2, height: rect.height)
        }

        // Zone 3: Expanded Thermal History Graph
        let z3 = CGRect(x: x0 + z1W + z2W + 4, y: 3, width: z3W - 10, height: rect.height - 6)
        if dirtyRect.intersects(NSRect(x: x0 + z1W + z2W, y: 0, width: z3W, height: rect.height)) {
            let validTemps = metrics.tempHistory.filter { $0 > 0 }
            let minT = validTemps.min() ?? max(30, metrics.socTempC)
            let maxT = validTemps.max() ?? max(30, metrics.socTempC)
            drawExpandedGraph(
                ctx: ctx,
                values: metrics.tempHistory,
                minValue: 25.0,
                maxValue: 100.0,
                rect: z3,
                strokeColor: accent,
                fillAlpha: 0.25,
                guideFrac: (65.0 - 25.0) / 75.0,
                leftTag: validTemps.isEmpty ? "TEMP" : String(format: "LO %.0f°", minT),
                rightTag: validTemps.isEmpty ? nil : String(format: "HI %.0f°", maxT)
            )
            drawDivider(ctx: ctx, x: x0 + z1W + z2W + z3W - 2, height: rect.height)
        }

        // Zone 4: Fan Telemetry Gauge (+ AUTO / MAX / CUSTOM pills when opt-in Fan Control is enabled)
        let z4 = NSRect(x: x0 + z1W + z2W + z3W + 6, y: 0, width: max(100, z4W - 6), height: rect.height)
        if dirtyRect.intersects(z4) {
            let fanColor = metrics.fanRPM > 4500
                ? NSColor(calibratedRed: 1.0, green: 0.44, blue: 0.26, alpha: 1.0)
                : (metrics.fanRPM > 3200
                    ? NSColor(calibratedRed: 0.99, green: 0.68, blue: 0.24, alpha: 1.0)
                    : NSColor(calibratedRed: 0.56, green: 0.72, blue: 1.0, alpha: 1.0))

            if metrics.fanAvailable && showFanControls {
                let pills = thermalFanPillRects(in: bounds)
                let gaugeMaxX = pills.groupMinX - 10.0
                let gaugeW = max(90.0, gaugeMaxX - z4.minX)

                let fanPct = metrics.fanMaxRPM > 0 ? min(100, Int(round((metrics.fanRPM / metrics.fanMaxRPM) * 100.0))) : 0
                let rpmLabel = metrics.fanRPM < 100 ? "FAN 0" : String(format: "FAN %.0f", metrics.fanRPM)
                drawRollingNumeric(
                    ctx: ctx,
                    key: "inspector.fan.rpm",
                    text: rpmLabel,
                    anchorX: z4.minX,
                    y: 16.0,
                    alignment: .left,
                    size: 9.5,
                    weight: .bold,
                    color: metrics.fanRPM < 100 ? NSColor(calibratedWhite: 0.56, alpha: 1.0) : fanColor
                )
                drawTextRight("\(fanPct)%", rightX: gaugeMaxX, y: 16.0, size: 9.2, weight: .bold, color: fanColor, mono: true)

                let subLabel: String
                switch fanControlState.mode {
                case .auto:
                    subLabel = String(format: "MAX %.1fk", metrics.fanMaxRPM / 1000.0)
                case .fullBlast:
                    subLabel = "FULL"
                case .custom(let tg):
                    subLabel = String(format: "TGT %.1fk", tg / 1000.0)
                }
                let subW = measureTextWidth(subLabel, size: 7.8, weight: .semibold)
                let barW = max(44.0, gaugeW - subW - 8.0)
                let frac = metrics.fanMaxRPM > 0 ? CGFloat(min(1.0, max(0.0, metrics.fanRPM / metrics.fanMaxRPM))) : 0
                drawRoundedBar(ctx: ctx, rect: CGRect(x: z4.minX, y: 6.0, width: barW, height: 5.5), fraction: frac, fillColor: fanColor)
                drawTextRight(subLabel, rightX: gaugeMaxX, y: 4.0, size: 7.8, weight: .semibold, color: NSColor(calibratedWhite: 0.54, alpha: 1.0), mono: true)

                // Segmented tactile pills: AUTO · MAX · CUSTOM
                let autoAccent = NSColor(calibratedRed: 0.26, green: 0.82, blue: 0.98, alpha: 1.0)
                let maxAccent  = NSColor(calibratedRed: 1.00, green: 0.38, blue: 0.30, alpha: 1.0)
                let custAccent = NSColor(calibratedRed: 0.72, green: 0.54, blue: 1.00, alpha: 1.0)

                let isAuto = (fanControlState.mode == .auto)
                let isMax = (fanControlState.mode == .fullBlast)
                let isCustom: Bool = {
                    if case .custom = fanControlState.mode { return true }
                    return false
                }()

                drawFanControlPill(ctx: ctx, rect: pills.auto, title: "AUTO", active: isAuto, pressed: fanPressedPill == .auto, accent: autoAccent)
                drawFanControlPill(ctx: ctx, rect: pills.fullBlast, title: "MAX", active: isMax, pressed: fanPressedPill == .fullBlast, accent: maxAccent)
                drawFanControlPill(ctx: ctx, rect: pills.custom, title: "CUSTOM", active: isCustom, pressed: fanPressedPill == .custom, accent: custAccent)
            } else if metrics.fanAvailable {
                let fanPct = metrics.fanMaxRPM > 0 ? min(100, Int(round((metrics.fanRPM / metrics.fanMaxRPM) * 100.0))) : 0
                let rpmText = metrics.fanRPM < 100 ? "FAN 0 RPM (SILENT)" : String(format: "FAN %.0f RPM", metrics.fanRPM)
                drawText(rpmText, at: NSPoint(x: z4.minX, y: 16.0), size: 9.5, weight: .bold, color: metrics.fanRPM < 100 ? NSColor(calibratedWhite: 0.56, alpha: 1.0) : fanColor, mono: true)
                drawTextRight("\(fanPct)%", rightX: z4.maxX, y: 16.0, size: 9.5, weight: .bold, color: fanColor, mono: true)

                let barW = max(60, z4.width - 54)
                let frac = metrics.fanMaxRPM > 0 ? CGFloat(min(1.0, max(0.0, metrics.fanRPM / metrics.fanMaxRPM))) : 0
                drawRoundedBar(ctx: ctx, rect: CGRect(x: z4.minX, y: 6.0, width: barW, height: 6.0), fraction: frac, fillColor: fanColor)
                drawTextRight(String(format: "MAX %.1fk", metrics.fanMaxRPM / 1000.0), rightX: z4.maxX, y: 4.0, size: 8.0, weight: .medium, color: NSColor(calibratedWhite: 0.50, alpha: 1.0), mono: true)
            } else {
                drawText("FAN PASSIVE", at: NSPoint(x: z4.minX, y: 16.0), size: 9.5, weight: .bold, color: NSColor(calibratedWhite: 0.56, alpha: 1.0), mono: true)
                drawText("No active cooling fan detected", at: NSPoint(x: z4.minX, y: 4.5), size: 8.0, weight: .medium, color: NSColor(calibratedWhite: 0.42, alpha: 1.0))
            }
        }
    }

    // MARK: - 3b. Interactive Custom Fan RPM Slider HUD (1004x30pt — Matches Native OLED Slider Aesthetic)
    private struct FanSliderLayout {
        let backRect: CGRect
        let iconRect: CGRect
        let trackRect: CGRect
        let trackHitRect: CGRect
        let readoutRect: CGRect
        let autoRect: CGRect
        let closeRect: CGRect
    }

    private func fanSliderLayout(for rect: NSRect) -> FanSliderLayout {
        let h = rect.height
        let backRect = CGRect(x: 6.0, y: 4.0, width: 62.0, height: h - 8.0)
        let closeW: CGFloat = 28.0
        let closeRect = CGRect(x: rect.width - 6.0 - closeW, y: 3.0, width: closeW, height: h - 6.0)
        let autoW: CGFloat = 50.0
        let autoRect = CGRect(x: closeRect.minX - 6.0 - autoW, y: 4.0, width: autoW, height: h - 8.0)

        let readoutW: CGFloat = 86.0
        let readoutRect = CGRect(x: autoRect.minX - 12.0 - readoutW, y: 0, width: readoutW, height: h)

        let iconRect = CGRect(x: backRect.maxX + 14.0, y: 0, width: 22.0, height: h)
        let trackX = iconRect.maxX + 10.0
        let trackRight = readoutRect.minX - 14.0
        let trackW = max(120.0, trackRight - trackX)
        let trackRect = CGRect(x: trackX, y: (h - 9.0) * 0.5, width: trackW, height: 9.0)
        // Generous hit area across icon + matrix + right margin so taps near 1200 or 7200 RPM ALWAYS register!
        let trackHitRect = CGRect(x: backRect.maxX + 6.0, y: 0, width: max(120.0, readoutRect.minX - (backRect.maxX + 6.0)), height: h)

        return FanSliderLayout(
            backRect: backRect,
            iconRect: iconRect,
            trackRect: trackRect,
            trackHitRect: trackHitRect,
            readoutRect: readoutRect,
            autoRect: autoRect,
            closeRect: closeRect
        )
    }

    private func fanRPM(forX x: CGFloat, trackRect: CGRect) -> Double {
        let minR = fanControlState.minRPM > 0 ? fanControlState.minRPM : max(1000.0, metrics.fanMinRPM)
        let maxR = fanControlState.maxRPM > minR ? fanControlState.maxRPM : max(minR + 500.0, metrics.fanMaxRPM)
        let frac = max(0.0, min(1.0, Double((x - trackRect.minX) / max(1.0, trackRect.width))))
        let raw = minR + frac * (maxR - minR)
        if raw >= maxR - 25.0 { return maxR }
        if raw <= minR + 25.0 { return minR }
        return round(raw / 50.0) * 50.0
    }

    private func fanSliderAccent(fraction: CGFloat) -> NSColor {
        if fraction >= 0.85 {
            return NSColor(calibratedRed: 1.00, green: 0.42, blue: 0.30, alpha: 1.0)
        } else if fraction >= 0.62 {
            return NSColor(calibratedRed: 0.99, green: 0.66, blue: 0.24, alpha: 1.0)
        } else {
            return NSColor(calibratedRed: 0.56, green: 0.72, blue: 1.00, alpha: 1.0)
        }
    }

    private func drawFanSliderHUD(ctx: CGContext, dirtyRect: NSRect) {
        let layout = fanSliderLayout(for: bounds)
        let minR = fanControlState.minRPM > 0 ? fanControlState.minRPM : max(1000.0, metrics.fanMinRPM)
        let maxR = fanControlState.maxRPM > minR ? fanControlState.maxRPM : max(minR + 500.0, metrics.fanMaxRPM)
        let span = max(1.0, maxR - minR)
        let targetRPM = max(minR, min(maxR, fanSliderTargetRPM))
        let targetFrac = CGFloat(max(0.0, min(1.0, (targetRPM - minR) / span)))
        let actualFrac = CGFloat(max(0.0, min(1.0, (metrics.fanRPM - minR) / span)))
        let accent = fanSliderAccent(fraction: targetFrac)
        let thermAccent = tempColor(for: metrics.socTempC)

        // 1. Left Back Badge ("‹ THERM") — matches Inspector left badge language identically
        if dirtyRect.intersects(layout.backRect) {
            let pressed = (fanSliderPressedButton == .back)
            let path = CGPath(roundedRect: layout.backRect, cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(thermAccent.withAlphaComponent(pressed ? 0.32 : 0.18).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(thermAccent.withAlphaComponent(pressed ? 0.95 : 0.75).cgColor)
            ctx.setLineWidth(0.9)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            let sym = cachedTintedSymbol("chevron.left", pointSize: 8.5, color: thermAccent)
            let symW = sym?.size.width ?? 0
            let gap: CGFloat = sym != nil ? 3.5 : 0
            let title = "THERM"
            let titleW = measureTextWidth(title, size: 8.6, weight: .bold)
            let startX = floor(layout.backRect.midX - (symW + gap + titleW) * 0.5)
            if let sym = sym {
                let sz = sym.size
                sym.draw(in: NSRect(x: startX, y: layout.backRect.midY - sz.height * 0.5, width: sz.width, height: sz.height))
            }
            let ty = opticalTextY(size: 8.6, weight: .bold, centeredAt: layout.backRect.midY)
            drawText(title, at: NSPoint(x: startX + symW + gap, y: ty), size: 8.6, weight: .bold, color: thermAccent)
        }

        // 2. Live Spinning Turbine Fan Icon (rotation velocity physically coupled to RPM at 60 FPS!)
        if dirtyRect.intersects(layout.iconRect),
           let sym = cachedTintedSymbol("fan.fill", pointSize: 14.5, color: accent) {
            let sz = sym.size
            let angle: CGFloat = previewTimeOverride != nil ? -0.45 : fanSpinAngle
            ctx.saveGState()
            ctx.translateBy(x: layout.iconRect.midX, y: bounds.midY)
            ctx.rotate(by: angle)
            sym.draw(in: NSRect(x: -sz.width * 0.5, y: -sz.height * 0.5, width: sz.width, height: sz.height))
            ctx.restoreGState()
        }

        // 3. 60 FPS Aerodynamic Wind-Tunnel Micro-LED Matrix Scrubber (Ultrathink-inspired with RPM-coupled slipstream!)
        if dirtyRect.intersects(layout.trackHitRect) {
            drawFanTurbineMatrixScrubber(
                ctx: ctx,
                trackBounds: layout.trackRect,
                targetFrac: targetFrac,
                actualFrac: actualFrac,
                accent: accent,
                flowPhase: previewTimeOverride != nil ? 4.2 : fanFlowPhase,
                isDragging: fanSliderDragging
            )
        }

        // 4. Right-Hand 60 FPS Rolling Target RPM Readout + Subtle Actual RPM Subline
        if dirtyRect.intersects(layout.readoutRect) {
            let rpmText = String(format: "%.0f RPM", targetRPM)
            drawRollingNumeric(
                ctx: ctx,
                key: "fanslider.target",
                text: rpmText,
                anchorX: layout.readoutRect.maxX,
                y: 15.5,
                alignment: .right,
                size: 11.2,
                weight: .bold,
                color: accent
            )
            let actualText = String(format: "ACT %.0f", metrics.fanRPM)
            drawTextRight(actualText, rightX: layout.readoutRect.maxX, y: 4.5, size: 7.8, weight: .medium, color: NSColor(calibratedWhite: 0.50, alpha: 1.0), mono: true)
        }

        // 5. Quick AUTO Pill
        if dirtyRect.intersects(layout.autoRect) {
            let autoAccent = NSColor(calibratedRed: 0.26, green: 0.82, blue: 0.98, alpha: 1.0)
            drawFanControlPill(
                ctx: ctx,
                rect: layout.autoRect,
                title: "AUTO",
                active: fanControlState.mode == .auto,
                pressed: fanSliderPressedButton == .auto,
                accent: autoAccent
            )
        }

        // 6. Far-Right Close Button
        if dirtyRect.intersects(layout.closeRect) {
            drawMediaButton(ctx: ctx, rect: layout.closeRect, symbol: "xmark", pressed: fanSliderPressedButton == .close, accent: nil)
        }
    }

    /// 60 FPS Aerodynamic Wind-Tunnel Micro-LED Matrix Scrubber for Fan RPM:
    /// shares the exact Ultrathink 3-row micro-LED lattice & 2x-height glowing frontier cursor as the Media Scrubber,
    /// with fan-specific chevron slipstream gusts whose velocity scales live with RPM + a physical-RPM catch-up pulse!
    private func drawFanTurbineMatrixScrubber(
        ctx: CGContext,
        trackBounds: CGRect,
        targetFrac: CGFloat,
        actualFrac: CGFloat,
        accent: NSColor,
        flowPhase: Double,
        isDragging: Bool
    ) {
        let rows = 3
        let cell: CGFloat = isDragging ? 2.6 : 2.3
        let gapX: CGFloat = 1.45
        let gapY: CGFloat = isDragging ? 1.6 : 1.3
        let pitchX = cell + gapX
        let pitchY = cell + gapY

        let totalH = CGFloat(rows) * cell + CGFloat(rows - 1) * gapY
        let startY = floor((bounds.height - totalH) / 2.0)
        let cols = max(16, Int(floor((trackBounds.width + gapX) / pitchX)))
        let usedW = CGFloat(cols) * cell + CGFloat(cols - 1) * gapX
        let startX = trackBounds.minX + floor((trackBounds.width - usedW) / 2.0)
        let thumbX = startX + usedW * targetFrac
        let actualX = startX + usedW * actualFrac
        let showActualPulse = abs(actualFrac - targetFrac) > 0.025

        // Reuse the cached 5-stop iridescent RGB palette harmonized around our current thermal-airflow accent
        let accentKey = Self.quantizedColorKey(accent)
        if accentKey != cachedMatrixPaletteKey || cachedMatrixLitPalette.isEmpty {
            cachedMatrixPaletteKey = accentKey
            var baseH: CGFloat = 0.58, baseS: CGFloat = 0.72, baseV: CGFloat = 0.96, baseA: CGFloat = 1.0
            (accent.usingColorSpace(.deviceRGB) ?? accent).getHue(&baseH, saturation: &baseS, brightness: &baseV, alpha: &baseA)
            let hueShifts: [CGFloat] = [-0.075, -0.035, 0.0, 0.035, 0.075]
            cachedMatrixLitPalette = hueShifts.map { shift in
                var h = (baseH + shift).truncatingRemainder(dividingBy: 1.0)
                if h < 0 { h += 1.0 }
                let col = NSColor(calibratedHue: h, saturation: min(0.94, max(0.56, baseS + 0.06)), brightness: min(1.0, max(0.86, baseV + 0.04)), alpha: 1.0)
                let rgb = col.usingColorSpace(.deviceRGB) ?? col
                return (rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
            }
            let sparkCol = (NSColor(calibratedHue: baseH, saturation: 0.18, brightness: 1.0, alpha: 1.0).usingColorSpace(.deviceRGB) ?? .white)
            cachedMatrixSparkRGB = (sparkCol.redComponent, sparkCol.greenComponent, sparkCol.blueComponent)
        }
        let litPalette = cachedMatrixLitPalette
        let sparkRGB = cachedMatrixSparkRGB

        // Subtle OLED ambient slipstream under-glow behind the active airflow lattice
        let activeW = max(0, thumbX - startX)
        if activeW > 2.0 {
            let glowRect = CGRect(x: startX, y: startY - 1.2, width: activeW, height: totalH + 2.4)
            let glowPath = CGPath(roundedRect: glowRect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(accent.withAlphaComponent(isDragging ? 0.18 : 0.11).cgColor)
            ctx.addPath(glowPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Draw 3-row wind-tunnel micro-LED matrix (middle row leads outer rows -> crisp aerodynamic '>' gusts!)
        matrixDormantRectsScratch.removeAll(keepingCapacity: true)
        ctx.saveGState()
        let speedEnergyBoost = Double(targetFrac) * 0.16
        for col in 0..<cols {
            let cx = startX + CGFloat(col) * pitchX
            let cellMidX = cx + cell * 0.5
            let isLit = (cellMidX <= thumbX)
            let distToHead = thumbX - cellMidX
            let distToActual = abs(cellMidX - actualX)

            for row in 0..<rows {
                let cy = startY + CGFloat(row) * pitchY
                let cellRect = CGRect(x: cx, y: cy, width: cell, height: cell)
                // Aerodynamic chevron offset: center slipstream (row 1) leads top/bottom rows (0, 2)
                let chevronLag: Double = (row == 1) ? 0.0 : 0.92

                if isLit {
                    // Primary high-velocity directional slipstream gust + secondary vortex shimmer
                    let gust = sin(Double(col) * 0.42 - flowPhase - chevronLag)
                    let vortex = sin(Double(col) * 0.19 - flowPhase * 0.58 + Double(row) * 1.25)
                    let jetCore: Double = (row == 1) ? 0.10 : 0.0
                    let headBoost = (distToHead >= 0 && distToHead < 20.0) ? (1.0 - Double(distToHead / 20.0)) * 0.40 : 0.0
                    let dragBoost = isDragging ? 0.16 : 0.0

                    let energy = min(1.0, max(0.22, 0.48 + 0.28 * gust + 0.14 * vortex + jetCore + headBoost + dragBoost + speedEnergyBoost))

                    // Subtle hue shimmer along the slipstream
                    let hueWave = (sin(Double(col) * 0.18 - flowPhase * 0.45 - chevronLag * 0.6) + 1.0) * 0.5
                    let palIdx = min(litPalette.count - 1, max(0, Int(hueWave * Double(litPalette.count))))

                    // Bright slipstream crest sparks (more frequent at higher RPM!) + crisp leading edge
                    let sparkThreshold = 0.94 - Double(targetFrac) * 0.12
                    if (gust > sparkThreshold && vortex > 0.25) || (distToHead >= 0 && distToHead < 5.0) {
                        let a = CGFloat(min(1.0, energy + 0.22))
                        ctx.setFillColor(red: sparkRGB.0, green: sparkRGB.1, blue: sparkRGB.2, alpha: a)
                    } else if showActualPulse && distToActual < 3.0 {
                        // Subtle bright physical-RPM catch-up wavefront inside the lit matrix
                        ctx.setFillColor(red: sparkRGB.0, green: sparkRGB.1, blue: sparkRGB.2, alpha: 0.92)
                    } else {
                        let p = litPalette[palIdx]
                        ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: CGFloat(energy))
                    }
                    ctx.fill(cellRect)
                } else {
                    // Dormant standby matrix ahead of target with faint aerodynamic draft ripples + actual-RPM catch-up dot
                    if showActualPulse && distToActual < 3.0 {
                        let p = litPalette[2]
                        ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: 0.72)
                        ctx.fill(cellRect)
                    } else {
                        let draft = sin(Double(col) * 0.34 - flowPhase * 0.65 - chevronLag)
                        if draft > 0.78 {
                            let p = litPalette[2]
                            let ga = CGFloat(0.12 + (draft - 0.78) * 0.55)
                            ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: ga)
                            ctx.fill(cellRect)
                        } else {
                            matrixDormantRectsScratch.append(cellRect)
                        }
                    }
                }
            }
        }
        if !matrixDormantRectsScratch.isEmpty {
            let baseGray: CGFloat = isDragging ? 0.18 : 0.13
            ctx.setFillColor(red: baseGray, green: baseGray, blue: baseGray, alpha: 1.0)
            ctx.fill(matrixDormantRectsScratch)
        }
        ctx.restoreGState()

        // Glowing luminous frontier cursor (exact 2x matrix body height matching Media Scrubber!)
        let cursorW: CGFloat = isDragging ? 4.8 : 3.4
        let cursorH: CGFloat = isDragging ? 22.0 : 19.0
        let clampedX = min(startX + usedW - cursorW * 0.3, max(startX + cursorW * 0.3, thumbX))
        let cursorRect = CGRect(
            x: clampedX - cursorW / 2.0,
            y: bounds.height / 2.0 - cursorH / 2.0,
            width: cursorW,
            height: cursorH
        )
        let cursorPath = CGPath(roundedRect: cursorRect, cornerWidth: cursorW / 2.0, cornerHeight: cursorW / 2.0, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: isDragging ? 8.5 : 5.5, color: accent.withAlphaComponent(isDragging ? 0.95 : 0.75).cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.addPath(cursorPath)
        ctx.fillPath()
        ctx.restoreGState()
    }

    // MARK: - 4. Power & Battery Expanded Inspector (Sys/In/Batt Flow + 48s Watt Graph + Battery + Health/Cycles)
    private func drawPowerInspector(ctx: CGContext, rect: NSRect, accent: NSColor, dirtyRect: NSRect) {
        let w = rect.width
        let x0 = rect.minX
        let cyan = NSColor(calibratedRed: 0.28, green: 0.84, blue: 0.98, alpha: 1.0)
        let green = NSColor(calibratedRed: 0.24, green: 0.90, blue: 0.54, alpha: 1.0)
        let amber = NSColor(calibratedRed: 0.99, green: 0.68, blue: 0.24, alpha: 1.0)
        let red = NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.34, alpha: 1.0)

        let z1W = floor(w * 0.245) // Live Wattage Flow
        let z2W = floor(w * 0.320) // Expanded 48s Power Graph
        let z3W = floor(w * 0.230) // Battery % + Gauge + Time
        let z4W = w - z1W - z2W - z3W // Health / Cycles / V / Temp

        let sysColor = metrics.powerWatts >= 20 ? red : (metrics.powerWatts >= 12 ? amber : cyan)

        // Zone 1: Live Power Flow (SYS / IN / BATT / PD)
        let z1 = NSRect(x: x0, y: 0, width: z1W - 6, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0, y: 0, width: z1W, height: rect.height)) {
            drawText("SYS", at: NSPoint(x: z1.minX, y: 17.0), size: 8.2, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0))
            drawRollingNumeric(ctx: ctx, key: "inspector.power.sys", text: String(format: "%.1fW", metrics.powerWatts), anchorX: z1.minX + 24, y: 16.0, alignment: .left, size: 10.5, weight: .bold, color: sysColor)
            let inColor = metrics.isPluggedIn ? green : NSColor(calibratedWhite: 0.42, alpha: 1.0)
            drawRollingNumeric(ctx: ctx, key: "inspector.power.in", text: String(format: "%@ %.1fW", metrics.isPluggedIn ? "⚡IN" : "IN", metrics.chargerInWatts), anchorX: z1.maxX, y: 16.0, alignment: .right, size: 9.5, weight: .bold, color: inColor)

            if dirtyRect.intersects(NSRect(x: z1.minX, y: 0, width: z1.width, height: 14)) {
                let battFlowColor = metrics.batteryNetWatts >= 0.1 ? green : (metrics.batteryNetWatts <= -0.1 ? amber : NSColor(calibratedWhite: 0.55, alpha: 1.0))
                drawText(String(format: "BATT %+.1fW", metrics.batteryNetWatts), at: NSPoint(x: z1.minX, y: 4.0), size: 8.8, weight: .semibold, color: battFlowColor, mono: true)
                let adapterStr = metrics.isPluggedIn
                    ? (metrics.adapterMaxWatts > 0 ? "\(metrics.adapterMaxWatts)W PD" : "AC POWER")
                    : "ON BATT"
                drawTextRight(adapterStr, rightX: z1.maxX, y: 4.5, size: 8.2, weight: .semibold, color: NSColor(calibratedWhite: 0.58, alpha: 1.0), mono: true)
            }
            drawDivider(ctx: ctx, x: x0 + z1W - 2, height: rect.height)
        }

        // Zone 2: Expanded 48s Power Draw + Charger In Graph
        let z2 = CGRect(x: x0 + z1W + 4, y: 3, width: z2W - 10, height: rect.height - 6)
        if dirtyRect.intersects(NSRect(x: x0 + z1W, y: 0, width: z2W, height: rect.height)) {
            let peakDraw = metrics.powerHistory.max() ?? metrics.powerWatts
            let peakIn = metrics.isPluggedIn ? (metrics.chargerInHistory.max() ?? metrics.chargerInWatts) : 0
            let maxW = max(15.0, max(peakDraw, peakIn) * 1.15)
            drawExpandedGraph(
                ctx: ctx,
                values: metrics.powerHistory,
                secondaryValues: metrics.isPluggedIn ? metrics.chargerInHistory : nil,
                maxValue: maxW,
                rect: z2,
                strokeColor: sysColor,
                secondaryColor: green,
                fillAlpha: 0.25,
                guideFrac: 0.5,
                leftTag: "DRAW 48s",
                rightTag: String(format: "PK %.1fW", peakDraw),
                rightTagColor: sysColor
            )
            drawDivider(ctx: ctx, x: x0 + z1W + z2W - 2, height: rect.height)
        }

        // Zone 3: Battery Percentage + Wide Gauge + Time Remaining
        let z3 = NSRect(x: x0 + z1W + z2W + 6, y: 0, width: z3W - 12, height: rect.height)
        if dirtyRect.intersects(NSRect(x: x0 + z1W + z2W, y: 0, width: z3W, height: rect.height)) {
            let battColor = (metrics.batteryPercent <= 15 && !metrics.isPluggedIn) ? red : (metrics.isCharging ? green : NSColor(calibratedWhite: 0.88, alpha: 1.0))
            drawText("\(metrics.batteryPercent)%", at: NSPoint(x: z3.minX, y: 15.5), size: 11.5, weight: .bold, color: battColor, mono: true)
            let statusStr = metrics.isCharging ? "CHARGING" : (metrics.isPluggedIn ? "PLUGGED" : "BATTERY")
            drawText(statusStr, at: NSPoint(x: z3.minX + 38, y: 17.0), size: 8.0, weight: .semibold, color: NSColor(calibratedWhite: 0.56, alpha: 1.0))
            if let mins = metrics.minutesRemaining {
                let remStr = String(format: "%dh%02dm", mins / 60, mins % 60)
                drawTextRight(remStr, rightX: z3.maxX, y: 16.5, size: 8.8, weight: .bold, color: battColor, mono: true)
            }
            drawRoundedBar(ctx: ctx, rect: CGRect(x: z3.minX, y: 5.5, width: z3.width, height: 6.5), fraction: CGFloat(metrics.batteryPercent) / 100.0, fillColor: battColor)
            drawDivider(ctx: ctx, x: x0 + z1W + z2W + z3W - 2, height: rect.height)
        }

        // Zone 4: Battery Health, Cycles, Voltage & Battery Temp
        let z4 = NSRect(x: x0 + z1W + z2W + z3W + 6, y: 0, width: max(90, z4W - 6), height: rect.height)
        if dirtyRect.intersects(z4) {
            let healthStr = metrics.batteryHealthPct > 0 ? "HLTH \(metrics.batteryHealthPct)%" : "HLTH --"
            let healthColor = metrics.batteryHealthPct >= 85 ? green : (metrics.batteryHealthPct >= 75 ? accent : red)
            drawText(healthStr, at: NSPoint(x: z4.minX, y: 16.5), size: 8.8, weight: .bold, color: metrics.batteryHealthPct > 0 ? healthColor : NSColor(calibratedWhite: 0.52, alpha: 1.0), mono: true)
            let cycStr = metrics.batteryCycleCount > 0 ? "\(metrics.batteryCycleCount) CYC" : "-- CYC"
            drawTextRight(cycStr, rightX: z4.maxX, y: 16.5, size: 8.5, weight: .medium, color: NSColor(calibratedWhite: 0.70, alpha: 1.0), mono: true)

            let voltStr = metrics.batteryVoltageV > 0 ? String(format: "%.2fV", metrics.batteryVoltageV) : "--V"
            drawText(voltStr, at: NSPoint(x: z4.minX, y: 4.0), size: 8.8, weight: .semibold, color: cyan, mono: true)
            let btStr = metrics.batteryTempC > 0 ? String(format: "%.1f°C", metrics.batteryTempC) : "--°C"
            drawTextRight(btStr, rightX: z4.maxX, y: 4.0, size: 8.5, weight: .semibold, color: tempColor(for: metrics.batteryTempC), mono: true)
        }
    }

    // MARK: - 5. Network & Privacy Expanded Inspector (Down/Up + Dual Graph + Interface/Session Totals + Tunnel Pills)
    private func drawNetworkInspector(ctx: CGContext, rect: NSRect, accent: NSColor) {
        let w = rect.width
        let x0 = rect.minX
        let downColor = NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0)
        let upColor = NSColor(calibratedRed: 0.68, green: 0.54, blue: 0.99, alpha: 1.0)

        let z1W = floor(w * 0.220) // Live Down/Up + Peak
        let z2W = floor(w * 0.365) // Expanded Dual Sparkline
        let z3W = floor(w * 0.235) // Interface/IP + Session Totals
        let z4W = w - z1W - z2W - z3W // TS / VPN / Proxy Pills

        // Zone 1: Live Throughput + Peaks
        let z1 = NSRect(x: x0, y: 0, width: z1W - 6, height: rect.height)
        let peakDown = metrics.netDownHistory.max() ?? metrics.netDownBps
        let peakUp = metrics.netUpHistory.max() ?? metrics.netUpBps
        drawText("↓ " + formatSpeed(metrics.netDownBps), at: NSPoint(x: z1.minX, y: 16.0), size: 10.0, weight: .bold, color: downColor, mono: true)
        drawTextRight("PK " + formatSpeedCompact(peakDown), rightX: z1.maxX, y: 17.0, size: 8.0, weight: .medium, color: downColor.withAlphaComponent(0.65), mono: true)

        drawText("↑ " + formatSpeed(metrics.netUpBps), at: NSPoint(x: z1.minX, y: 4.0), size: 9.5, weight: .bold, color: upColor, mono: true)
        drawTextRight("PK " + formatSpeedCompact(peakUp), rightX: z1.maxX, y: 4.5, size: 8.0, weight: .medium, color: upColor.withAlphaComponent(0.65), mono: true)
        drawDivider(ctx: ctx, x: x0 + z1W - 2, height: rect.height)

        // Zone 2: Expanded Dual Down + Up History Graph
        let z2 = CGRect(x: x0 + z1W + 4, y: 3, width: z2W - 10, height: rect.height - 6)
        let maxBps = max(64.0 * 1024.0, max(peakDown, peakUp) * 1.15)
        drawExpandedGraph(
            ctx: ctx,
            values: metrics.netDownHistory,
            secondaryValues: metrics.netUpHistory,
            maxValue: maxBps,
            rect: z2,
            strokeColor: downColor,
            secondaryColor: upColor,
            fillAlpha: 0.25,
            guideFrac: 0.5,
            leftTag: "↓/↑ 36s",
            rightTag: formatSpeed(maxBps),
            rightTagColor: NSColor(calibratedWhite: 0.62, alpha: 1.0)
        )
        drawDivider(ctx: ctx, x: x0 + z1W + z2W - 2, height: rect.height)

        // Zone 3: Primary Interface / Local IP + Session Totals
        let z3 = NSRect(x: x0 + z1W + z2W + 6, y: 0, width: z3W - 12, height: rect.height)
        let ifLabel = metrics.primaryInterface.isEmpty ? "OFFLINE" : metrics.primaryInterface.uppercased()
        drawText(ifLabel, at: NSPoint(x: z3.minX, y: 16.5), size: 8.8, weight: .bold, color: metrics.primaryInterface.isEmpty ? NSColor.systemRed : downColor, mono: true)
        let ipLabel = metrics.localIPv4.isEmpty ? "No IPv4" : metrics.localIPv4
        drawTextRight(ipLabel, rightX: z3.maxX, y: 16.5, size: 8.8, weight: .medium, color: NSColor(calibratedWhite: 0.84, alpha: 1.0), mono: true)

        let sessDown = formatBytesCompact(metrics.sessionDownBytes)
        let sessUp = formatBytesCompact(metrics.sessionUpBytes)
        drawText("Σ ↓\(sessDown)", at: NSPoint(x: z3.minX, y: 4.0), size: 8.5, weight: .semibold, color: downColor.withAlphaComponent(0.85), mono: true)
        drawTextRight("↑\(sessUp)", rightX: z3.maxX, y: 4.0, size: 8.5, weight: .semibold, color: upColor.withAlphaComponent(0.85), mono: true)
        drawDivider(ctx: ctx, x: x0 + z1W + z2W + z3W - 2, height: rect.height)

        // Zone 4: Privacy & Tunnel Status Pills (TS / VPN / PRX)
        let z4 = NSRect(x: x0 + z1W + z2W + z3W + 6, y: 0, width: max(90, z4W - 6), height: rect.height)
        let pills: [(String, Bool, NSColor)] = [
            ("TS", metrics.tailscaleActive, NSColor(calibratedRed: 0.18, green: 0.86, blue: 0.56, alpha: 1.0)),
            ("VPN", metrics.vpnActive, NSColor(calibratedRed: 0.99, green: 0.74, blue: 0.20, alpha: 1.0)),
            ("PRX", metrics.proxyActive, NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0))
        ]
        let gap: CGFloat = 4
        let pillW = (z4.width - gap * 2) / 3.0
        for (i, (lbl, active, col)) in pills.enumerated() {
            let pr = CGRect(x: z4.minX + CGFloat(i) * (pillW + gap), y: 14.5, width: pillW, height: 12.5)
            let pPath = CGPath(roundedRect: pr, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor((active ? col.withAlphaComponent(0.24) : NSColor(calibratedWhite: 0.12, alpha: 1.0)).cgColor)
            ctx.addPath(pPath)
            ctx.fillPath()
            if active {
                ctx.setStrokeColor(col.withAlphaComponent(0.85).cgColor)
                ctx.setLineWidth(0.8)
                ctx.addPath(pPath)
                ctx.strokePath()
            }
            ctx.restoreGState()
            drawTextCentered(lbl, centerX: pr.midX, y: 16.0, size: 7.8, weight: .bold, color: active ? col : NSColor(calibratedWhite: 0.38, alpha: 1.0), mono: true)
        }

        let anyTunnel = metrics.tailscaleActive || metrics.vpnActive || metrics.proxyActive
        let statusTxt = anyTunnel ? "TUNNEL ACTIVE" : "DIRECT LINK"
        drawTextCentered(statusTxt, centerX: z4.midX, y: 3.0, size: 7.5, weight: .semibold, color: anyTunnel ? NSColor(calibratedRed: 0.20, green: 0.86, blue: 0.56, alpha: 0.9) : NSColor(calibratedWhite: 0.46, alpha: 1.0), mono: true)
    }

    // MARK: - 6. AI Coding Harness Expanded Inspector (Model · Context Window · Quotas · Cache % · Model Usage)
    private func drawAgentInspector(ctx: CGContext, rect: NSRect, accent: NSColor) {
        guard let harness = agentState.activeHarness else {
            drawTextCentered("No active coding agent session detected", centerX: rect.midX, y: 10.0, size: 10.0, weight: .medium, color: NSColor(calibratedWhite: 0.55, alpha: 1.0))
            return
        }
        let stats = agentState.statsByHarness[harness] ?? AgentSessionStats(harness: harness)

        let w = rect.width
        let x0 = rect.minX
        let green = NSColor(calibratedRed: 0.20, green: 0.86, blue: 0.56, alpha: 1.0)
        let amber = NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: 1.0)
        let red   = NSColor(calibratedRed: 1.00, green: 0.36, blue: 0.34, alpha: 1.0)
        let cyan  = NSColor(calibratedRed: 0.26, green: 0.82, blue: 0.99, alpha: 1.0)

        let z1W = floor(w * 0.205) // Active Model + Plan Tier + Activity State
        let z2W = floor(w * 0.220) // Context Window % + Fill Bar
        let z3W = floor(w * 0.275) // Live Quota / Rate Limits Remaining
        let z4W = w - z1W - z2W - z3W // Cache % + Session Tokens + Top 24h Models

        // Zone 1: Active Model, Plan Tier & Live State
        let z1 = NSRect(x: x0, y: 0, width: z1W - 6, height: rect.height)
        let modelDisplay = truncateText(stats.modelName.isEmpty ? harness.displayName : stats.modelName, maxWidth: z1.width, size: 10.0, weight: .bold)
        drawText(modelDisplay, at: NSPoint(x: z1.minX, y: 16.0), size: 10.0, weight: .bold, color: .white)

        let (stateLabel, stateColor): (String, NSColor) = {
            switch stats.activityState {
            case .working: return ("● WORKING", green)
            case .waiting: return ("✦ WAITING", amber)
            case .idle:    return ("● ACTIVE", NSColor(calibratedWhite: 0.58, alpha: 1.0))
            }
        }()
        drawText(stateLabel, at: NSPoint(x: z1.minX, y: 4.0), size: 8.2, weight: .bold, color: stateColor, mono: true)
        drawTextRight(stats.planBadge, rightX: z1.maxX, y: 4.0, size: 8.0, weight: .semibold, color: accent.withAlphaComponent(0.90), mono: true)
        drawDivider(ctx: ctx, x: x0 + z1W - 2, height: rect.height)

        // Zone 2: Context Window Usage Bar
        let z2 = NSRect(x: x0 + z1W + 5, y: 0, width: z2W - 11, height: rect.height)
        let ctxPct = stats.contextUsedPct
        let ctxColor = ctxPct >= 85 ? red : (ctxPct >= 60 ? amber : green)
        drawText("CTX", at: NSPoint(x: z2.minX, y: 17.0), size: 8.0, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0), mono: true)
        drawText("\(ctxPct)%", at: NSPoint(x: z2.minX + 24, y: 16.0), size: 10.5, weight: .bold, color: ctxColor, mono: true)
        let ctxDetail: String
        if stats.contextWindowSize > 0 {
            ctxDetail = "\(AgentHarnessMonitor.formatTokens(stats.contextUsedTokens))/\(AgentHarnessMonitor.formatTokens(stats.contextWindowSize))"
        } else {
            ctxDetail = "--"
        }
        drawTextRight(ctxDetail, rightX: z2.maxX, y: 16.5, size: 8.4, weight: .medium, color: NSColor(calibratedWhite: 0.72, alpha: 1.0), mono: true)
        drawRoundedBar(ctx: ctx, rect: CGRect(x: z2.minX, y: 5.5, width: z2.width, height: 6.5), fraction: CGFloat(ctxPct) / 100.0, fillColor: ctxColor)
        drawDivider(ctx: ctx, x: x0 + z1W + z2W - 2, height: rect.height)

        // Zone 3: Remaining Rate-Limit Quotas (2 crisp aligned rows, high % = green, low % = red)
        let z3 = NSRect(x: x0 + z1W + z2W + 5, y: 0, width: z3W - 11, height: rect.height)
        if !stats.quotas.isEmpty {
            let rows = Array(stats.quotas.prefix(2))
            let rowYs: [CGFloat] = rows.count == 1 ? [10.0] : [16.5, 4.0]
            let rightFont = Self.cachedFont(size: 8.2, weight: .bold, mono: true)
            let rightStrings = rows.map { $0.resetText.isEmpty ? "\($0.remainingPct)%" : "\($0.remainingPct)% \($0.resetText)" }
            let maxRightW = rightStrings.map { ($0 as NSString).size(withAttributes: [.font: rightFont]).width }.max() ?? 42
            let barX = z3.minX + 34
            let barW = max(28, z3.maxX - barX - maxRightW - 6)
            for (idx, q) in rows.enumerated() {
                let y = rowYs[idx]
                let qColor = q.remainingPct < 15 ? red : (q.remainingPct < 40 ? amber : green)
                drawText(q.label, at: NSPoint(x: z3.minX, y: y + 0.5), size: 8.2, weight: .bold, color: NSColor(calibratedWhite: 0.72, alpha: 1.0), mono: true)
                drawRoundedBar(ctx: ctx, rect: CGRect(x: barX, y: y + 2.5, width: barW, height: 5.0), fraction: CGFloat(q.remainingPct) / 100.0, fillColor: qColor)
                drawTextRight(rightStrings[idx], rightX: z3.maxX, y: y, size: 8.2, weight: .bold, color: qColor, mono: true)
            }
        } else {
            drawText("QUOTA", at: NSPoint(x: z3.minX, y: 16.5), size: 8.2, weight: .semibold, color: NSColor(calibratedWhite: 0.52, alpha: 1.0), mono: true)
            drawTextRight("24h \(AgentHarnessMonitor.formatTokens(stats.dayTotalTokens))", rightX: z3.maxX, y: 16.0, size: 9.2, weight: .bold, color: accent, mono: true)
            drawText("Awaiting statusLine quota sync", at: NSPoint(x: z3.minX, y: 4.5), size: 7.8, weight: .medium, color: NSColor(calibratedWhite: 0.45, alpha: 1.0))
        }
        drawDivider(ctx: ctx, x: x0 + z1W + z2W + z3W - 2, height: rect.height)

        // Zone 4: Cache %, Session Usage & Top 24h Model Breakdown
        let z4 = NSRect(x: x0 + z1W + z2W + z3W + 5, y: 0, width: max(120, z4W - 5), height: rect.height)
        let hasModels = !stats.topModels.isEmpty
        let leftW: CGFloat = hasModels ? floor(z4.width * 0.52) : z4.width
        let leftR = NSRect(x: z4.minX, y: 0, width: leftW - (hasModels ? 5 : 0), height: rect.height)

        // Cache % + Turns / Cost
        let cacheColor = stats.cacheHitPct >= 70 ? cyan : (stats.cacheHitPct >= 40 ? accent : NSColor(calibratedWhite: 0.72, alpha: 1.0))
        drawText("CACHE \(stats.cacheHitPct)%", at: NSPoint(x: leftR.minX, y: 16.0), size: 9.0, weight: .bold, color: cacheColor, mono: true)
        let metaRight: String
        if let cost = stats.sessionCostUSD, cost > 0 {
            metaRight = String(format: "$%.2f", cost)
        } else {
            metaRight = "\(stats.sessionTurns)t"
        }
        drawTextRight(metaRight, rightX: leftR.maxX, y: 16.5, size: 8.5, weight: .semibold, color: NSColor(calibratedWhite: 0.76, alpha: 1.0), mono: true)

        let ioText = "IN \(AgentHarnessMonitor.formatTokens(stats.sessionInputTokens)) · OUT \(AgentHarnessMonitor.formatTokens(stats.sessionOutputTokens))"
        drawText(truncateText(ioText, maxWidth: leftR.width, size: 8.0, weight: .medium), at: NSPoint(x: leftR.minX, y: 4.0), size: 8.0, weight: .medium, color: NSColor(calibratedWhite: 0.66, alpha: 1.0), mono: true)

        if hasModels {
            drawDivider(ctx: ctx, x: z4.minX + leftW - 1, height: rect.height)
            let rightR = NSRect(x: z4.minX + leftW + 4, y: 0, width: max(50, z4.maxX - (z4.minX + leftW + 4)), height: rect.height)
            let ys: [CGFloat] = [20.0, 10.5, 1.0]
            let maxNameW = max(36, rightR.width - 36)
            for (i, row) in stats.topModels.prefix(3).enumerated() {
                let y = ys[i]
                let nCol = NSColor(calibratedWhite: i == 0 ? 0.90 : 0.66, alpha: 1.0)
                let vCol = i == 0 ? accent : accent.withAlphaComponent(0.75)
                drawText(truncateText(row.model, maxWidth: maxNameW, size: 7.8, weight: i == 0 ? .semibold : .medium), at: NSPoint(x: rightR.minX, y: y), size: 7.8, weight: i == 0 ? .semibold : .medium, color: nCol)
                drawTextRight(AgentHarnessMonitor.formatTokens(row.tokens), rightX: rightR.maxX, y: y, size: 7.8, weight: .bold, color: vCol, mono: true)
            }
        }
    }

    private func formatBytesCompact(_ bytes: UInt64) -> String {
        let d = Double(bytes)
        if d >= 1024 * 1024 * 1024 {
            return String(format: "%.1fGB", d / (1024 * 1024 * 1024))
        } else if d >= 1024 * 1024 {
            return String(format: "%.0fMB", d / (1024 * 1024))
        } else if d >= 1024 {
            return String(format: "%.0fKB", d / 1024)
        } else {
            return "\(bytes)B"
        }
    }

    // MARK: - Full-Width Gentle Breathing Amber Flash (Coding Agent Turn Complete)
    private func drawAgentAmberFlash(ctx: CGContext, agent: String, elapsed: TimeInterval) {
        let duration: Double = 3.2
        let t = min(duration, max(0, elapsed))

        // Sustained 3-second envelope: smooth 0.25s ease-in, 2.5s luminous gentle pulse, 0.45s ease-out
        let envelope: Double
        if t < 0.25 {
            envelope = t / 0.25
        } else if t > 2.75 {
            envelope = max(0.0, (duration - t) / 0.45)
        } else {
            envelope = 1.0
        }
        // Gentle breathing modulation between 0.62 and 1.0 during the sustained window
        let wave = 0.81 + 0.19 * sin(.pi * 2.0 * (t - 0.25) / 1.25 - .pi / 2.0)
        let intensity = CGFloat(envelope * wave)

        // Warm OLED amber gradient across full 1004x30pt width
        let edgeAmber = NSColor(calibratedRed: 0.92, green: 0.46, blue: 0.04, alpha: 0.72 * intensity).cgColor
        let midAmber  = NSColor(calibratedRed: 0.99, green: 0.68, blue: 0.12, alpha: 0.92 * intensity).cgColor

        ctx.saveGState()
        if let grad = CGGradient(colorsSpace: Self.rgbColorSpace, colors: [edgeAmber, midAmber, edgeAmber] as CFArray, locations: [0.0, 0.5, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: bounds.minX, y: bounds.midY),
                end: CGPoint(x: bounds.maxX, y: bounds.midY),
                options: []
            )
        }

        // Subtle luminous top hairline
        ctx.setFillColor(NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.50, alpha: 0.90 * intensity).cgColor)
        ctx.fill(CGRect(x: 0, y: bounds.height - 1.5, width: bounds.width, height: 1.5))
        ctx.restoreGState()

        // Crisp centered pill label so you immediately know which harness is waiting
        let label = "✦  \(agent.uppercased()) WAITING FOR YOUR TURN"
        let textW = measureTextWidth(label, size: 10, weight: .bold)
        let pillW: CGFloat = min(bounds.width - 40, max(248, ceil(textW) + 28))
        let pillRect = CGRect(x: bounds.midX - pillW / 2.0, y: 5, width: pillW, height: 20)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.60 * CGFloat(envelope)).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.restoreGState()

        let textColor = NSColor(calibratedRed: 1.0, green: 0.90, blue: 0.65, alpha: CGFloat(envelope))
        drawTextCentered(label, centerX: bounds.midX, y: 8.5, size: 10, weight: .bold, color: textColor)
    }

    // MARK: - Full-Width Command / Build Completion Flash (Emerald = OK, Coral = Failed)
    private func drawCommandCompletionFlash(ctx: CGContext, ok: Bool, command: String, duration: String, elapsed: TimeInterval) {
        let totalDuration: Double = 3.0
        let t = min(totalDuration, max(0, elapsed))

        let envelope: Double
        if t < 0.22 {
            envelope = t / 0.22
        } else if t > 2.55 {
            envelope = max(0.0, (totalDuration - t) / 0.45)
        } else {
            envelope = 1.0
        }
        let wave = 0.82 + 0.18 * sin(.pi * 2.0 * (t - 0.22) / 1.15 - .pi / 2.0)
        let intensity = CGFloat(envelope * wave)

        let edgeColor: CGColor
        let midColor: CGColor
        let hairlineColor: CGColor
        let textColor: NSColor
        if ok {
            edgeColor = NSColor(calibratedRed: 0.05, green: 0.60, blue: 0.36, alpha: 0.72 * intensity).cgColor
            midColor  = NSColor(calibratedRed: 0.14, green: 0.86, blue: 0.54, alpha: 0.92 * intensity).cgColor
            hairlineColor = NSColor(calibratedRed: 0.56, green: 1.0, blue: 0.80, alpha: 0.92 * intensity).cgColor
            textColor = NSColor(calibratedRed: 0.76, green: 1.0, blue: 0.88, alpha: CGFloat(envelope))
        } else {
            edgeColor = NSColor(calibratedRed: 0.78, green: 0.12, blue: 0.16, alpha: 0.76 * intensity).cgColor
            midColor  = NSColor(calibratedRed: 0.98, green: 0.28, blue: 0.26, alpha: 0.94 * intensity).cgColor
            hairlineColor = NSColor(calibratedRed: 1.0, green: 0.64, blue: 0.60, alpha: 0.92 * intensity).cgColor
            textColor = NSColor(calibratedRed: 1.0, green: 0.80, blue: 0.78, alpha: CGFloat(envelope))
        }

        ctx.saveGState()
        if let grad = CGGradient(colorsSpace: Self.rgbColorSpace, colors: [edgeColor, midColor, edgeColor] as CFArray, locations: [0.0, 0.5, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: bounds.minX, y: bounds.midY),
                end: CGPoint(x: bounds.maxX, y: bounds.midY),
                options: []
            )
        }
        ctx.setFillColor(hairlineColor)
        ctx.fill(CGRect(x: 0, y: bounds.height - 1.5, width: bounds.width, height: 1.5))
        ctx.restoreGState()

        let cleanCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmdLabel = cleanCmd.isEmpty ? "COMMAND" : String(cleanCmd.prefix(34)).uppercased()
        let statusWord = ok ? "DONE" : "FAILED"
        let icon = ok ? "✓" : "✕"
        let durSuffix = duration.isEmpty ? "" : "  ·  \(duration)"
        let label = "\(icon)  \(cmdLabel) \(statusWord)\(durSuffix)"

        let textW = measureTextWidth(label, size: 10, weight: .bold)
        let pillW: CGFloat = min(bounds.width - 40, max(220, ceil(textW) + 30))
        let pillRect = CGRect(x: bounds.midX - pillW / 2.0, y: 5, width: pillW, height: 20)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.62 * CGFloat(envelope)).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.restoreGState()

        drawTextCentered(label, centerX: bounds.midX, y: 8.5, size: 10, weight: .bold, color: textColor)
    }

    private func micRequestFlashUnmuteRect(in rect: NSRect) -> CGRect {
        let btnW: CGFloat = 96.0
        return CGRect(x: rect.maxX - btnW - 4.0, y: 3.0, width: btnW, height: rect.height - 6.0)
    }

    // MARK: - Full-Width Mic-Requested-While-Muted OLED Alert (With Right-Edge 1-Tap UNMUTE Pill)
    private func drawMicRequestFlash(ctx: CGContext, appName: String, elapsed: TimeInterval) {
        let totalDuration: Double = 3.5
        let t = min(totalDuration, max(0, elapsed))

        // Smooth Apple cubic ease-in / ease-out envelope
        let env: CGFloat
        if t < 0.24 {
            let u = t / 0.24
            env = CGFloat(1.0 - pow(1.0 - u, 3.0))
        } else if t > totalDuration - 0.42 {
            let u = max(0.0, (totalDuration - t) / 0.42)
            env = CGFloat(u * u * (3.0 - 2.0 * u))
        } else {
            env = 1.0
        }
        let pulse = CGFloat(0.84 + 0.16 * sin(.pi * 2.0 * max(0.0, t - 0.24) / 1.15 - .pi / 2.0))
        let glow = env * pulse

        let btnRect = micRequestFlashUnmuteRect(in: bounds)
        let alertAreaW = max(180.0, btnRect.minX - 10.0)
        let alertCenterX = alertAreaW * 0.5

        // 1. Rich OLED dark-crimson ambient glow (deep edges, luminous crimson heart centered behind capsule)
        let edgeBg = NSColor(calibratedRed: 0.26, green: 0.03, blue: 0.05, alpha: 0.94 * glow).cgColor
        let midBg  = NSColor(calibratedRed: 0.62, green: 0.09, blue: 0.11, alpha: 0.96 * glow).cgColor
        let peakBg = NSColor(calibratedRed: 0.84, green: 0.16, blue: 0.16, alpha: 0.96 * glow).cgColor
        ctx.saveGState()
        if let grad = CGGradient(
            colorsSpace: Self.rgbColorSpace,
            colors: [edgeBg, midBg, peakBg, midBg, edgeBg] as CFArray,
            locations: [0.0, 0.26, 0.46, 0.72, 1.0]
        ) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: bounds.minX, y: bounds.midY),
                end: CGPoint(x: bounds.maxX, y: bounds.midY),
                options: []
            )
        }
        // Subtle 1pt crimson specular top shimmer fading cleanly to 0 before the right-edge UNMUTE button
        let clearCoral = NSColor(calibratedRed: 1.0, green: 0.48, blue: 0.46, alpha: 0.0).cgColor
        let brightCoral = NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.52, alpha: 0.72 * glow).cgColor
        if let topGrad = CGGradient(
            colorsSpace: Self.rgbColorSpace,
            colors: [clearCoral, brightCoral, clearCoral] as CFArray,
            locations: [0.0, 0.45, 1.0]
        ) {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: bounds.height - 1.0, width: max(1.0, btnRect.minX - 8.0), height: 1.0))
            ctx.drawLinearGradient(
                topGrad,
                start: CGPoint(x: 0, y: bounds.height - 0.5),
                end: CGPoint(x: max(1.0, btnRect.minX - 8.0), y: bounds.height - 0.5),
                options: []
            )
            ctx.restoreGState()
        }
        ctx.restoreGState()

        // 2. Centered Dark-Glass OLED Alert Capsule (guaranteed balanced padding & automatic ellipsis for long names)
        let titleSize: CGFloat = 9.5
        let badgeSize: CGFloat = 8.5
        let suffixMain = " WANTS MIC"
        let badgeText = "OS MUTED"

        let micSymColor = NSColor(calibratedRed: 1.0, green: 0.44, blue: 0.40, alpha: 1.0)
        let micSym = cachedTintedSymbol("mic.slash.fill", pointSize: 10.5, color: micSymColor)
        let symW = micSym?.size.width ?? 0
        let symGap: CGFloat = micSym != nil ? 6.5 : 0
        let badgeGap: CGFloat = 8.5
        let badgePadX: CGFloat = 6.5
        let badgeTextW = measureTextWidth(badgeText, size: badgeSize, weight: .bold)
        let badgeW = ceil(badgeTextW) + badgePadX * 2.0
        let capsulePadX: CGFloat = 14.0
        let maxCapsuleW = max(180.0, alertAreaW - 24.0)
        let maxMainTextW = max(80.0, maxCapsuleW - capsulePadX * 2.0 - symW - symGap - badgeGap - badgeW)

        let rawApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        var appPart = (rawApp.isEmpty ? "APP" : rawApp).uppercased()
        var mainText = appPart + suffixMain
        var mainW = measureTextWidth(mainText, size: titleSize, weight: .bold)
        if mainW > maxMainTextW {
            while appPart.count > 3 {
                appPart.removeLast()
                mainText = appPart + "…" + suffixMain
                mainW = measureTextWidth(mainText, size: titleSize, weight: .bold)
                if mainW <= maxMainTextW { break }
            }
        }

        let contentW = symW + symGap + mainW + badgeGap + badgeW
        let pillW = min(maxCapsuleW, ceil(contentW) + capsulePadX * 2.0)
        let pillRect = CGRect(
            x: floor(alertCenterX - pillW * 0.5),
            y: 3.5,
            width: pillW,
            height: bounds.height - 7.0
        )
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillRect.height * 0.5, cornerHeight: pillRect.height * 0.5, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedRed: 0.05, green: 0.02, blue: 0.02, alpha: 0.80 * env).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.54, blue: 0.50, alpha: 0.34 * env).cgColor)
        ctx.setLineWidth(0.85)
        ctx.addPath(pillPath)
        ctx.strokePath()
        ctx.restoreGState()

        let startX = floor(pillRect.midX - contentW * 0.5)
        if let sym = micSym {
            let sz = sym.size
            sym.draw(
                in: NSRect(x: startX, y: pillRect.midY - sz.height * 0.5, width: sz.width, height: sz.height),
                from: .zero,
                operation: .sourceOver,
                fraction: env
            )
        }
        let mainY = opticalTextY(size: titleSize, weight: .bold, centeredAt: pillRect.midY)
        drawText(
            mainText,
            at: NSPoint(x: startX + symW + symGap, y: mainY),
            size: titleSize,
            weight: .bold,
            color: NSColor(calibratedRed: 1.0, green: 0.94, blue: 0.93, alpha: env)
        )

        // Crisp inner "OS MUTED" status chip inside the capsule
        let badgeRect = CGRect(
            x: startX + symW + symGap + mainW + badgeGap,
            y: pillRect.midY - 7.5,
            width: badgeW,
            height: 15.0
        )
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 7.5, cornerHeight: 7.5, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedRed: 1.0, green: 0.28, blue: 0.26, alpha: 0.26 * env).cgColor)
        ctx.addPath(badgePath)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.44, blue: 0.40, alpha: 0.62 * env).cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(badgePath)
        ctx.strokePath()
        ctx.restoreGState()

        let badgeY = opticalTextY(size: badgeSize, weight: .bold, centeredAt: badgeRect.midY)
        drawText(
            badgeText,
            at: NSPoint(x: floor(badgeRect.midX - badgeTextW * 0.5), y: badgeY),
            size: badgeSize,
            weight: .bold,
            color: NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.75, alpha: env)
        )

        // 3. Tactile Right-Edge Emerald UNMUTE Button (same far-right corner as persistent MUTED pill!)
        let btnPath = CGPath(roundedRect: btnRect, cornerWidth: 7.5, cornerHeight: 7.5, transform: nil)
        let emerald = NSColor(calibratedRed: 0.20, green: 0.90, blue: 0.56, alpha: 1.0)
        ctx.saveGState()
        ctx.addPath(btnPath)
        ctx.clip()
        let btnBot = NSColor(calibratedRed: 0.03, green: 0.14, blue: 0.08, alpha: 0.94 * env).cgColor
        let btnTop = NSColor(calibratedRed: 0.08, green: 0.28, blue: 0.17, alpha: 0.96 * env).cgColor
        if let btnGrad = CGGradient(colorsSpace: Self.rgbColorSpace, colors: [btnBot, btnTop] as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                btnGrad,
                start: CGPoint(x: btnRect.midX, y: btnRect.minY),
                end: CGPoint(x: btnRect.midX, y: btnRect.maxY),
                options: []
            )
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(emerald.withAlphaComponent(0.92 * env).cgColor)
        ctx.setLineWidth(1.15)
        ctx.addPath(btnPath)
        ctx.strokePath()
        ctx.restoreGState()

        let unmuteSize: CGFloat = 9.0
        let unmuteSym = cachedTintedSymbol("mic.fill", pointSize: 10.5, color: emerald)
        let unmuteW = measureTextWidth("UNMUTE", size: unmuteSize, weight: .bold)
        let uSymW = unmuteSym?.size.width ?? 0
        let uGap: CGFloat = unmuteSym != nil ? 5.0 : 0
        let uContentW = uSymW + uGap + unmuteW
        let uStart = floor(btnRect.midX - uContentW * 0.5)
        if let uSym = unmuteSym {
            let sz = uSym.size
            uSym.draw(
                in: NSRect(x: uStart, y: btnRect.midY - sz.height * 0.5, width: sz.width, height: sz.height),
                from: .zero,
                operation: .sourceOver,
                fraction: env
            )
        }
        let uY = opticalTextY(size: unmuteSize, weight: .bold, centeredAt: btnRect.midY)
        drawText(
            "UNMUTE",
            at: NSPoint(x: uStart + uSymW + uGap, y: uY),
            size: unmuteSize,
            weight: .bold,
            color: NSColor(calibratedRed: 0.86, green: 1.0, blue: 0.92, alpha: env)
        )
    }

    // MARK: - 60 FPS Rotating AirPods Pro 2 Battery Toast (iOS-Style Dynamic Island OLED Card)
    private func airPodsToastCardRect(name: String, battery: BluetoothBatteryInfo?) -> CGRect {
        let nameW = measureTextWidth(String(name.prefix(24)), size: 10.5, weight: .semibold)
        var chipsCount = 0
        if let b = battery {
            if b.left != nil { chipsCount += 1 }
            if b.right != nil { chipsCount += 1 }
            if b.caseLevel != nil { chipsCount += 1 }
            if chipsCount == 0 && b.main != nil { chipsCount = 1 }
        }
        let animSlotW: CGFloat = 68.0
        let chipsW: CGFloat = chipsCount > 0 ? (CGFloat(chipsCount) * 74.0 + 14.0) : 0.0
        let cardW = min(bounds.width - 24.0, max(280.0, animSlotW + max(108.0, nameW) + chipsW + 26.0))
        return CGRect(x: floor((bounds.width - cardW) / 2.0), y: 1.0, width: cardW, height: bounds.height - 2.0)
    }

    private func drawAirPodsBatteryToast(ctx: CGContext, name: String, battery: BluetoothBatteryInfo?, elapsed: TimeInterval, duration: TimeInterval, dirtyRect: NSRect) {
        let fullCardRect = airpodsToastCardRectCached.width > 10 ? airpodsToastCardRectCached : airPodsToastCardRect(name: name, battery: battery)
        let inDur: TimeInterval = 0.34
        let outDur: TimeInterval = 0.36
        let clampedElapsed = max(0.0, elapsed)

        @inline(__always)
        func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> CGFloat {
            let t = min(1.0, max(0.0, (x - edge0) / max(0.0001, edge1 - edge0)))
            return CGFloat(t * t * (3.0 - 2.0 * t))
        }

        // Compute fluid Dynamic Island expansion progress (0.0 = collapsed pill / home visible, 1.0 = full toast)
        let morphFrac: CGFloat
        let isExiting: Bool
        if clampedElapsed < inDur {
            isExiting = false
            let p = clampedElapsed / inDur
            morphFrac = CGFloat(1.0 - pow(1.0 - p, 3.4))
        } else if clampedElapsed > (duration - outDur) {
            isExiting = true
            let p = min(1.0, max(0.0, (clampedElapsed - (duration - outDur)) / outDur))
            let eased = 1.0 - pow(1.0 - p, 3.0)
            morphFrac = CGFloat(1.0 - eased)
        } else {
            isExiting = false
            morphFrac = 1.0
        }

        let mf = Double(morphFrac)

        // 1. Underlying screen smoothly recedes on entrance and settles cleanly back to 100% on exit (zero jump!)
        if let backdrop = airpodsToastBackdrop, morphFrac < 0.995 {
            let bgAlpha: CGFloat = isExiting
                ? (1.0 - smoothstep(0.16, 0.90, mf))
                : (1.0 - smoothstep(0.0, 0.78, mf))
            let bgScaleX: CGFloat = isExiting
                ? (1.0 - 0.025 * smoothstep(0.14, 1.0, mf))
                : (1.0 - 0.032 * morphFrac)
            if bgAlpha > 0.005 {
                ctx.saveGState()
                ctx.setAlpha(bgAlpha)
                if abs(bgScaleX - 1.0) > 0.0005 {
                    ctx.translateBy(x: bounds.midX, y: bounds.midY)
                    ctx.scaleBy(x: bgScaleX, y: 1.0)
                    ctx.translateBy(x: -bounds.midX, y: -bounds.midY)
                }
                ctx.interpolationQuality = .high
                ctx.draw(backdrop, in: bounds)
                ctx.restoreGState()
            }
        }

        // 2. Dynamic Island card morphs smoothly from a centered 88pt pill -> fullCardRect (and back!)
        let minPillW: CGFloat = 88.0
        let curW = minPillW + (fullCardRect.width - minPillW) * morphFrac
        let cardRect = CGRect(
            x: floor((bounds.width - curW) / 2.0),
            y: fullCardRect.minY,
            width: curW,
            height: fullCardRect.height
        )
        let cornerR: CGFloat = 9.0 + 4.0 * (1.0 - morphFrac)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        let cardBgAlpha: CGFloat = isExiting
            ? smoothstep(0.02, 0.45, mf)
            : smoothstep(0.0, 0.30, mf)
        let contentAlpha: CGFloat = isExiting
            ? smoothstep(0.20, 0.85, mf)
            : smoothstep(0.14, 0.78, mf)

        guard cardBgAlpha > 0.005 else { return }

        // Frosted dark OLED card with subtle ambient cyan rim
        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedWhite: 0.085, alpha: cardBgAlpha).cgColor)
        ctx.addPath(cardPath)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor(calibratedRed: 0.32, green: 0.82, blue: 0.99, alpha: 0.36 * cardBgAlpha).cgColor)
        ctx.setLineWidth(0.85)
        ctx.addPath(cardPath)
        ctx.strokePath()
        ctx.restoreGState()

        guard contentAlpha > 0.005 else { return }
        let alpha = contentAlpha

        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()

        // Left: 60 FPS Realistic Rotating AirPods Pro 2 + MagSafe Case (cropped zero-copy from sprite sheet!)
        let spriteRect = CGRect(x: fullCardRect.minX + 10.0, y: fullCardRect.minY, width: 56.0, height: 28.0)
        if let sheet = airpodsSpriteSheet {
            let frameIdx = Int(clampedElapsed * 60.0) % Self.airpodsTotalFrames
            let col = frameIdx % Self.airpodsSheetCols
            let row = frameIdx / Self.airpodsSheetCols
            // CGImage.cropping uses top-left pixel coordinates; our sheet rows are top-down!
            let cropRect = CGRect(
                x: col * Self.airpodsFrameW,
                y: row * Self.airpodsFrameH,
                width: Self.airpodsFrameW,
                height: Self.airpodsFrameH
            )
            if let frameImg = sheet.cropping(to: cropRect) {
                ctx.saveGState()
                ctx.setAlpha(alpha)
                ctx.interpolationQuality = .high
                ctx.draw(frameImg, in: spriteRect)
                ctx.restoreGState()
            }
        } else if let fallback = cachedTintedSymbol("airpodspro", pointSize: 16.0, color: .white) {
            let sz = fallback.size
            fallback.draw(in: NSRect(x: spriteRect.midX - sz.width / 2, y: spriteRect.midY - sz.height / 2, width: sz.width, height: sz.height))
        }

        // Middle: Device Name + Green Connected Status (skipped on steady 60 FPS sprite-only ticks!)
        let textX = spriteRect.maxX + 8.0
        let steadySpriteOnly = (morphFrac >= 0.999 && !dirtyRect.intersects(NSRect(x: textX - 2.0, y: 0, width: fullCardRect.maxX - textX + 4.0, height: bounds.height)))
        if !steadySpriteOnly {
            let displayName = truncateText(name, maxWidth: 160.0, size: 10.2, weight: .semibold)
            drawText(displayName, at: NSPoint(x: textX, y: 14.5), size: 10.2, weight: .semibold, color: NSColor.white.withAlphaComponent(alpha))

            let green = NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: alpha)
            ctx.saveGState()
            ctx.setFillColor(green.cgColor)
            ctx.fillEllipse(in: CGRect(x: textX, y: 6.2, width: 4.5, height: 4.5))
            ctx.restoreGState()
            drawText("CONNECTED", at: NSPoint(x: textX + 7.5, y: 3.8), size: 7.5, weight: .bold, color: NSColor(calibratedWhite: 0.60, alpha: alpha), mono: true)

            // Right: Sleek Mini Battery Chips (L / R / Case) with live color-coded fill bars & charging bolts
            let chargingGreen = NSColor(calibratedRed: 0.24, green: 0.94, blue: 0.56, alpha: 1.0)
            var chips: [(label: String, pctStr: String, pctVal: Int, isCharging: Bool)] = []
            if let b = battery {
                if let l = b.left { chips.append(("L", l, parsePercentInt(l), b.isLeftCharging)) }
                if let r = b.right { chips.append(("R", r, parsePercentInt(r), b.isRightCharging)) }
                if let c = b.caseLevel { chips.append(("CASE", c, parsePercentInt(c), b.isCaseCharging)) }
                if chips.isEmpty, let m = b.main { chips.append(("BAT", m, parsePercentInt(m), b.isMainCharging)) }
            }

            if !chips.isEmpty {
                let chipW: CGFloat = 68.0
                let chipGap: CGFloat = 5.0
                let totalW = CGFloat(chips.count) * chipW + CGFloat(chips.count - 1) * chipGap
                var cx = fullCardRect.maxX - 10.0 - totalW

                for chip in chips {
                    let cr = CGRect(x: cx, y: 4.0, width: chipW, height: 22.0)
                    let cp = CGPath(roundedRect: cr, cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
                    let fillCol: NSColor
                    if chip.isCharging {
                        fillCol = chargingGreen.withAlphaComponent(alpha)
                    } else if chip.pctVal < 18 {
                        fillCol = NSColor(calibratedRed: 1.0, green: 0.34, blue: 0.32, alpha: alpha)
                    } else if chip.pctVal < 36 {
                        fillCol = NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.22, alpha: alpha)
                    } else {
                        fillCol = NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.56, alpha: alpha)
                    }

                    ctx.saveGState()
                    ctx.setFillColor(NSColor(calibratedWhite: 0.14, alpha: alpha).cgColor)
                    ctx.addPath(cp)
                    ctx.fillPath()
                    if chip.isCharging {
                        ctx.setStrokeColor(chargingGreen.withAlphaComponent(0.55 * alpha).cgColor)
                        ctx.setLineWidth(0.8)
                        ctx.addPath(cp)
                        ctx.strokePath()
                    }
                    ctx.restoreGState()

                    // Top row: Tag + Optional Charging Bolt + Percentage
                    drawText(chip.label, at: NSPoint(x: cr.minX + 5.0, y: cr.minY + 10.5), size: 7.4, weight: .bold, color: NSColor(calibratedWhite: 0.62, alpha: alpha), mono: true)
                    let pctRightX = cr.maxX - 5.0
                    let pctColor = chip.isCharging ? chargingGreen.withAlphaComponent(alpha) : NSColor.white.withAlphaComponent(alpha)
                    drawTextRight(chip.pctStr, rightX: pctRightX, y: cr.minY + 10.0, size: 8.4, weight: .bold, color: pctColor, mono: true)
                    if chip.isCharging, let bolt = cachedTintedSymbol("bolt.fill", pointSize: 7.2, color: chargingGreen) {
                        let pctW = numericRoller.measureStaticWidth(chip.pctStr, font: Self.cachedFont(size: 8.4, weight: .bold, mono: true))
                        let sz = bolt.size
                        bolt.draw(
                            in: NSRect(x: pctRightX - pctW - 1.5 - sz.width, y: cr.minY + 14.5 - sz.height * 0.5, width: sz.width, height: sz.height),
                            from: .zero,
                            operation: .sourceOver,
                            fraction: alpha
                        )
                    }

                    // Bottom micro battery progress bar
                    let barR = CGRect(x: cr.minX + 5.0, y: cr.minY + 4.0, width: cr.width - 10.0, height: 3.6)
                    drawRoundedBar(ctx: ctx, rect: barR, fraction: CGFloat(chip.pctVal) / 100.0, fillColor: fillCol)

                    cx += chipW + chipGap
                }
            }
        }
        ctx.restoreGState()
    }

    private func parsePercentInt(_ raw: String) -> Int {
        let digits = raw.filter { $0.isNumber }
        return min(100, max(0, Int(digits) ?? 0))
    }

    // MARK: - Interactive Long-Press Media Overlay (Spotify-iOS Meta Swipe + 360pt Interactive Lyrics + Modern Scrubber)
    private struct MediaOverlayRects {
        let playPause: NSRect
        let meta: NSRect
        let lyrics: NSRect
        let scrubberHit: NSRect
        let scrubberTrack: CGRect
        let skipBack: NSRect
        let skipFwd: NSRect
        let jogHit: NSRect
        let jogTrack: CGRect
        let close: NSRect
    }

    private func mediaOverlayRects(for rect: NSRect) -> MediaOverlayRects {
        let padX: CGFloat = 8
        let h = rect.height
        let btnH: CGFloat = h - 4
        let btnY: CGFloat = 2

        let playR = NSRect(x: padX, y: btnY, width: 48, height: btnH)

        let closeW: CGFloat = 36
        let closeR = NSRect(x: rect.width - padX - closeW, y: btnY, width: closeW, height: btnH)

        let showLyrics = hasActiveSyncedLyrics
        let metaX = playR.maxX + 8
        let metaW: CGFloat = showLyrics
            ? min(224, max(160, rect.width * 0.223))
            : min(268, max(170, rect.width * 0.267))
        let metaR = NSRect(x: metaX, y: 0, width: metaW, height: h)

        let lyricsR: NSRect
        let scrubAreaX: CGFloat
        if showLyrics {
            let lyricsX = metaR.maxX + 8
            let availableAfterMeta = max(300, closeR.minX - lyricsX - 10)
            let lyricsW = min(360, max(180, floor(availableAfterMeta * 0.55)))
            lyricsR = NSRect(x: lyricsX, y: btnY, width: lyricsW, height: btnH)
            scrubAreaX = lyricsR.maxX + 10
        } else {
            lyricsR = .zero
            scrubAreaX = metaR.maxX + 10
        }

        let scrubAreaW = max(140, closeR.minX - scrubAreaX - 10)
        let scrubHit = NSRect(x: scrubAreaX, y: 0, width: scrubAreaW, height: h)

        let timeLabelW: CGFloat = 34
        let trackX = scrubAreaX + timeLabelW + 7
        let trackW = max(56, scrubAreaW - (timeLabelW + 7) * 2)
        let trackR = CGRect(x: trackX, y: h / 2.0 - 4.0, width: trackW, height: 8.0)

        // Universal scrub controls: [-10s]  [◄ ───●─── ►]  [+10s]
        let skipW: CGFloat = 50
        let skipBackR = NSRect(x: scrubAreaX, y: btnY, width: skipW, height: btnH)
        let skipFwdR = NSRect(x: scrubHit.maxX - skipW, y: btnY, width: skipW, height: btnH)
        let jogHitR = NSRect(x: skipBackR.maxX + 8, y: 0, width: max(60, skipFwdR.minX - skipBackR.maxX - 16), height: h)
        let jogTrackR = CGRect(x: jogHitR.minX + 18, y: h / 2.0 - 3.5, width: max(40, jogHitR.width - 36), height: 7.0)

        return MediaOverlayRects(
            playPause: playR,
            meta: metaR,
            lyrics: lyricsR,
            scrubberHit: scrubHit,
            scrubberTrack: trackR,
            skipBack: skipBackR,
            skipFwd: skipFwdR,
            jogHit: jogHitR,
            jogTrack: jogTrackR,
            close: closeR
        )
    }

    private func scrubFraction(forX x: CGFloat, trackRect: CGRect) -> CGFloat {
        guard trackRect.width > 0 else { return 0 }
        return min(1.0, max(0.0, (x - trackRect.minX) / trackRect.width))
    }

    private func drawMediaOverlay(ctx: CGContext, dirtyRect: NSRect) {
        let r = mediaOverlayRects(for: bounds)
        let nowTime = previewTimeOverride ?? CFAbsoluteTimeGetCurrent()
        let accent = resolvedMediaAccent(at: nowTime)
        let cyan = NSColor(calibratedRed: 0.24, green: 0.80, blue: 0.99, alpha: 1.0)

        // Play/Pause Button (tinted with dynamic album-art accent)
        if regionNeedsDraw(r.playPause, dirtyRect: dirtyRect) {
            drawMediaButton(
                ctx: ctx,
                rect: r.playPause,
                symbol: mediaState.isPlaying ? "pause.fill" : "play.fill",
                pressed: mediaPressedButton == .playPause,
                accent: accent
            )
        }

        // Track Metadata: [26x26 Album Cover]  [Marquee Title / Artist]  [24x24 Playing App Logo]
        // Supports Spotify-iOS horizontal swipe left/right for Next / Previous track!
        if regionNeedsDraw(r.meta, dirtyRect: dirtyRect) {
            let textRect = mediaTextClipRect(metaRect: r.meta)
            let dragX = metaSwipeOffsetX
            let dragAlpha: CGFloat = max(0.35, 1.0 - abs(dragX) / 72.0)

            ctx.saveGState()
            ctx.clip(to: r.meta)

            // Draw directional Spotify-iOS hint behind/beside swiped metadata
            if abs(dragX) >= 10.0 {
                let armed = (metaSwipeArmedDir != 0)
                let hintColor = armed ? accent : NSColor(calibratedWhite: 0.56, alpha: 1.0)
                if dragX < 0 {
                    drawTextRight("NEXT ›", rightX: r.meta.maxX - 3, y: 9.5, size: 8.5, weight: .bold, color: hintColor, mono: true)
                } else {
                    drawText("‹ PREV", at: NSPoint(x: r.meta.minX + 3, y: 9.5), size: 8.5, weight: .bold, color: hintColor, mono: true)
                }
            }

            if dragX != 0 {
                ctx.translateBy(x: dragX, y: 0)
            }

            if let art = mediaState.artwork {
                let artSize: CGFloat = 26
                let artRect = CGRect(x: r.meta.minX, y: (bounds.height - artSize) / 2.0, width: artSize, height: artSize)
                let artPath = CGPath(roundedRect: artRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                ctx.saveGState()
                ctx.addPath(artPath)
                ctx.clip()
                art.draw(in: artRect, from: .zero, operation: .sourceOver, fraction: dragAlpha)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.setStrokeColor(accent.withAlphaComponent(0.32 * dragAlpha).cgColor)
                ctx.setLineWidth(0.75)
                ctx.addPath(artPath)
                ctx.strokePath()
                ctx.restoreGState()
            }

            if let appLogo = mediaState.appIcon {
                let logoSize: CGFloat = 24
                let logoRect = CGRect(x: r.meta.maxX - logoSize, y: (bounds.height - logoSize) / 2.0, width: logoSize, height: logoSize)
                appLogo.draw(in: logoRect, from: .zero, operation: .sourceOver, fraction: dragAlpha)
            }

            let elapsedSinceOpen = max(0, nowTime - mediaOverlayStartTime)
            drawMarqueeText(
                ctx: ctx,
                text: mediaState.title,
                clipRect: CGRect(x: textRect.minX, y: 14.5, width: textRect.width, height: 14.5),
                y: 15.5,
                size: 10.5,
                weight: .semibold,
                color: NSColor.white.withAlphaComponent(dragAlpha),
                elapsed: elapsedSinceOpen
            )
            drawMarqueeText(
                ctx: ctx,
                text: mediaSubtitleText(),
                clipRect: CGRect(x: textRect.minX, y: 1.5, width: textRect.width, height: 13.0),
                y: 3.5,
                size: 8.5,
                weight: .medium,
                color: NSColor(calibratedWhite: 0.56, alpha: dragAlpha),
                elapsed: elapsedSinceOpen
            )
            ctx.restoreGState()
        }

        // Live Time-Synced Lyrics Pill (360pt interactive: swipe = prev/next line, hold + slide = sync nudge)
        if r.lyrics.width > 0, regionNeedsDraw(r.lyrics, dirtyRect: dirtyRect), let lyrics = currentLyrics {
            let curElapsed = currentLyricElapsed()
            drawMediaLyricsPill(ctx: ctx, rect: r.lyrics, lyrics: lyrics, elapsed: curElapsed, nowTime: nowTime, accent: accent)
        }

        // Interactive Media Scrubber (skip during 60 FPS lyrics-only frames!)
        if regionNeedsDraw(r.scrubberHit, dirtyRect: dirtyRect) {
            if mediaState.canSeek && mediaState.duration > 0 {
                let curElapsed = isScrubbingMedia
                    ? Double(scrubPreviewFraction) * mediaState.duration
                    : mediaState.interpolatedElapsed()
                let frac = CGFloat(min(1.0, max(0.0, curElapsed / mediaState.duration)))

                // Elapsed (60 FPS rolling odometer transition) & Duration labels
                drawRollingNumeric(
                    ctx: ctx,
                    key: "media.elapsed",
                    text: formatMediaTime(curElapsed),
                    anchorX: r.scrubberTrack.minX - 6,
                    y: 9.5,
                    alignment: .right,
                    size: 9.5,
                    weight: .semibold,
                    color: isScrubbingMedia ? accent : NSColor(calibratedWhite: 0.78, alpha: 1.0),
                    animate: !isScrubbingMedia
                )
                drawText(formatMediaTime(mediaState.duration), at: NSPoint(x: r.scrubberTrack.maxX + 6, y: 9.5), size: 9.5, weight: .medium, color: NSColor(calibratedWhite: 0.50, alpha: 1.0), mono: true)

                // Ultrathink-Inspired Lively Animated Micro-LED Matrix Scrubber (harmonized to album-art accent!)
                drawUltrathinkMatrixScrubber(
                    ctx: ctx,
                    trackBounds: r.scrubberTrack,
                    fraction: frac,
                    accent: accent,
                    nowTime: nowTime,
                    isPlaying: mediaState.isPlaying,
                    isScrubbing: isScrubbingMedia
                )
            } else {
                // Universal Interactive Broadcast/Shuttle Matrix Scrubber (YouTube / Browser / Stock Audio):
                // [-10s] [‹ ░░░▒▓█│█▓▒░░░ ›] [+10s]
                drawMediaButton(ctx: ctx, rect: r.skipBack, symbol: "gobackward.10", pressed: mediaPressedButton == .skipBack, accent: nil)
                drawMediaButton(ctx: ctx, rect: r.skipFwd, symbol: "goforward.10", pressed: mediaPressedButton == .skipFwd, accent: nil)

                drawUniversalMatrixJogScrubber(
                    ctx: ctx,
                    trackBounds: r.jogTrack,
                    hitBounds: r.jogHit,
                    jogOffset: jogNormalizedOffset,
                    accumulatedSec: jogAccumulatedSec,
                    accent: accent,
                    rewindAccent: cyan,
                    nowTime: nowTime,
                    isPlaying: mediaState.isPlaying,
                    isJogging: isScrubbingMedia
                )
            }
        }

        // Close Button
        if regionNeedsDraw(r.close, dirtyRect: dirtyRect) {
            drawMediaButton(ctx: ctx, rect: r.close, symbol: "xmark", pressed: mediaPressedButton == .close, accent: nil)
        }
    }

    /// Ultrathink-inspired lively 3-row micro-LED matrix scrubber harmonized around the album-art accent color.
    /// Body height is exactly 50% of the glowing playhead cursor height (9.5pt vs 19pt idle; 11pt vs 22pt scrubbing).
    private func drawUltrathinkMatrixScrubber(
        ctx: CGContext,
        trackBounds: CGRect,
        fraction: CGFloat,
        accent: NSColor,
        nowTime: CFAbsoluteTime,
        isPlaying: Bool,
        isScrubbing: Bool
    ) {
        let rows = 3
        let cell: CGFloat = isScrubbing ? 2.6 : 2.3
        let gapX: CGFloat = 1.45
        let gapY: CGFloat = isScrubbing ? 1.6 : 1.3
        let pitchX = cell + gapX
        let pitchY = cell + gapY

        let totalH = CGFloat(rows) * cell + CGFloat(rows - 1) * gapY
        let startY = floor((bounds.height - totalH) / 2.0)
        let cols = max(10, Int(floor((trackBounds.width + gapX) / pitchX)))
        let usedW = CGFloat(cols) * cell + CGFloat(cols - 1) * gapX
        let startX = trackBounds.minX + floor((trackBounds.width - usedW) / 2.0)
        let thumbX = startX + usedW * fraction

        // Cached 5-stop Ultrathink iridescent RGB palette keyed by quantized accent RGB (0 color-space conversions per frame!)
        let accentKey = Self.quantizedColorKey(accent)
        if accentKey != cachedMatrixPaletteKey || cachedMatrixLitPalette.isEmpty {
            cachedMatrixPaletteKey = accentKey
            var baseH: CGFloat = 0.42, baseS: CGFloat = 0.78, baseV: CGFloat = 0.90, baseA: CGFloat = 1.0
            (accent.usingColorSpace(.deviceRGB) ?? accent).getHue(&baseH, saturation: &baseS, brightness: &baseV, alpha: &baseA)
            let hueShifts: [CGFloat] = [-0.095, -0.045, 0.0, 0.045, 0.095]
            cachedMatrixLitPalette = hueShifts.map { shift in
                var h = (baseH + shift).truncatingRemainder(dividingBy: 1.0)
                if h < 0 { h += 1.0 }
                let col = NSColor(calibratedHue: h, saturation: min(0.94, max(0.62, baseS + 0.06)), brightness: min(1.0, max(0.84, baseV + 0.06)), alpha: 1.0)
                let rgb = col.usingColorSpace(.deviceRGB) ?? col
                return (rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
            }
            let sparkCol = (NSColor(calibratedHue: baseH, saturation: 0.22, brightness: 1.0, alpha: 1.0).usingColorSpace(.deviceRGB) ?? .white)
            cachedMatrixSparkRGB = (sparkCol.redComponent, sparkCol.greenComponent, sparkCol.blueComponent)
        }
        let litPalette = cachedMatrixLitPalette
        let sparkRGB = cachedMatrixSparkRGB

        let t = isPlaying ? nowTime : (mediaOverlayStartTime + 0.8)

        // Subtle OLED ambient under-glow behind the active played matrix
        let playedW = max(0, thumbX - startX)
        if playedW > 2.0 {
            let glowRect = CGRect(x: startX, y: startY - 1.0, width: playedW, height: totalH + 2.0)
            let glowPath = CGPath(roundedRect: glowRect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(accent.withAlphaComponent(isScrubbing ? 0.16 : 0.10).cgColor)
            ctx.addPath(glowPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Draw crisp micro-LED lattice cells (batching identical dormant standby cells into one ctx.fill(rects) call!)
        matrixDormantRectsScratch.removeAll(keepingCapacity: true)
        ctx.saveGState()
        for col in 0..<cols {
            let cx = startX + CGFloat(col) * pitchX
            let cellMidX = cx + cell * 0.5
            let isPlayed = (cellMidX <= thumbX)
            let distToHead = thumbX - cellMidX

            for row in 0..<rows {
                let cy = startY + CGFloat(row) * pitchY
                let cellRect = CGRect(x: cx, y: cy, width: cell, height: cell)

                if isPlayed {
                    // Multi-harmonic kinetic wave + diagonal Ultrathink iridescent shimmer + digital sparkle
                    let w1 = sin(Double(col) * 0.46 - t * 5.4 + Double(row) * 0.92)
                    let w2 = sin(Double(col) * 0.25 + t * 3.1 - Double(row) * 1.48)
                    let hashPhase = Double((col &* 37 &+ row &* 91) % 251) * 0.17
                    let sparkle = sin(hashPhase + t * 6.8)

                    // Leading-edge energy surge right behind the playhead cursor
                    let headBoost = (distToHead >= 0 && distToHead < 18.0) ? (1.0 - Double(distToHead / 18.0)) * 0.42 : 0.0
                    let scrubBoost = isScrubbing ? 0.18 : 0.0
                    let energy = min(1.0, max(0.24, 0.52 + 0.26 * w1 + 0.16 * w2 + headBoost + scrubBoost))

                    // Iridescent Ultrathink-style hue sweep across our harmonized album-art palette
                    let waveNorm = (sin(Double(col) * 0.22 - t * 3.6 + Double(row) * 0.55) + 1.0) * 0.5
                    let palIdx = min(litPalette.count - 1, max(0, Int(waveNorm * Double(litPalette.count))))

                    if (sparkle > 0.89 && isPlaying) || (distToHead >= 0 && distToHead < 5.5) {
                        // White-hot digital crest sparkle
                        let a = CGFloat(min(1.0, energy + 0.22))
                        ctx.setFillColor(red: sparkRGB.0, green: sparkRGB.1, blue: sparkRGB.2, alpha: a)
                    } else {
                        let p = litPalette[palIdx]
                        ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: CGFloat(energy))
                    }
                    ctx.fill(cellRect)
                } else {
                    // Dormant standby matrix ahead of playhead with a faint traveling ghost scanline
                    let ghost = sin(Double(col) * 0.30 - t * 2.4 + Double(row) * 0.8)
                    if ghost > 0.72 && isPlaying {
                        let p = litPalette[2]
                        let ga = CGFloat(0.14 + (ghost - 0.72) * 0.40)
                        ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: ga)
                        ctx.fill(cellRect)
                    } else {
                        matrixDormantRectsScratch.append(cellRect)
                    }
                }
            }
        }
        if !matrixDormantRectsScratch.isEmpty {
            let baseGray: CGFloat = isScrubbing ? 0.18 : 0.13
            ctx.setFillColor(red: baseGray, green: baseGray, blue: baseGray, alpha: 1.0)
            ctx.fill(matrixDormantRectsScratch)
        }
        ctx.restoreGState()

        // Glowing luminous matrix frontier cursor at exact playback position (2x the matrix body height)
        let cursorW: CGFloat = isScrubbing ? 4.8 : 3.4
        let cursorH: CGFloat = isScrubbing ? 22.0 : 19.0
        let clampedX = min(startX + usedW - cursorW * 0.3, max(startX + cursorW * 0.3, thumbX))
        let cursorRect = CGRect(
            x: clampedX - cursorW / 2.0,
            y: bounds.height / 2.0 - cursorH / 2.0,
            width: cursorW,
            height: cursorH
        )
        let cursorPath = CGPath(roundedRect: cursorRect, cornerWidth: cursorW / 2.0, cornerHeight: cursorW / 2.0, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: isScrubbing ? 8.5 : 5.5, color: accent.withAlphaComponent(isScrubbing ? 0.95 : 0.75).cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.addPath(cursorPath)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Center-anchored Bi-Directional Broadcast / Shuttle Micro-LED Matrix Scrubber for YouTube, Browsers & Stock Audio:
    /// - While playing (idle): live symmetric FFT broadcast waves radiate outward from the glowing center tape-head!
    /// - While jogging right/left: directional '>' (accent) or '<' (rewind cyan) shuttle chevrons blast from center to cursor!
    private func drawUniversalMatrixJogScrubber(
        ctx: CGContext,
        trackBounds: CGRect,
        hitBounds: CGRect,
        jogOffset: CGFloat,
        accumulatedSec: Int,
        accent: NSColor,
        rewindAccent: NSColor,
        nowTime: CFAbsoluteTime,
        isPlaying: Bool,
        isJogging: Bool
    ) {
        let rows = 3
        let cell: CGFloat = isJogging ? 2.6 : 2.3
        let gapX: CGFloat = 1.45
        let gapY: CGFloat = isJogging ? 1.6 : 1.3
        let pitchX = cell + gapX
        let pitchY = cell + gapY

        let totalH = CGFloat(rows) * cell + CGFloat(rows - 1) * gapY
        let startY = floor((bounds.height - totalH) / 2.0)
        let cols = max(14, Int(floor((trackBounds.width + gapX) / pitchX)))
        let usedW = CGFloat(cols) * cell + CGFloat(cols - 1) * gapX
        let startX = trackBounds.minX + floor((trackBounds.width - usedW) / 2.0)
        let midX = startX + usedW * 0.5
        let clampedOffset = max(-1.0, min(1.0, jogOffset))
        let thumbX = midX + (usedW * 0.5 - 3.0) * clampedOffset
        let isRewinding = (isJogging && clampedOffset < -0.02)
        let activeTint = isRewinding ? rewindAccent : accent

        // Compute live FFT energy from AudioSpectrumTap (0 extra CPU — already sampled for home waveform!)
        var audioEnergy: Double = 0.0
        if isPlaying && !waveformBands.isEmpty {
            var sum: Float = 0
            for b in waveformBands { sum += b }
            audioEnergy = min(1.0, max(0.0, Double(sum) / Double(waveformBands.count) * 1.35))
        }

        // Reuse cached 5-stop iridescent palette harmonized around activeTint
        let accentKey = Self.quantizedColorKey(activeTint)
        if accentKey != cachedMatrixPaletteKey || cachedMatrixLitPalette.isEmpty {
            cachedMatrixPaletteKey = accentKey
            var baseH: CGFloat = 0.42, baseS: CGFloat = 0.78, baseV: CGFloat = 0.92, baseA: CGFloat = 1.0
            (activeTint.usingColorSpace(.deviceRGB) ?? activeTint).getHue(&baseH, saturation: &baseS, brightness: &baseV, alpha: &baseA)
            let hueShifts: [CGFloat] = [-0.085, -0.040, 0.0, 0.040, 0.085]
            cachedMatrixLitPalette = hueShifts.map { shift in
                var h = (baseH + shift).truncatingRemainder(dividingBy: 1.0)
                if h < 0 { h += 1.0 }
                let col = NSColor(calibratedHue: h, saturation: min(0.94, max(0.60, baseS + 0.06)), brightness: min(1.0, max(0.84, baseV + 0.05)), alpha: 1.0)
                let rgb = col.usingColorSpace(.deviceRGB) ?? col
                return (rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
            }
            let sparkCol = (NSColor(calibratedHue: baseH, saturation: 0.20, brightness: 1.0, alpha: 1.0).usingColorSpace(.deviceRGB) ?? .white)
            cachedMatrixSparkRGB = (sparkCol.redComponent, sparkCol.greenComponent, sparkCol.blueComponent)
        }
        let litPalette = cachedMatrixLitPalette
        let sparkRGB = cachedMatrixSparkRGB

        let t = isPlaying || isJogging ? nowTime : (mediaOverlayStartTime + 0.8)

        // Subtle ambient OLED under-glow (centered broadcast halo when idle; directional shuttle beam when jogging!)
        if isJogging && abs(thumbX - midX) > 3.0 {
            let glowX = min(midX, thumbX)
            let glowW = abs(thumbX - midX)
            let glowRect = CGRect(x: glowX, y: startY - 1.2, width: glowW, height: totalH + 2.4)
            let glowPath = CGPath(roundedRect: glowRect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(activeTint.withAlphaComponent(0.18).cgColor)
            ctx.addPath(glowPath)
            ctx.fillPath()
            ctx.restoreGState()
        } else if isPlaying {
            let haloW = usedW * CGFloat(0.46 + 0.30 * audioEnergy)
            let glowRect = CGRect(x: midX - haloW * 0.5, y: startY - 1.0, width: haloW, height: totalH + 2.0)
            let glowPath = CGPath(roundedRect: glowRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(activeTint.withAlphaComponent(CGFloat(0.08 + 0.08 * audioEnergy)).cgColor)
            ctx.addPath(glowPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Draw 3-row bi-directional matrix
        matrixDormantRectsScratch.removeAll(keepingCapacity: true)
        ctx.saveGState()
        let halfCols = max(1.0, Double(cols) * 0.5)
        let jogMinX = min(midX, thumbX)
        let jogMaxX = max(midX, thumbX)
        let jogDirSign: Double = (clampedOffset >= 0) ? 1.0 : -1.0
        let jogSpeed: Double = 6.0 + Double(abs(clampedOffset)) * 10.0

        for col in 0..<cols {
            let cx = startX + CGFloat(col) * pitchX
            let cellMidX = cx + cell * 0.5
            let distFromCenterNorm = min(1.0, abs(Double(cellMidX - midX)) / max(1.0, Double(usedW) * 0.5))
            let radialCol = abs(Double(col) - halfCols)

            for row in 0..<rows {
                let cy = startY + CGFloat(row) * pitchY
                let cellRect = CGRect(x: cx, y: cy, width: cell, height: cell)

                if isJogging && abs(clampedOffset) > 0.02 {
                    // Active Shuttle Jog Mode: directional '>' or '<' chevron wave streaming from center to thumb!
                    let inShuttleSpan = (cellMidX >= jogMinX - 1.0 && cellMidX <= jogMaxX + 1.0)
                    let chevronLag: Double = (row == 1) ? 0.0 : 0.90
                    if inShuttleSpan {
                        let distToCursor = abs(thumbX - cellMidX)
                        let wave = sin(Double(col) * 0.48 * jogDirSign - t * jogSpeed - chevronLag)
                        let headBoost = distToCursor < 18.0 ? (1.0 - Double(distToCursor / 18.0)) * 0.44 : 0.0
                        let energy = min(1.0, max(0.28, 0.54 + 0.28 * wave + headBoost))
                        let hueWave = (sin(Double(col) * 0.22 * jogDirSign - t * 4.5 - chevronLag * 0.5) + 1.0) * 0.5
                        let palIdx = min(litPalette.count - 1, max(0, Int(hueWave * Double(litPalette.count))))
                        if distToCursor < 5.0 || wave > 0.88 {
                            ctx.setFillColor(red: sparkRGB.0, green: sparkRGB.1, blue: sparkRGB.2, alpha: CGFloat(min(1.0, energy + 0.20)))
                        } else {
                            let p = litPalette[palIdx]
                            ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: CGFloat(energy))
                        }
                        ctx.fill(cellRect)
                    } else {
                        matrixDormantRectsScratch.append(cellRect)
                    }
                } else {
                    // Broadcast Tape-Head Mode: symmetric FFT-reactive waves radiating outward from the center playhead!
                    let bandIdx = min(max(0, waveformBands.count - 1), Int(distFromCenterNorm * Double(max(1, waveformBands.count))))
                    let bandVal: Double = (isPlaying && !waveformBands.isEmpty) ? Double(waveformBands[bandIdx]) : 0.18
                    let reach = isPlaying ? min(1.0, 0.28 + 0.44 * audioEnergy + 0.34 * bandVal) : 0.22
                    let falloff = max(0.0, 1.0 - distFromCenterNorm / max(0.20, reach))

                    if falloff > 0.04 {
                        let chevronLag: Double = (row == 1) ? 0.0 : 0.72
                        let outwardWave = sin(radialCol * 0.44 - t * 5.2 - chevronLag)
                        let shimmer = sin(radialCol * 0.24 + t * 2.8 + Double(row) * 1.1)
                        let centerCore = max(0.0, 1.0 - distFromCenterNorm * 3.2) * 0.36
                        let rowBoost: Double = (row == 1) ? 0.12 : 0.0
                        let energy = min(1.0, max(0.18, falloff * (0.48 + 0.30 * outwardWave + 0.14 * shimmer + rowBoost) + centerCore))

                        let hueWave = (sin(radialCol * 0.22 - t * 3.2 + Double(row) * 0.45) + 1.0) * 0.5
                        let palIdx = min(litPalette.count - 1, max(0, Int(hueWave * Double(litPalette.count))))

                        if (isPlaying && outwardWave > 0.90 && falloff > 0.35) || distFromCenterNorm < 0.045 {
                            ctx.setFillColor(red: sparkRGB.0, green: sparkRGB.1, blue: sparkRGB.2, alpha: CGFloat(min(1.0, energy + 0.18)))
                        } else {
                            let p = litPalette[palIdx]
                            ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: CGFloat(energy))
                        }
                        ctx.fill(cellRect)
                    } else if isPlaying {
                        // Subtle outward ripple pulse along dormant outer edges
                        let ripple = sin(radialCol * 0.32 - t * 3.4)
                        if ripple > 0.78 {
                            let p = litPalette[2]
                            ctx.setFillColor(red: p.r, green: p.g, blue: p.b, alpha: CGFloat(0.14 + (ripple - 0.78) * 0.50))
                            ctx.fill(cellRect)
                        } else {
                            matrixDormantRectsScratch.append(cellRect)
                        }
                    } else {
                        matrixDormantRectsScratch.append(cellRect)
                    }
                }
            }
        }
        if !matrixDormantRectsScratch.isEmpty {
            let baseGray: CGFloat = isJogging ? 0.17 : 0.13
            ctx.setFillColor(red: baseGray, green: baseGray, blue: baseGray, alpha: 1.0)
            ctx.fill(matrixDormantRectsScratch)
        }
        ctx.restoreGState()

        // Crisp subtle directional edge chevrons ('‹' rewind / '›' forward)
        let leftChevColor = isRewinding ? rewindAccent : NSColor(calibratedWhite: 0.42, alpha: 1.0)
        let rightChevColor = (isJogging && clampedOffset > 0.02) ? accent : NSColor(calibratedWhite: 0.42, alpha: 1.0)
        let chevY = opticalTextY(size: 11.5, weight: .bold, centeredAt: bounds.midY)
        drawText("‹", at: NSPoint(x: hitBounds.minX + 4.0, y: chevY), size: 11.5, weight: .bold, color: leftChevColor)
        drawTextRight("›", rightX: hitBounds.maxX - 4.0, y: chevY, size: 11.5, weight: .bold, color: rightChevColor)

        // Subtle center zero-detent hairline when actively jogging away from center
        if isJogging && abs(thumbX - midX) > 8.0 {
            ctx.saveGState()
            ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.30).cgColor)
            ctx.fill(CGRect(x: midX - 0.75, y: bounds.height * 0.5 - 6.5, width: 1.5, height: 13.0))
            ctx.restoreGState()
        }

        // Glowing 2x-height luminous shuttle cursor (matches Music & Fan matrix scrubbers identically!)
        let cursorW: CGFloat = isJogging ? 4.8 : 3.4
        let cursorH: CGFloat = isJogging ? 22.0 : 19.0
        let clampedX = min(startX + usedW - cursorW * 0.3, max(startX + cursorW * 0.3, thumbX))
        let cursorRect = CGRect(
            x: clampedX - cursorW * 0.5,
            y: bounds.height * 0.5 - cursorH * 0.5,
            width: cursorW,
            height: cursorH
        )
        let cursorPath = CGPath(roundedRect: cursorRect, cornerWidth: cursorW * 0.5, cornerHeight: cursorW * 0.5, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: isJogging ? 8.5 : 5.5, color: activeTint.withAlphaComponent(isJogging ? 0.95 : 0.75).cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.addPath(cursorPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Clean floating OLED jump badge (+15s / -10s) opposite the cursor when actively jogging
        if isJogging && accumulatedSec != 0 {
            let deltaLabel = String(format: "%+ds", accumulatedSec)
            let lblW = measureTextWidth(deltaLabel, size: 8.4, weight: .bold)
            let pillW = ceil(lblW) + 12.0
            let pillH: CGFloat = 15.0
            let pillCenterX = clampedOffset >= 0
                ? max(startX + pillW * 0.5 + 4.0, midX - 28.0)
                : min(startX + usedW - pillW * 0.5 - 4.0, midX + 28.0)
            let pillRect = CGRect(x: floor(pillCenterX - pillW * 0.5), y: floor((bounds.height - pillH) * 0.5), width: pillW, height: pillH)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.86).cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.setStrokeColor(activeTint.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(0.9)
            ctx.addPath(pillPath)
            ctx.strokePath()
            ctx.restoreGState()
            let dy = opticalTextY(size: 8.4, weight: .bold, centeredAt: pillRect.midY)
            drawText(deltaLabel, at: NSPoint(x: floor(pillRect.midX - lblW * 0.5), y: dy), size: 8.4, weight: .bold, color: activeTint)
        }
    }

    private func drawMediaButton(ctx: CGContext, rect: NSRect, symbol: String, pressed: Bool, accent: NSColor?) {
        let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.saveGState()
        let bg: NSColor
        if pressed {
            bg = accent?.withAlphaComponent(0.55) ?? NSColor(calibratedWhite: 0.38, alpha: 1.0)
        } else if let accent = accent {
            bg = accent.withAlphaComponent(0.22)
        } else {
            bg = NSColor(calibratedWhite: 0.16, alpha: 1.0)
        }
        ctx.setFillColor(bg.cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        if let accent = accent {
            ctx.setStrokeColor(accent.withAlphaComponent(0.65).cgColor)
            ctx.setLineWidth(0.8)
            ctx.addPath(path)
            ctx.strokePath()
        }
        ctx.restoreGState()

        if let tinted = cachedTintedSymbol(symbol, pointSize: 12.5, color: accent ?? .white) {
            let sz = tinted.size
            tinted.draw(in: NSRect(
                x: rect.midX - sz.width / 2.0,
                y: rect.midY - sz.height / 2.0,
                width: sz.width,
                height: sz.height
            ))
        }
    }

    private func drawMediaLyricsPill(ctx: CGContext, rect: NSRect, lyrics: SyncedLyrics, elapsed: Double, nowTime: CFAbsoluteTime, accent: NSColor) {
        let pillBg = NSColor(calibratedWhite: 0.085, alpha: 1.0)
        let path = CGPath(roundedRect: rect, cornerWidth: 6.0, cornerHeight: 6.0, transform: nil)

        // Smooth Apple Music-style transition progress (0.0 -> 1.0 over 0.36s)
        let rawProgress: Double
        if !isScrubbingMedia && lyricTransitionStart > 0 {
            rawProgress = min(1.0, max(0.0, (nowTime - lyricTransitionStart) / Self.lyricTransitionDuration))
        } else {
            rawProgress = 1.0
        }
        let isTransitioning = rawProgress < 1.0

        // Gentle border + note highlight pulse on line transition
        let pulse = isTransitioning ? CGFloat(sin(rawProgress * .pi)) : 0.0
        ctx.saveGState()
        ctx.setFillColor(pillBg.cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        let borderAlpha: CGFloat = (isScrubbingMedia || isNudgingLyricsSync || lyricsSwipeHint != 0) ? 0.80 : (0.26 + 0.20 * pulse)
        ctx.setStrokeColor(accent.withAlphaComponent(borderAlpha).cgColor)
        ctx.setLineWidth(isNudgingLyricsSync ? 1.15 : 0.75)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        if let noteImg = cachedTintedSymbol("music.note", pointSize: 10.0, color: accent) {
            let sz = noteImg.size
            let noteAlpha: CGFloat = (isScrubbingMedia || isNudgingLyricsSync) ? 1.0 : (0.85 + 0.15 * pulse)
            noteImg.draw(
                in: NSRect(
                    x: rect.minX + 7.5,
                    y: rect.midY - sz.height / 2.0,
                    width: sz.width,
                    height: sz.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: noteAlpha
            )
        }

        var clipRect = mediaLyricsTextClipRect(lyricsRect: rect)
        if isNudgingLyricsSync {
            clipRect.size.width = max(40.0, clipRect.size.width - 74.0)
        } else if lyricsSwipeHint != 0 {
            clipRect.size.width = max(40.0, clipRect.size.width - 54.0)
        }
        let baseY = rect.minY + 6.0
        let slideDist: CGFloat = 6.5

        // Apple-style sequential fade-out -> fade-in with gentle upward glide (zero letter overlap):
        // Phase 1 [0.00 ... 0.44]: outgoing line glides gently upward & fades smoothly to 0
        // Phase 2 [0.40 ... 1.00]: incoming line glides gently up from below & fades smoothly to 1
        let outProgress = min(1.0, rawProgress / 0.44)
        let outSmooth = CGFloat(outProgress * outProgress * (3.0 - 2.0 * outProgress))
        let outAlpha = CGFloat(1.0 - outSmooth)

        let inProgress = min(1.0, max(0.0, (rawProgress - 0.40) / 0.60))
        let inEaseOut = CGFloat(1.0 - pow(1.0 - inProgress, 3.0))
        let inAlpha = CGFloat(inProgress * inProgress * (3.0 - 2.0 * inProgress))

        // 1. Outgoing previous lyric line (glides upward & fades out cleanly)
        if isTransitioning, outAlpha > 0.01, let prevText = previousLyricText, !prevText.isEmpty {
            let outColor = NSColor(calibratedWhite: 0.96, alpha: outAlpha)
            let outY = baseY + slideDist * outSmooth
            drawMarqueeText(
                ctx: ctx,
                text: prevText,
                clipRect: clipRect,
                y: outY,
                size: 10.5,
                weight: .semibold,
                color: outColor,
                elapsed: 0.0,
                pauseDuration: 10.0,
                speedPtsPerSec: 36.0,
                fadeColor: pillBg,
                fadeWidth: 14.0
            )
        }

        // 2. Active incoming lyric line (rises smoothly into center & fades in crisply)
        if let active = lyrics.activeLine(at: elapsed), !active.line.text.isEmpty {
            let activeAlpha: CGFloat = isTransitioning ? inAlpha : 1.0
            if activeAlpha > 0.01 {
                let inY = isTransitioning ? (baseY - slideDist * (1.0 - inEaseOut)) : baseY
                if active.line.isWordSynced {
                    drawWordSyncedLyricLine(
                        ctx: ctx,
                        lineIndex: active.index,
                        line: active.line,
                        elapsed: elapsed,
                        nowTime: nowTime,
                        clipRect: clipRect,
                        y: inY,
                        lineAlpha: activeAlpha,
                        accent: accent,
                        pillBg: pillBg
                    )
                } else {
                    let baseColor = isScrubbingMedia
                        ? NSColor(calibratedRed: 0.72, green: 0.98, blue: 0.85, alpha: 1.0)
                        : NSColor(calibratedWhite: 0.96, alpha: 1.0)
                    let textColor = baseColor.withAlphaComponent(activeAlpha)
                    let lineElapsed = (isScrubbingMedia || isTransitioning) ? 0.0 : max(0, nowTime - activeLyricLineChangedAt)
                    drawMarqueeText(
                        ctx: ctx,
                        text: active.line.text,
                        clipRect: clipRect,
                        y: inY,
                        size: 10.5,
                        weight: .semibold,
                        color: textColor,
                        elapsed: lineElapsed,
                        pauseDuration: 0.75,
                        speedPtsPerSec: 36.0,
                        fadeColor: pillBg,
                        fadeWidth: 14.0
                    )
                }
            }
        } else {
            // Calm placeholder during intro or instrumental break so layout stays rock-steady
            let dotsAlpha: CGFloat = isTransitioning ? (0.36 * inAlpha) : 0.36
            if dotsAlpha > 0.01 {
                drawText(
                    "·  ·  ·",
                    at: NSPoint(x: clipRect.minX + 4.0, y: rect.minY + 5.5),
                    size: 11.0,
                    weight: .bold,
                    color: NSColor(calibratedWhite: 1.0, alpha: dotsAlpha)
                )
            }
        }

        // Interactive Lyrics Overlay Badges (Live Sync Nudge or Swipe-to-Jump-Line)
        if isNudgingLyricsSync {
            let offsetSec = currentLyricOffset()
            let badgeText = String(format: "SYNC %+.1fs", offsetSec)
            let badgeW: CGFloat = 68.0
            let badgeRect = CGRect(x: rect.maxX - badgeW - 4.0, y: rect.minY + 4.0, width: badgeW, height: rect.height - 8.0)
            let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(accent.withAlphaComponent(0.28).cgColor)
            ctx.addPath(badgePath)
            ctx.fillPath()
            ctx.setStrokeColor(accent.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(0.8)
            ctx.addPath(badgePath)
            ctx.strokePath()
            ctx.restoreGState()
            drawTextCentered(badgeText, centerX: badgeRect.midX, y: badgeRect.minY + 3.0, size: 8.0, weight: .bold, color: .white, mono: true)
        } else if lyricsSwipeHint != 0 {
            let hint = lyricsSwipeHint > 0 ? "NEXT ›" : "‹ PREV"
            let badgeW: CGFloat = 48.0
            let badgeRect = CGRect(x: rect.maxX - badgeW - 4.0, y: rect.minY + 4.0, width: badgeW, height: rect.height - 8.0)
            let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(accent.withAlphaComponent(0.24).cgColor)
            ctx.addPath(badgePath)
            ctx.fillPath()
            ctx.restoreGState()
            drawTextCentered(hint, centerX: badgeRect.midX, y: badgeRect.minY + 3.0, size: 8.0, weight: .bold, color: accent, mono: true)
        }
    }

    /// Apple Music-style 60 FPS word-by-word & syllable-by-syllable animated karaoke renderer:
    /// - Cached per-line word layout (zero per-frame string measurements)
    /// - Sub-pixel font positioning (eliminates integer-pixel vertical/horizontal stepping)
    /// - Soft feathered liquid-light sweep mask (`beginTransparencyLayer` + `.destinationIn` gradient)
    /// - Critically-damped smooth camera panning on long lines
    private func drawWordSyncedLyricLine(
        ctx: CGContext,
        lineIndex: Int,
        line: LyricLine,
        elapsed: Double,
        nowTime: CFAbsoluteTime,
        clipRect: CGRect,
        y: CGFloat,
        lineAlpha: CGFloat,
        accent: NSColor,
        pillBg: NSColor
    ) {
        let font = Self.cachedFont(size: 10.5, weight: .semibold, mono: false)

        // Reuse cached word layout for this track & line index across all 60 FPS frames
        if cachedWordLayoutKey != currentLyricsKey || cachedWordLayoutLineIndex != lineIndex || cachedWordGroups.isEmpty {
            let measureAttrs: [NSAttributedString.Key: Any] = [.font: font]
            let spaceW = (" " as NSString).size(withAttributes: measureAttrs).width

            var built: [CachedLyricWordGroup] = []
            built.reserveCapacity(line.words.count)

            var cursorX: CGFloat = 0
            var i = 0
            while i < line.words.count {
                var syls: [LyricWord] = [line.words[i]]
                while !syls.last!.trailingSpace && (i + 1) < line.words.count {
                    i += 1
                    syls.append(line.words[i])
                }
                let groupText = syls.map { $0.text }.joined()
                let groupW = (groupText as NSString).size(withAttributes: measureAttrs).width

                var offsets: [(startX: CGFloat, endX: CGFloat)] = []
                if syls.count == 1 {
                    offsets.append((0, groupW))
                } else {
                    var prefix = ""
                    var prevX: CGFloat = 0
                    for s in syls {
                        prefix.append(s.text)
                        let nextX = (prefix as NSString).size(withAttributes: measureAttrs).width
                        offsets.append((prevX, nextX))
                        prevX = nextX
                    }
                }

                // Pre-shape CTLine ONCE per word with foreground-color-from-context so 60 FPS word karaoke skips NSCoreTypesetter!
                let lineAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
                ]
                let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: groupText, attributes: lineAttrs))

                built.append(CachedLyricWordGroup(
                    syllables: syls,
                    text: groupText,
                    startTime: syls.first!.startTime,
                    endTime: syls.last!.endTime,
                    x: cursorX,
                    width: groupW,
                    syllableOffsets: offsets,
                    ctLine: ctLine
                ))
                cursorX += groupW + (syls.last!.trailingSpace ? spaceW : 0)
                i += 1
            }

            cachedWordLayoutKey = currentLyricsKey
            cachedWordLayoutLineIndex = lineIndex
            cachedWordGroups = built
            cachedWordTotalWidth = cursorX
        }

        let groups = cachedWordGroups
        let totalW = cachedWordTotalWidth
        let t = elapsed + 0.05

        // Compute continuous horizontal vocal sweep position for smooth camera panning on long lines
        var sweepX: CGFloat = 0
        for g in groups {
            if t >= g.endTime {
                sweepX = g.x + g.width
            } else if t >= g.startTime {
                sweepX = g.x
                for (idx, syl) in g.syllables.enumerated() {
                    let off = g.syllableOffsets[idx]
                    if t >= syl.endTime {
                        sweepX = g.x + off.endX
                    } else if t >= syl.startTime {
                        let frac = CGFloat(min(1.0, max(0.0, (t - syl.startTime) / max(0.06, syl.endTime - syl.startTime))))
                        sweepX = g.x + off.startX + (off.endX - off.startX) * frac
                        break
                    } else {
                        break
                    }
                }
                break
            } else {
                break
            }
        }

        let maxScroll = max(0, totalW - clipRect.width)
        let targetScrollX: CGFloat = maxScroll > 0
            ? min(maxScroll, max(0, sweepX - clipRect.width * 0.48))
            : 0

        // Exponentially damped 60 FPS camera follow (instant snap on line switch or scrubbing)
        let scrollX: CGFloat
        if maxScroll <= 0 {
            lyricCameraScrollX = 0
            lyricCameraLineIndex = lineIndex
            lyricCameraLastTime = nowTime
            scrollX = 0
        } else if lyricCameraLineIndex != lineIndex || isScrubbingMedia || previewTimeOverride != nil {
            lyricCameraLineIndex = lineIndex
            lyricCameraScrollX = targetScrollX
            lyricCameraLastTime = nowTime
            scrollX = targetScrollX
        } else {
            let dt = min(0.08, max(0.001, nowTime - lyricCameraLastTime))
            lyricCameraLastTime = nowTime
            let alpha = CGFloat(1.0 - exp(-dt * 11.0)) // Smooth ~90ms spring-like camera ease
            lyricCameraScrollX += (targetScrollX - lyricCameraScrollX) * alpha
            scrollX = lyricCameraScrollX
        }

        let dimCG = NSColor(calibratedWhite: 1.0, alpha: 0.34 * lineAlpha).cgColor
        let sungCG = (isScrubbingMedia
            ? NSColor(calibratedRed: 0.72, green: 0.98, blue: 0.85, alpha: 0.95 * lineAlpha)
            : NSColor(calibratedWhite: 0.96, alpha: 0.92 * lineAlpha)).cgColor
        let activeLitCG = (isScrubbingMedia
            ? NSColor(calibratedRed: 0.82, green: 1.0, blue: 0.90, alpha: lineAlpha)
            : NSColor(calibratedWhite: 1.0, alpha: lineAlpha)).cgColor
        let glowBase = isScrubbingMedia
            ? accent
            : (accent.blended(withFraction: 0.55, of: .white) ?? .white)
        let glowColor = glowBase.withAlphaComponent(0.42 * lineAlpha).cgColor

        let ctFont = font as CTFont
        let baselineOffset = CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont) * 0.5
        let sweepGradient = Self.wordSweepGradient

        ctx.saveGState()
        ctx.clip(to: clipRect)
        // Enable true sub-pixel glyph positioning so vertical float & horizontal pan never step by whole pixels!
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.setShouldSubpixelQuantizeFonts(false)
        ctx.textMatrix = .identity

        let maxLift: CGFloat = 1.45
        let settleDuration: Double = 0.28

        for g in groups {
            let drawX = clipRect.minX + g.x - scrollX
            if drawX + g.width < clipRect.minX - 6 || drawX > clipRect.maxX + 6 {
                continue
            }

            if t < g.startTime {
                // Upcoming word: crisp translucent white waiting to be sung (pre-shaped CTLine -> 0 typesetter!)
                ctx.setFillColor(dimCG)
                ctx.textPosition = CGPoint(x: drawX, y: y + baselineOffset)
                CTLineDraw(g.ctLine, ctx)
            } else if t >= g.endTime {
                // Completed word: smoothly glides from +1.45pt lift back down to baseline
                let sinceEnd = t - g.endTime
                let lift: CGFloat
                if !isScrubbingMedia && sinceEnd < settleDuration {
                    let p = CGFloat(sinceEnd / settleDuration)
                    let ease = p * p * (3.0 - 2.0 * p)
                    lift = maxLift * (1.0 - ease)
                } else {
                    lift = 0
                }
                ctx.setFillColor(sungCG)
                ctx.textPosition = CGPoint(x: drawX, y: y + lift + baselineOffset)
                CTLineDraw(g.ctLine, ctx)
            } else {
                // Actively being sung word: smooth sub-pixel float + Apple liquid-light feathered sweep!
                let wordDur = max(0.08, g.endTime - g.startTime)
                let riseDur = min(0.16, wordDur * 0.45)
                let riseP = min(1.0, max(0.0, (t - g.startTime) / max(0.04, riseDur)))
                let riseEase = CGFloat(1.0 - pow(1.0 - riseP, 3.0))
                let lift: CGFloat = isScrubbingMedia ? maxLift : (maxLift * riseEase)

                // Exact progress across syllables inside this word
                var localFillW: CGFloat = 0
                for (idx, syl) in g.syllables.enumerated() {
                    let off = g.syllableOffsets[idx]
                    if t >= syl.endTime {
                        localFillW = off.endX
                    } else if t >= syl.startTime {
                        let frac = CGFloat(min(1.0, max(0.0, (t - syl.startTime) / max(0.06, syl.endTime - syl.startTime))))
                        localFillW = off.startX + (off.endX - off.startX) * frac
                        break
                    } else {
                        break
                    }
                }

                let baselinePt = CGPoint(x: drawX, y: y + lift + baselineOffset)
                // Base dim pass for the unsung remainder of the word
                ctx.setFillColor(dimCG)
                ctx.textPosition = baselinePt
                CTLineDraw(g.ctLine, ctx)

                // Soft feathered liquid-light sweep pass (zero hard clipping edge!)
                let feather: CGFloat = min(11.0, max(5.0, g.width * 0.28))
                let wordLayerRect = CGRect(
                    x: drawX - 5.0,
                    y: clipRect.minY,
                    width: g.width + 10.0,
                    height: clipRect.height
                )
                ctx.saveGState()
                ctx.beginTransparencyLayer(in: wordLayerRect, auxiliaryInfo: nil)
                ctx.setShadow(offset: .zero, blur: 3.4, color: glowColor)
                ctx.setFillColor(activeLitCG)
                ctx.textMatrix = .identity
                ctx.textPosition = baselinePt
                CTLineDraw(g.ctLine, ctx)
                ctx.setShadow(offset: .zero, blur: 0, color: nil)

                if let grad = sweepGradient {
                    let sweepFrac = g.width > 0 ? (localFillW / g.width) : 1.0
                    let edgeX = (drawX - feather * 0.45) + (g.width + feather) * sweepFrac
                    ctx.setBlendMode(.destinationIn)
                    ctx.drawLinearGradient(
                        grad,
                        start: CGPoint(x: edgeX - feather * 0.55, y: clipRect.midY),
                        end: CGPoint(x: edgeX + feather * 0.45, y: clipRect.midY),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                }
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            }
        }

        // Background-matched edge fades when panning a long word-synced line (zero per-frame gradient allocations!)
        if maxScroll > 0 {
            let fadeW: CGFloat = 14.0
            if scrollX < maxScroll - 1.0, let rightGrad = Self.pillFadeRightGrad {
                ctx.drawLinearGradient(
                    rightGrad,
                    start: CGPoint(x: clipRect.maxX - fadeW, y: clipRect.midY),
                    end: CGPoint(x: clipRect.maxX, y: clipRect.midY),
                    options: []
                )
            }
            if scrollX > 1.0, let leftGrad = Self.pillFadeLeftGrad {
                ctx.drawLinearGradient(
                    leftGrad,
                    start: CGPoint(x: clipRect.minX, y: clipRect.midY),
                    end: CGPoint(x: clipRect.minX + fadeW, y: clipRect.midY),
                    options: []
                )
            }
        }

        ctx.restoreGState()
    }

    private func mediaLyricsTextClipRect(lyricsRect: NSRect) -> CGRect {
        let leftInset: CGFloat = 21.0
        let rightInset: CGFloat = 7.0
        return CGRect(
            x: lyricsRect.minX + leftInset,
            y: lyricsRect.minY + 1.0,
            width: max(40.0, lyricsRect.width - leftInset - rightInset),
            height: max(12.0, lyricsRect.height - 2.0)
        )
    }

    private func mediaTextClipRect(metaRect: NSRect) -> CGRect {
        let leftInset: CGFloat = (mediaState.artwork != nil) ? 33.0 : 0.0
        let rightInset: CGFloat = (mediaState.appIcon != nil) ? 31.0 : 0.0
        let x = metaRect.minX + leftInset
        let w = max(44.0, metaRect.width - leftInset - rightInset)
        return CGRect(x: x, y: metaRect.minY, width: w, height: metaRect.height)
    }

    private func mediaSubtitleText() -> String {
        if !mediaState.allArtists.isEmpty {
            return mediaState.allArtists
        }
        if !mediaState.artist.isEmpty {
            return mediaState.artist
        }
        return mediaState.source.rawValue
    }

    private func measureTextWidth(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        let key = "\(text)|\(size)|\(weight.rawValue)"
        if let hit = textWidthCache[key] { return hit }
        let font = Self.cachedFont(size: size, weight: weight, mono: false)
        // Use exact CoreText glyph advance width matching `drawText` / `numericRoller.drawStatic` (zero centering drift!)
        let w = numericRoller.measureStaticWidth(text, font: font)
        if textWidthCache.count >= 128 {
            textWidthCache.removeAll(keepingCapacity: true)
        }
        textWidthCache[key] = w
        return w
    }

    private func opticalTextY(size: CGFloat, weight: NSFont.Weight, centeredAt midY: CGFloat, mono: Bool = false) -> CGFloat {
        let font = Self.cachedFont(size: size, weight: weight, mono: mono)
        return numericRoller.opticalTextY(for: font, centeredAt: midY)
    }

    /// Spotify / iOS-style marquee text: displays stationary for `pauseDuration`, then smoothly scrolls
    /// in a seamless loop with subtle edge fades whenever the text overflows clipRect.
    private func drawMarqueeText(
        ctx: CGContext,
        text: String,
        clipRect: CGRect,
        y: CGFloat,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor,
        elapsed: TimeInterval,
        pauseDuration: Double = 1.5,
        speedPtsPerSec: Double = 28.0,
        fadeColor: NSColor = .black,
        fadeWidth: CGFloat = 8.0
    ) {
        let font = Self.cachedFont(size: size, weight: weight, mono: false)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textW = measureTextWidth(text, size: size, weight: weight)

        ctx.saveGState()
        ctx.clip(to: clipRect)

        if textW <= clipRect.width {
            (text as NSString).draw(at: NSPoint(x: clipRect.minX, y: y), withAttributes: attrs)
            ctx.restoreGState()
            return
        }

        let gap: CGFloat = 36.0
        let cycleDist = Double(textW + gap)
        let scrollDuration = cycleDist / speedPtsPerSec
        let totalCycle = pauseDuration + scrollDuration

        let phase = elapsed.truncatingRemainder(dividingBy: totalCycle)
        let offset: CGFloat
        if phase < pauseDuration {
            offset = 0
        } else {
            offset = CGFloat((phase - pauseDuration) * speedPtsPerSec)
        }

        (text as NSString).draw(at: NSPoint(x: clipRect.minX - offset, y: y), withAttributes: attrs)
        if offset > 0 {
            (text as NSString).draw(at: NSPoint(x: clipRect.minX - offset + textW + gap, y: y), withAttributes: attrs)
        }

        // Subtle background-matched edge fade on right (and left while actively scrolling) using cached static gradients
        let fadeW: CGFloat = fadeWidth
        let rightGrad: CGGradient?
        let leftGrad: CGGradient?
        if fadeColor == .black {
            rightGrad = Self.blackFadeRightGrad
            leftGrad = Self.blackFadeLeftGrad
        } else {
            rightGrad = Self.pillFadeRightGrad
            leftGrad = Self.pillFadeLeftGrad
        }
        if let rg = rightGrad {
            ctx.drawLinearGradient(
                rg,
                start: CGPoint(x: clipRect.maxX - fadeW, y: clipRect.midY),
                end: CGPoint(x: clipRect.maxX, y: clipRect.midY),
                options: []
            )
        }
        if offset > 1.0, let lg = leftGrad {
            ctx.drawLinearGradient(
                lg,
                start: CGPoint(x: clipRect.minX, y: clipRect.midY),
                end: CGPoint(x: clipRect.minX + fadeW, y: clipRect.midY),
                options: []
            )
        }

        ctx.restoreGState()
    }

    private func truncateText(_ text: String, maxWidth: CGFloat, size: CGFloat, weight: NSFont.Weight) -> String {
        let cacheKey = "\(text)|\(Int(maxWidth))|\(size)|\(weight.rawValue)"
        if let hit = truncateCache[cacheKey] {
            return hit
        }

        let font = Self.cachedFont(size: size, weight: weight, mono: false)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let result: String
        if (text as NSString).size(withAttributes: attrs).width <= maxWidth {
            result = text
        } else {
            // Binary search cuts up to 30 CoreText layout passes down to <= 5
            let chars = Array(text)
            var lo = 1
            var hi = chars.count - 1
            var best = 0
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidate = String(chars[0..<mid]) + "…"
                if (candidate as NSString).size(withAttributes: attrs).width <= maxWidth {
                    best = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            result = best > 0 ? (String(chars[0..<best]) + "…") : "…"
        }

        if truncateCache.count >= 128 {
            truncateCache.removeAll(keepingCapacity: true)
        }
        truncateCache[cacheKey] = result
        return result
    }

    private func formatMediaTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Drawing Primitives
    private func drawSparkline(ctx: CGContext, values: [Double], maxValue: Double, rect: CGRect, strokeColor: NSColor, fillAlpha: CGFloat) {
        guard values.count >= 2, maxValue > 0 else { return }
        let stepX = rect.width / CGFloat(values.count - 1)

        let linePath = CGMutablePath()
        let fillPath = CGMutablePath()

        for (i, v) in values.enumerated() {
            let x = rect.minX + CGFloat(i) * stepX
            let norm = CGFloat(min(1.0, max(0.0, v / maxValue)))
            let y = rect.minY + norm * (rect.height - 1.0) + 0.5
            if i == 0 {
                linePath.move(to: CGPoint(x: x, y: y))
                fillPath.move(to: CGPoint(x: x, y: rect.minY))
                fillPath.addLine(to: CGPoint(x: x, y: y))
            } else {
                linePath.addLine(to: CGPoint(x: x, y: y))
                fillPath.addLine(to: CGPoint(x: x, y: y))
            }
        }
        fillPath.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        fillPath.closeSubpath()

        ctx.saveGState()
        ctx.setFillColor(strokeColor.withAlphaComponent(fillAlpha).cgColor)
        ctx.addPath(fillPath)
        ctx.fillPath()

        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(1.25)
        ctx.setLineJoin(.round)
        ctx.addPath(linePath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawRoundedBar(ctx: CGContext, rect: CGRect, fraction: CGFloat, fillColor: NSColor) {
        let clamped = min(1.0, max(0.0, fraction))
        let r = rect.height / 2.0
        let trackPath = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)

        ctx.saveGState()
        ctx.addPath(trackPath)
        ctx.clip()

        ctx.setFillColor(NSColor(calibratedWhite: 0.15, alpha: 1.0).cgColor)
        ctx.fill(rect)

        let fillW = rect.width * clamped
        if fillW > 0.5 {
            ctx.setFillColor(fillColor.cgColor)
            ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: fillW, height: rect.height))
        }
        ctx.restoreGState()
    }

    private func drawText(_ text: String, at pt: NSPoint, size: CGFloat, weight: NSFont.Weight, color: NSColor, mono: Bool = false) {
        let font = Self.cachedFont(size: size, weight: weight, mono: mono)
        if let ctx = NSGraphicsContext.current?.cgContext {
            numericRoller.drawStatic(ctx: ctx, text: text, anchorX: pt.x, y: pt.y, alignment: .left, font: font, color: color)
            return
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        (text as NSString).draw(at: pt, withAttributes: attrs)
    }

    private func drawTextRight(_ text: String, rightX: CGFloat, y: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor, mono: Bool = false) {
        let font = Self.cachedFont(size: size, weight: weight, mono: mono)
        if let ctx = NSGraphicsContext.current?.cgContext {
            numericRoller.drawStatic(ctx: ctx, text: text, anchorX: rightX, y: y, alignment: .right, font: font, color: color)
            return
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: rightX - sz.width, y: y), withAttributes: attrs)
    }

    private func drawTextCentered(_ text: String, centerX: CGFloat, y: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor, mono: Bool = false) {
        let font = Self.cachedFont(size: size, weight: weight, mono: mono)
        if let ctx = NSGraphicsContext.current?.cgContext {
            numericRoller.drawStatic(ctx: ctx, text: text, anchorX: centerX, y: y, alignment: .center, font: font, color: color)
            return
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: centerX - sz.width / 2.0, y: y), withAttributes: attrs)
    }

    private func cachedTintedSymbol(_ name: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        let key = "\(name)|\(pointSize)|\(Self.quantizedColorKey(color))"
        if let hit = tintedSymbolCache[key] {
            return hit
        }
        guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        let styled = sym.withSymbolConfiguration(cfg) ?? sym
        let tinted = tintImage(styled, with: color)
        if tintedSymbolCache[key] == nil {
            tintedSymbolCacheOrder.append(key)
            if tintedSymbolCacheOrder.count > 64 {
                let evicted = tintedSymbolCacheOrder.removeFirst()
                tintedSymbolCache.removeValue(forKey: evicted)
            }
        }
        tintedSymbolCache[key] = tinted
        return tinted
    }

    private func tintImage(_ image: NSImage, with color: NSColor) -> NSImage {
        let img = image.copy() as! NSImage
        img.lockFocus()
        color.set()
        NSRect(origin: .zero, size: img.size).fill(using: .sourceAtop)
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    private func formatSpeedCompact(_ bps: Double) -> String {
        if bps >= 1024 * 1024 * 100 {
            return String(format: "%.0fMB", bps / (1024 * 1024))
        } else if bps >= 1024 * 1024 {
            return String(format: "%.1fMB", bps / (1024 * 1024))
        } else if bps >= 1024 * 10 {
            return String(format: "%.0fKB", bps / 1024)
        } else if bps >= 1024 {
            return String(format: "%.1fKB", bps / 1024)
        } else {
            return String(format: "%.0fB", bps)
        }
    }

    private func formatSpeed(_ bps: Double) -> String {
        return formatSpeedCompact(bps) + "/s"
    }

    // MARK: - Offscreen Retina Preview Renderer (for README screenshots)
    static func renderPreviewScreenshots(to outDir: String) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let view = CockpitView(frame: NSRect(x: 0, y: 0, width: 1004, height: 30))

        // Realistic Apple Silicon M2 sample telemetry
        var m = SystemMetrics()
        m.cpuTotal = 41
        m.cpuUser = 29
        m.cpuSystem = 12
        m.loadAvg1m = 2.41
        m.eCoreCount = 4
        m.coreLoads = [28, 35, 22, 40, 74, 62, 58, 49]
        m.cpuHistory = [18, 22, 20, 26, 31, 28, 34, 42, 48, 52, 45, 38, 35, 40, 56, 68, 72, 64, 58, 49, 44, 39, 43, 51, 47, 42, 36, 33, 38, 46, 54, 61, 58, 49, 44, 41, 37, 35, 39, 44, 48, 43, 40, 42, 46, 44, 41, 41]
        m.memUsedGB = 11.6
        m.memTotalGB = 16
        m.memAppGB = 7.0
        m.memWiredGB = 2.6
        m.memCompressedGB = 2.0
        m.memCachedGB = 3.1
        m.memActiveFrac = 0.44
        m.memWiredFrac = 0.16
        m.memCompressedFrac = 0.12
        m.swapUsedGB = 0.0
        m.memHistory = [62, 63, 64, 64, 65, 66, 67, 68, 68, 69, 70, 71, 72, 72, 73, 74, 73, 72, 72, 71, 70, 71, 72, 73, 74, 75, 75, 74, 73, 73, 72, 72, 73, 73, 74, 74, 73, 73, 72, 72, 72, 73, 73, 72, 72, 72, 73, 73]
        m.socTempC = 58
        m.socPeakTempC = 64
        m.pCoreTempC = 62
        m.eCoreTempC = 54
        m.socClusterTempC = 57
        m.fanAvailable = true
        m.fanRPM = 2150
        m.fanMaxRPM = 7200
        m.thermalStateRaw = 0
        m.tempHistory = [46, 47, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 60, 62, 64, 63, 61, 60, 59, 58, 57, 56, 57, 58, 59, 60, 61, 60, 59, 58, 57, 56, 57, 58, 59, 59, 58, 57, 57, 58, 59, 58, 58, 58, 58, 58]
        m.powerWatts = 14.2
        m.chargerInWatts = 36.8
        m.batteryNetWatts = 22.6
        m.adapterMaxWatts = 45
        m.batteryPercent = 84
        m.batteryHealthPct = 94
        m.batteryCycleCount = 142
        m.batteryTempC = 31.2
        m.batteryVoltageV = 12.42
        m.isPluggedIn = true
        m.isCharging = true
        m.minutesRemaining = 42
        m.powerHistory = [8.2, 9.1, 8.8, 10.4, 11.2, 12.0, 14.5, 16.2, 18.4, 17.0, 15.2, 13.8, 12.4, 11.8, 13.0, 15.6, 19.2, 21.4, 18.8, 16.4, 15.0, 13.8, 14.2, 15.1, 14.8, 13.6, 12.9, 13.4, 14.6, 15.8, 16.2, 15.4, 14.2, 13.8, 14.0, 14.5, 15.1, 14.6, 13.9, 14.1, 14.4, 14.8, 14.5, 14.2, 14.0, 14.3, 14.2, 14.2]
        m.chargerInHistory = [32, 34, 35, 36, 36, 37, 38, 39, 40, 39, 38, 37, 36, 36, 37, 38, 41, 42, 40, 38, 37, 36, 36, 37, 37, 36, 36, 36, 37, 38, 38, 37, 37, 36, 36, 37, 37, 37, 36, 37, 37, 37, 37, 37, 37, 37, 36.8, 36.8]
        m.netDownBps = 2.4 * 1024 * 1024
        m.netUpBps = 185 * 1024
        m.netDownHistory = [120, 240, 310, 480, 920, 1400, 1850, 2200, 1950, 1600, 1100, 840, 620, 950, 1500, 2450, 2800, 2300, 1900, 1700, 1450, 1200, 1650, 2100, 2500, 2250, 1800, 1550, 1300, 1750, 2200, 2600, 2400, 2100, 2350, 2450].map { $0 * 1024.0 }
        m.netUpHistory = [40, 65, 80, 110, 140, 210, 190, 160, 130, 120, 95, 110, 150, 220, 280, 240, 190, 170, 150, 130, 140, 180, 210, 250, 220, 190, 160, 145, 175, 205, 195, 180, 165, 175, 190, 185].map { $0 * 1024.0 }
        m.primaryInterface = "en0"
        m.localIPv4 = "192.168.1.42"
        m.sessionDownBytes = 1_480_000_000
        m.sessionUpBytes = 218_000_000
        m.tailscaleActive = true
        m.vpnActive = true
        m.proxyActive = false
        m.timestamp = Date()

        func saveFramed(_ filename: String) {
            let scale: CGFloat = 2.0
            let barW: CGFloat = 1004
            let barH: CGFloat = 30
            let padX: CGFloat = 20
            let padY: CGFloat = 14
            let outW = Int((barW + padX * 2) * scale)
            let outH = Int((barH + padY * 2) * scale)

            guard let barRep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            barRep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: barRep)
            guard let barCG = barRep.cgImage else { return }

            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.scaleBy(x: scale, y: scale)

            // Sleek space-gray MacBook chassis frame
            let fullRect = CGRect(x: 0, y: 0, width: barW + padX * 2, height: barH + padY * 2)
            let chassisPath = CGPath(roundedRect: fullRect, cornerWidth: 14, cornerHeight: 14, transform: nil)
            ctx.saveGState()
            ctx.addPath(chassisPath)
            ctx.clip()
            let topC = NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.17, alpha: 1.0).cgColor
            let botC = NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0).cgColor
            if let g = CGGradient(colorsSpace: cs, colors: [topC, botC] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: fullRect.maxY), end: CGPoint(x: 0, y: 0), options: [])
            }
            ctx.restoreGState()

            // Recessed OLED Touch Bar bezel
            let barRect = CGRect(x: padX, y: padY, width: barW, height: barH)
            let barPath = CGPath(roundedRect: barRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.saveGState()
            ctx.addPath(barPath)
            ctx.clip()
            ctx.draw(barCG, in: barRect)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
            ctx.setLineWidth(0.75)
            ctx.addPath(barPath)
            ctx.strokePath()
            ctx.restoreGState()

            if let outCG = ctx.makeImage(),
               let png = NSBitmapImageRep(cgImage: outCG).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: outDir + "/" + filename))
            }
        }

        // 1. Cockpit + Live Dynamic Island Waveform
        view.metrics = m
        view.activeHUD = .none
        view.waitingAgentName = nil
        view.isAudioPlaying = true
        view.waveformBands = [0.68, 0.92, 0.56, 0.84, 0.42, 0.64]
        saveFramed("cockpit-waveform.png")

        // 2. Cockpit + Clock + Persistent Agent Waiting Badge
        view.isAudioPlaying = false
        view.waitingAgentName = "Claude"
        saveFramed("cockpit-agent-waiting.png")
        view.waitingAgentName = nil

        // 3. Full-Width Gentle Amber Agent Alert
        view.activeHUD = .agentFlash(agent: "Claude", startTime: CFAbsoluteTimeGetCurrent() - 1.2)
        saveFramed("agent-flash.png")

        // 4. Full-Width Media Overlay (with synthetic vibrant album art + Apple Music icon)
        let artSize = 52
        let artCS = CGColorSpaceCreateDeviceRGB()
        var sampleArt: NSImage? = nil
        if let actx = CGContext(data: nil, width: artSize, height: artSize, bitsPerComponent: 8, bytesPerRow: 0, space: artCS, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            let c1 = NSColor(calibratedRed: 0.14, green: 0.36, blue: 0.88, alpha: 1.0).cgColor
            let c2 = NSColor(calibratedRed: 0.88, green: 0.24, blue: 0.52, alpha: 1.0).cgColor
            if let g = CGGradient(colorsSpace: artCS, colors: [c1, c2] as CFArray, locations: [0, 1]) {
                actx.drawLinearGradient(g, start: CGPoint(x: 0, y: 52), end: CGPoint(x: 52, y: 0), options: [])
            }
            actx.setFillColor(NSColor.white.withAlphaComponent(0.28).cgColor)
            actx.fillEllipse(in: CGRect(x: 10, y: 10, width: 32, height: 32))
            if let cg = actx.makeImage() {
                sampleArt = NSImage(cgImage: cg, size: NSSize(width: 26, height: 26))
            }
        }
        var musicIcon: NSImage? = nil
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") {
            musicIcon = NSWorkspace.shared.icon(forFile: url.path)
            musicIcon?.size = NSSize(width: 24, height: 24)
        }
        view.mediaState = NowPlayingState(
            source: .music,
            title: "Midnight City",
            artist: "M83",
            duration: 243,
            elapsed: 108,
            isPlaying: true,
            canSeek: true,
            artwork: sampleArt,
            appIcon: musicIcon,
            appBundleID: "com.apple.Music",
            fetchedAt: Date()
        )
        view.mediaOverlayStartTime = CFAbsoluteTimeGetCurrent()
        view.currentLyrics = nil
        view.updateMediaAccentForCurrentTrack(animate: false)
        view.activeHUD = .media
        saveFramed("media-overlay.png")

        // 4a. Home Cockpit Track-Change Album Cover Flash + Album-Tinted Waveform + 70/30 AirPods Split
        view.activeHUD = .none
        view.isAudioPlaying = true
        view.waveformBands = [0.68, 0.92, 0.56, 0.84, 0.42, 0.64]
        view.connectedAirPodsName = "AirPods Pro"
        view.connectedAirPodsBattery = BluetoothBatteryInfo(deviceName: "AirPods Pro", left: "93%", right: "94%", caseLevel: "96%", main: nil)
        saveFramed("cockpit-waveform-tinted.png")
        view.homeArtFlashImage = sampleArt
        view.homeArtFlashStart = CFAbsoluteTimeGetCurrent() - 1.0
        saveFramed("cockpit-art-flash.png")
        view.homeArtFlashImage = nil
        view.homeArtFlashStart = 0
        view.connectedAirPodsName = nil
        view.connectedAirPodsBattery = nil
        view.activeHUD = .media

        // 4b. Media Overlay with Live Time-Synced Lyrics (Spotify)
        let spotifyIcon: NSImage? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client")
            .map { NSWorkspace.shared.icon(forFile: $0.path) } ?? musicIcon
        view.mediaState = NowPlayingState(
            source: .spotify,
            title: "Midnight City",
            artist: "M83",
            album: "Hurry Up, We're Dreaming",
            duration: 243,
            elapsed: 43.95,
            isPlaying: true,
            canSeek: true,
            artwork: sampleArt,
            appIcon: spotifyIcon,
            appBundleID: "com.spotify.client",
            fetchedAt: Date()
        )
        view.currentLyrics = SyncedLyrics(
            lines: [
                LyricLine(
                    time: 37.654,
                    endTime: 41.191,
                    text: "Waitin‘ in a car",
                    words: [
                        LyricWord(startTime: 37.654, endTime: 38.321, text: "Waitin‘", trailingSpace: true),
                        LyricWord(startTime: 38.321, endTime: 38.587, text: "in", trailingSpace: true),
                        LyricWord(startTime: 38.587, endTime: 38.905, text: "a", trailingSpace: true),
                        LyricWord(startTime: 38.905, endTime: 41.191, text: "car", trailingSpace: false)
                    ]
                ),
                LyricLine(
                    time: 42.204,
                    endTime: 46.334,
                    text: "Waitin‘ for a ride in the dark",
                    words: [
                        LyricWord(startTime: 42.204, endTime: 42.820, text: "Waitin‘", trailingSpace: true),
                        LyricWord(startTime: 42.820, endTime: 43.137, text: "for", trailingSpace: true),
                        LyricWord(startTime: 43.137, endTime: 43.455, text: "a", trailingSpace: true),
                        LyricWord(startTime: 43.455, endTime: 44.252, text: "ride", trailingSpace: true),
                        LyricWord(startTime: 44.252, endTime: 44.404, text: "in", trailingSpace: true),
                        LyricWord(startTime: 44.404, endTime: 44.588, text: "the", trailingSpace: true),
                        LyricWord(startTime: 44.588, endTime: 46.334, text: "dark", trailingSpace: false)
                    ]
                )
            ],
            instrumental: false,
            isWordSynced: true
        )
        view.activeLyricLineChangedAt = CFAbsoluteTimeGetCurrent()
        view.lyricTransitionStart = 0
        view.previousLyricText = nil
        view.updateMediaAccentForCurrentTrack(animate: false)
        saveFramed("media-overlay-lyrics.png")

        // Mid-transition frame (~68% through Apple-style fade out -> fade in glide + rolling odometer 0:43 -> 0:44)
        let midT = CFAbsoluteTimeGetCurrent()
        view.previewTimeOverride = midT
        view.mediaState.elapsed = 44.0
        view.mediaState.fetchedAt = Date()
        view.numericRoller.seedPreviewRoll(key: "media.elapsed", from: "0:43", to: "0:44", progress: 0.32, now: midT)
        view.previousLyricText = "Waitin‘ in a car"
        view.lyricTransitionStart = midT - (Self.lyricTransitionDuration * 0.68)
        view.activeLyricLineChangedAt = view.lyricTransitionStart
        saveFramed("media-overlay-lyrics-transition.png")
        view.numericRoller.reset(key: "media.elapsed")
        view.previewTimeOverride = nil
        view.previousLyricText = nil
        view.lyricTransitionStart = 0
        view.currentLyrics = nil

        // 4c. Browser / YouTube Universal Bi-Directional Broadcast Matrix Jog Scrubber (idle broadcast + active jog!)
        view.mediaState = NowPlayingState(
            source: .universal,
            title: "Inside Apple's M2 Silicon Architecture",
            artist: "YouTube · Zen Browser",
            album: "",
            duration: 0,
            elapsed: 0,
            isPlaying: true,
            canSeek: false,
            artwork: nil,
            appIcon: nil,
            appBundleID: "app.zen-browser.zen",
            fetchedAt: Date()
        )
        view.updateMediaAccentForCurrentTrack(animate: false)
        view.isScrubbingMedia = false
        view.jogNormalizedOffset = 0
        view.jogAccumulatedSec = 0
        saveFramed("media-overlay-browser.png")
        view.isScrubbingMedia = true
        view.jogNormalizedOffset = 0.62
        view.jogAccumulatedSec = 20
        saveFramed("media-overlay-browser-jog.png")
        view.isScrubbingMedia = false
        view.jogNormalizedOffset = 0
        view.jogAccumulatedSec = 0

        // 5. Eyes-Free Volume & Keyboard Backlight Slider HUDs + Command Flashes + Rotating AirPods Pro 2 Toast
        view.activeHUD = .volume(value: 0.68, muted: false)
        saveFramed("slider-volume.png")
        view.activeHUD = .keyboardBrightness(value: 0.54)
        saveFramed("slider-keyboard.png")
        view.activeHUD = .commandFlash(ok: true, command: "swift build", duration: "18s", startTime: CFAbsoluteTimeGetCurrent() - 1.1)
        saveFramed("flash-cmd-ok.png")
        view.activeHUD = .commandFlash(ok: false, command: "pytest", duration: "12s", startTime: CFAbsoluteTimeGetCurrent() - 1.1)
        saveFramed("flash-cmd-fail.png")
        view.airpodsSpriteSheet = Self.loadAirPodsSpriteSheet()
        view.activeHUD = .airpodsToast(
            name: "AirPods Pro",
            battery: BluetoothBatteryInfo(deviceName: "AirPods Pro", left: "93%", right: "94%", caseLevel: "96%", main: nil),
            startTime: CFAbsoluteTimeGetCurrent() - 0.85,
            duration: 5.2
        )
        saveFramed("toast-airpods.png")
        view.airpodsSpriteSheet = nil

        view.activeHUD = .none
        view.isMicInUse = true
        view.isSystemMicMuted = false
        saveFramed("cockpit-mic-live.png")
        view.isSystemMicMuted = true
        saveFramed("cockpit-mic-muted.png")
        // Worst-case crowded home view: AirPods connected (Case charging!) + Active Mic Muted simultaneously
        view.connectedAirPodsName = "AirPods Pro"
        view.connectedAirPodsBattery = BluetoothBatteryInfo(
            deviceName: "AirPods Pro",
            left: "93%",
            right: "94%",
            caseLevel: "65%",
            main: nil,
            isLeftCharging: false,
            isRightCharging: false,
            isCaseCharging: true
        )
        saveFramed("cockpit-mic-airpods-muted.png")
        view.connectedAirPodsName = nil
        view.connectedAirPodsBattery = nil
        view.activeHUD = .micRequestFlash(appName: "Zen Browser", startTime: CFAbsoluteTimeGetCurrent() - 1.0)
        saveFramed("flash-mic-request.png")
        view.activeHUD = .micRequestFlash(appName: "Microsoft Teams (Work or School)", startTime: CFAbsoluteTimeGetCurrent() - 1.0)
        saveFramed("flash-mic-request-long.png")
        view.activeHUD = .none
        view.isMicInUse = false
        view.isSystemMicMuted = false

        // 6. Expanded Live Telemetry Inspectors
        view.topCPUProcesses = [("swift-frontend", 64.2), ("WindowServer", 18.4), ("ghostty", 7.1)]
        view.topRAMProcesses = [("Zen Browser", 2480), ("Xcode", 1890), ("WindowServer", 640)]
        view.activeHUD = .inspector(.cpu)
        saveFramed("inspector-cpu.png")
        view.activeHUD = .inspector(.ram)
        saveFramed("inspector-ram.png")
        view.activeHUD = .inspector(.thermal)
        saveFramed("inspector-thermal.png")
        view.fanControlState = FanControlSnapshot(
            enabled: true,
            helperInstalled: true,
            available: true,
            mode: .auto,
            actualRPM: 2150,
            targetRPM: 2150,
            minRPM: 1200,
            maxRPM: 7200
        )
        saveFramed("inspector-thermal-fanctl.png")
        view.fanControlState.mode = .custom(rpm: 4650)
        view.fanControlState.targetRPM = 4650
        view.fanSliderTargetRPM = 4650
        view.activeHUD = .fanSlider
        saveFramed("slider-fan-rpm.png")
        view.fanControlState = FanControlSnapshot()
        view.activeHUD = .inspector(.power)
        saveFramed("inspector-power.png")
        view.activeHUD = .inspector(.network)
        saveFramed("inspector-network.png")

        // 6b. Interactive AirPods Pro 2 Control Inspector (with Case charging indicator)
        view.connectedAirPodsName = "AirPods Pro"
        view.connectedAirPodsBattery = BluetoothBatteryInfo(
            deviceName: "AirPods Pro",
            left: "76%",
            right: "75%",
            caseLevel: "65%",
            main: nil,
            isLeftCharging: false,
            isRightCharging: false,
            isCaseCharging: true
        )
        view.airpodsControlSnapshot = AirPodsControlSnapshot(
            deviceID: 0,
            currentMode: .noiseCancellation,
            supportedModes: AirPodsListeningMode.displayOrder,
            canSetMode: true,
            leftPlacement: .inEar,
            rightPlacement: .inEar
        )
        view.airpodsSpriteSheet = Self.loadAirPodsSpriteSheet()
        view.airpodsInspectorStartTime = CFAbsoluteTimeGetCurrent() - 0.85
        view.activeHUD = .inspector(.airpods)
        saveFramed("inspector-airpods.png")
        view.airpodsSpriteSheet = nil
        view.airpodsControlSnapshot = nil
        view.connectedAirPodsName = nil
        view.connectedAirPodsBattery = nil

        // 7. Split Battery + Animated Mascot Cockpit (Claude, AGY, Codex) + Expanded Agent Inspector
        let sampleAgyStats = AgentSessionStats(
            harness: .agy,
            activityState: .working,
            modelName: "Gemini 4 Neon",
            planBadge: "AI PRO",
            contextUsedTokens: 290_000,
            contextWindowSize: 1_048_576,
            contextUsedPct: 28,
            cacheHitPct: 88,
            sessionInputTokens: 290_000,
            sessionOutputTokens: 433_000,
            sessionTurns: 24,
            sessionCostUSD: nil,
            dayTotalTokens: 1_820_000,
            quotas: [
                AgentQuotaBar(label: "Gem5", remainingPct: 43, resetText: "1h27"),
                AgentQuotaBar(label: "GemW", remainingPct: 66, resetText: "5d22h")
            ],
            topModels: [
                AgentModelUsage(model: "G4 Neon", tokens: 1_240_000),
                AgentModelUsage(model: "G4 Hydro", tokens: 420_000),
                AgentModelUsage(model: "G4 Flash", tokens: 160_000)
            ],
            lastActivityTime: Date().timeIntervalSince1970
        )
        let sampleClaudeStats = AgentSessionStats(
            harness: .claude,
            activityState: .working,
            modelName: "Claude Opus 4.5",
            planBadge: "MAX",
            contextUsedTokens: 142_000,
            contextWindowSize: 200_000,
            contextUsedPct: 71,
            cacheHitPct: 91,
            sessionInputTokens: 820_000,
            sessionOutputTokens: 94_000,
            sessionTurns: 19,
            sessionCostUSD: 1.84,
            dayTotalTokens: 2_100_000,
            quotas: [
                AgentQuotaBar(label: "5h", remainingPct: 74, resetText: "2h18"),
                AgentQuotaBar(label: "7d", remainingPct: 86, resetText: "4d11h")
            ],
            topModels: [
                AgentModelUsage(model: "Opus 4.5", tokens: 1_620_000),
                AgentModelUsage(model: "Sonnet 4.5", tokens: 480_000)
            ],
            lastActivityTime: Date().timeIntervalSince1970
        )
        let sampleCodexStats = AgentSessionStats(
            harness: .codex,
            activityState: .working,
            modelName: "gpt-6-luna",
            planBadge: "PLUS",
            contextUsedTokens: 96_000,
            contextWindowSize: 258_400,
            contextUsedPct: 37,
            cacheHitPct: 82,
            sessionInputTokens: 540_000,
            sessionOutputTokens: 61_000,
            sessionTurns: 14,
            sessionCostUSD: nil,
            dayTotalTokens: 601_000,
            quotas: [
                AgentQuotaBar(label: "5h", remainingPct: 81, resetText: "3h05"),
                AgentQuotaBar(label: "7d", remainingPct: 68, resetText: "3d19h")
            ],
            topModels: [
                AgentModelUsage(model: "gpt-6-luna", tokens: 601_000)
            ],
            lastActivityTime: Date().timeIntervalSince1970
        )

        var agSt = AgentHarnessState(
            activeHarness: .claude,
            runningHarnesses: [.claude, .agy, .codex],
            statsByHarness: [.agy: sampleAgyStats, .claude: sampleClaudeStats, .codex: sampleCodexStats]
        )
        view.isAudioPlaying = true
        view.activeHUD = .none
        view.agentState = agSt
        view.previewTimeOverride = 4.65 // Clawd jumping with sparkles!
        saveFramed("cockpit-mascot-claude.png")

        agSt.activeHarness = .agy
        view.agentState = agSt
        view.previewTimeOverride = 5.20 // Aero orbiting colorful planets!
        saveFramed("cockpit-mascot-agy.png")

        agSt.activeHarness = .codex
        view.agentState = agSt
        view.previewTimeOverride = 5.10 // Codi hacking matrix rain!
        saveFramed("cockpit-mascot-codex.png")

        agSt.activeHarness = .agy
        view.agentState = agSt
        view.activeHUD = .inspector(.agent)
        saveFramed("inspector-agent-agy.png")

        agSt.activeHarness = .claude
        view.agentState = agSt
        saveFramed("inspector-agent-claude.png")

        // Render a 3x6 mascot animation storyboard sheet (2x Retina zoomed for visual inspection!)
        let cellW: CGFloat = 82
        let cellH: CGFloat = 30
        let cols = 6
        let rows = 3
        let pad: CGFloat = 8
        let sheetW = CGFloat(cols) * (cellW + pad) + pad
        let sheetH = CGFloat(rows) * (cellH + pad) + pad
        let scale: CGFloat = 3.0
        let cs = CGColorSpaceCreateDeviceRGB()
        if let sctx = CGContext(
            data: nil,
            width: Int(sheetW * scale),
            height: Int(sheetH * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            sctx.scaleBy(x: scale, y: scale)
            sctx.setFillColor(NSColor(calibratedWhite: 0.06, alpha: 1.0).cgColor)
            sctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))
            let harnesses: [AgentHarness] = [.claude, .agy, .codex]
            let times: [CFAbsoluteTime] = [1.2, 4.65, 8.8, 12.9, 16.5, 20.4]
            for (r, h) in harnesses.enumerated() {
                for (c, tm) in times.enumerated() {
                    let rx = pad + CGFloat(c) * (cellW + pad)
                    let ry = sheetH - pad - CGFloat(r + 1) * cellH - CGFloat(r) * pad
                    let cell = CGRect(x: rx, y: ry, width: cellW, height: cellH)
                    sctx.setFillColor(NSColor.black.cgColor)
                    sctx.fill(cell)
                    AgentMascotRenderer.drawMascot(ctx: sctx, in: cell, harness: h, state: .working, time: tm)
                }
            }
            if let cg = sctx.makeImage(),
               let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: outDir + "/mascot-storyboard.png"))
            }
        }
        view.previewTimeOverride = nil
    }
}
