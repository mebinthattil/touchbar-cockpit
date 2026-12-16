<p align="center">
  <img src="Resources/AppIcon-1024.png" width="88" height="88" alt="TouchBarCockpit Icon" />
</p>

<h1 align="center">TouchBarCockpit</h1>

<p align="center">
  A lightweight native Swift Touch Bar daemon for Apple Silicon MacBook Pros.<br/>
  Live hardware telemetry, 60 FPS hero-morph inspectors &amp; odometer digits, AirPods Pro 2 listening-mode controls, Apple Music–style word-synced lyrics, album-art theming, eyes-free gestures, and coding-agent / build alerts — in ~19 MB RAM with zero <code>sudo</code>.
</p>

<p align="center">
  <img src="docs/screenshots/cockpit-waveform-tinted.png" alt="TouchBarCockpit OLED Telemetry Cockpit with Album-Tinted Waveform & AirPods Battery" width="100%" />
</p>

---

## Why?

Static buttons on glass without tactile feedback always lose to keyboard shortcuts. Instead of fighting your keyboard, **TouchBarCockpit** turns the full 1004×30pt Retina OLED strip into what a mechanical keyboard can't do:

1. **A zero-screen-estate hardware &amp; accessory HUD** — CPU sparkline + per-core E/P bars, unified memory &amp; swap pressure, M1/M2 SoC die temperature &amp; SMC fan RPM (splitting cleanly with active AI coding harnesses), live system draw vs. charger wattage, network throughput + VPN/Tailscale/Proxy badges (splitting 70/30 with AirPods battery when connected), and a 12-hour clock that transforms into an album-art-tinted live audio FFT waveform (with a 2.8s album cover showcase on track changes).
2. **An eyes-free analog gesture surface** — slide anywhere with **2 fingers** for volume, **3 fingers** for display brightness, or **4 fingers** for keyboard backlight, drop to 1 finger mid-drag for fine precision, and tap the right-hand `%` to dismiss immediately. Sliders restore whichever expanded view you were in when they close.
3. **Interactive AirPods Pro 2 &amp; Media surfaces** — native `BTAudioHAL` **Off / Transparent / Adaptive / Noise Cancel** controls + 60 FPS rotating AirPods Pro 2 model, and a dynamic album-art-themed Media Overlay with Spotify-iOS track swipes, 60 FPS word-by-word karaoke lyrics, and a 3-row animated micro-LED matrix scrubber.
4. **An ambient peripheral alert strip** — gently glows warm amber when your coding agent (Antigravity, Claude Code, Codex) finishes its turn, or emerald/coral when a long-running shell build/test finishes.

---

## Views &amp; Features

### Hardware Telemetry + Dynamic Island Waveform + AirPods Slot
<img src="docs/screenshots/cockpit-waveform-tinted.png" alt="Telemetry Cockpit with Album-Tinted Waveform & 70/30 AirPods Slot" width="100%" />
<img src="docs/screenshots/cockpit-art-flash.png" alt="Track-Change Album Cover Showcase" width="100%" />

* **60 FPS Odometer Digits &amp; Hero-Morph Transitions** — SwiftUI-style `.contentTransition(.numericText())` rolling digits across telemetry counters, media elapsed time, and slider percentages. Tapping any home panel smoothly morphs open a full-width live inspector at **60 FPS** and collapses seamlessly back into that panel on close.
* **CPU &amp; RAM** — 48s rolling sparkline + per-core E/P load bars; segmented Activity Monitor bar (`Active` / `Wired` / `Compressed`) + swap alert badge. Tap for live expanded inspectors with top 3 processes (native `libproc` + `KERN_PROCARGS2`, zero `/bin/ps` forks).
* **SoC Thermal &amp; Active Coding Harness Slot** — Live die temperature (`IOHIDEventSystemClient`) and SMC fan RPM (`AppleSMC`). Automatically splits 50/50 only while **Claude Code** (animated Clawd mascot), **Antigravity**, or **Codex** has an active session — tap the harness half for live context window %, quotas, cache hit %, and 24h model usage.
* **Dual Power (1 Hz SMC)** — Real-time `PSTR` (system draw) and `PDTR` (charger pull) straight from `AppleSMC` every second.
* **Network &amp; 70/30 AirPods Battery Split** — Live `↓ / ↑` throughput with dual sparklines and `T` (Tailscale) / `V` (VPN) / `P` (proxy) badges. When AirPods are connected, splits 70/30 with GPU-composited 60 FPS rotating AirPods + MagSafe Case icons, live buds + case percentages, and event-driven emerald **`⚡`** charging indicators via native IOKit Accessory Power Sources (falling back to cached case battery when the case lid is closed and asleep).
* **Album-Tinted Waveform &amp; Track-Change Art** — Native CoreAudio Process Tap + `vDSP` FFT waveform harmonized to the current song's album cover. On song changes, smoothly displays the new album cover for 2.8 seconds before crossfading back into the waveform.

### Interactive AirPods Pro 2 Control Center &amp; 60 FPS Connect Toast
<img src="docs/screenshots/inspector-airpods.png" alt="Interactive AirPods Pro 2 Listening Mode & Battery Inspector" width="100%" />
<img src="docs/screenshots/toast-airpods.png" alt="60 FPS Rotating AirPods Pro 2 Battery Toast" width="100%" />

* **Tap the home AirPods slot** to open a persistent, full-width AirPods Control Inspector (60 FPS morph open/close, never auto-dismisses).
* **Native Listening Mode Controls (`BTAudioHAL`)** — 1-tap instant switching between **Off**, **Transparent**, **Adaptive**, and **Noise Cancel** via native CoreAudio (`'lstm'`/`'lsms'`, < 1 ms, zero subprocesses), with live CoreAudio listeners so squeezing your AirPods stem or removing an earbud updates the Touch Bar in real time.
* **60 FPS Rotating AirPods Pro 2 + Live In-Ear &amp; Charging Detection** — Lazily loaded 360-frame transparent OLED sprite sheet (freed immediately on dismiss for 0 extra idle RAM) alongside `L` / `R` / `CASE` battery chips with real-time per-part **`⚡`** charging bolts + emerald rim highlights (zero-fork IOKit `IOPSCopyPowerSourcesByType` + `IOPSAccNotificationCreateRunLoopSource`) and live `BOTH IN EAR` / `LEFT IN EAR` / `RIGHT IN EAR` status.
* **Event-Driven Connect Toast** — Automatically pops a 5.2s Dynamic Island toast with the 60 FPS rotating AirPods Pro 2 and battery levels whenever AirPods connect (zero polling).

### Media Overlay, 60 FPS Word-Synced Lyrics &amp; Matrix Scrubbers
<img src="docs/screenshots/media-overlay-lyrics.png" alt="Media Overlay with Album-Art Theme, 60fps Word-Synced Lyrics, and Matrix Scrubber" width="100%" />
<img src="docs/screenshots/media-overlay.png" alt="Media Overlay with Expanded Animated Matrix Scrubber" width="100%" />
<img src="docs/screenshots/media-overlay-browser.png" alt="YouTube & Browser Bi-Directional Broadcast Matrix Scrubber" width="100%" />
<img src="docs/screenshots/media-overlay-browser-jog.png" alt="YouTube & Browser Active Directional Shuttle Jog Scrubber" width="100%" />

* **Album-Art Dynamic Color Theming** — Samples the dominant OLED-vibrant hue from the current album cover once per track and smoothly crossfades across Play/Pause, the lyrics glow, the matrix scrubber, and the home waveform.
* **Spotify-iOS Track Swipe + Full Multi-Artist Support** — Swipe left/right on the song metadata to skip to the Next / Previous track (removing dedicated prev/next buttons to expand lyrics to **360pt**). Fetches full collaborating artist lists per Spotify track ID with marquee scrolling.
* **60 FPS Apple Music–Style Word-Synced Lyrics** — Sub-pixel feathered liquid-light sweep across words/syllables (TTML via Better Lyrics / Unison, with LRCLIB fallback) and Apple-style fade-out/fade-in line transitions. **Swipe left/right** on lyrics to jump lines; **hold 0.4s + slide** for live per-track **Sync Nudge** (`±0.1s` steps).
* **Ultrathink-Inspired Animated Matrix Scrubbers** — Lively 3-row iridescent micro-LED lattice harmonized to the album cover's palette with white-hot crest sparkles and a 2×-height glowing playhead cursor (pauses cleanly when playback pauses). For **YouTube, browsers, and universal macOS audio**, switches to a **Bi-Directional Broadcast &amp; Shuttle Matrix** with live FFT-reactive waves radiating from the center tape-head while playing and directional `>` / `<` chevron shuttle waves + floating `+20s` / `-10s` badge when jogging.

### Hardware Fan Control &amp; 60 FPS Turbine Matrix Slider (Opt-In)
<img src="docs/screenshots/inspector-thermal-fanctl.png" alt="Thermal Inspector with Opt-In AUTO / MAX / CUSTOM Fan Controls" width="100%" />
<img src="docs/screenshots/slider-fan-rpm.png" alt="60 FPS Turbine Wind-Tunnel Micro-LED Matrix Fan RPM Slider" width="100%" />

* **Off by Default (Zero `sudo` Out of the Box)** — TouchBarCockpit runs 100% unprivileged by default with a read-only Thermal Inspector. Enable **`Fan Control (SMC Helper)`** anytime from the Menu Bar for a one-time Touch ID / password install (and 1-click **`Uninstall Fan Helper…`** to remove it cleanly).
* **Minimal, Auditable SMC Helper (`Sources/TouchBarFanCtl/main.c`)** — Dependency-free C binary installed to `/usr/local/libexec/touchbar-fanctl` (`root:wheel`, `0755`) with a `visudo`-validated `/etc/sudoers.d/touchbar-fanctl` rule. Strictly allowlisted to `status`, `auto`, `max`, or `rpm` clamped within your Mac's hardware `[F0Mn, F0Mx]` limits — cannot write arbitrary SMC keys.
* **`AUTO` · `MAX` · `CUSTOM` Controls &amp; 60 FPS Turbine Matrix Slider** — Inside the expanded Thermals view, tap **`AUTO`**, **`MAX`** (full blast), or **`CUSTOM`** to open a 60 FPS aerodynamic wind-tunnel micro-LED matrix slider with an RPM-coupled spinning turbine icon, live velocity-scaled chevron slipstream gusts, rolling odometer target RPM, and a physical `ACTUAL` RPM catch-up wavefront. Automatically resets fans back to macOS **Auto** whenever TouchBarCockpit quits.

### Eyes-Free Volume, Display Brightness &amp; Keyboard Backlight Sliders
<img src="docs/screenshots/slider-volume.png" alt="Volume Slider HUD" width="100%" />
<img src="docs/screenshots/slider-keyboard.png" alt="4-Finger Keyboard Backlight Slider HUD" width="100%" />

* **2-finger slide anywhere** → Volume (`1/64` native HID steps + macOS HUD). **2-finger tap** → Mute toggle.
* **3-finger slide anywhere** → Built-in display brightness (55 ms arrival guard so landing 4 fingers never bumps display brightness).
* **4-finger slide anywhere** → Keyboard backlight brightness (`light.min` / `light.max`, lavender OLED slider).
* **60 FPS rolling `%` digits &amp; instant dismiss** — Drop to 1 finger mid-drag for `0.65×` fine precision; tap the right-hand `%` readout to dismiss immediately; automatically returns to whichever expanded view (Media / Inspector / AirPods) was open before swiping.

### Coding Agent &amp; Long-Command Completion Alerts
<img src="docs/screenshots/agent-flash.png" alt="Full-Width Amber Agent Alert" width="100%" />
<img src="docs/screenshots/flash-cmd-ok.png" alt="Long-Command Build Success Flash" width="100%" />
<img src="docs/screenshots/flash-cmd-fail.png" alt="Long-Command Build Failure Flash" width="100%" />

* **Terminal-Aware Agent Alerts** — Full-width 3.2s warm amber breathing glow when Antigravity, Claude Code, or Codex finishes its turn. Persists a **`✦ <AGENT> WAITING`** badge in the thermal slot **only when you're outside your terminal** (clears automatically when switching back to Ghostty, kitty, iTerm2, Warp, or Terminal).
* **Long-Command / Build Flashes** — Source `Scripts/shell-cmd-hook.zsh` in `~/.zshrc` for zero-polling zsh notifications: any non-interactive command taking `≥ 10s` flashes full-width emerald (`✓ SWIFT BUILD DONE · 18s`) or coral (`✕ PYTEST FAILED · 12s`) for 3 seconds (tap to dismiss).

### On-Call One-Tap OS-Wide Mic Mute (Opt-In)
<img src="docs/screenshots/flash-mic-request.png" alt="Full-Width Mic Requested While OS Muted Alert with 1-Tap Unmute" width="100%" />
<img src="docs/screenshots/cockpit-mic-muted.png" alt="Far-Right On-Call OS Mic Muted Pill" width="100%" />
<img src="docs/screenshots/cockpit-mic-live.png" alt="Far-Right On-Call OS Mic Live Pill" width="100%" />

* **Zero Idle Cost &amp; Unmuted by Default** — Both **Mute Microphone (OS-Wide)** and **Keep Mic Muted When Idle** are **off (unmuted) by default** so fresh installs never surprise you. Enable either anytime from the Menu Bar.
* **Event-Driven On-Call Pill** — Only appears on the far right (`LIVE` / `MUTED`) while an app is actively using a microphone. Tap once to hard-mute or unmute every real input device across macOS (hardware mute + input gain with saved per-device gain restoration and readback verification).
* **Mic-Request Alert Flash** — When an app opens your microphone while OS mute is active, TouchBarCockpit keeps WebRTC/HFP from silently unmuting you and flashes a full-width crimson **`<APP> WANTS MIC · OS MUTED`** banner with a 1-tap emerald **`UNMUTE`** button on the right. Cleanly restores all microphones if the app quits.

---

## Controls Cheat Sheet

| Gesture / Action | Behavior |
| :--- | :--- |
| **2-finger slide anywhere** | Adjust volume (drop to 1 finger for fine control) |
| **2-finger tap anywhere** | Toggle mute |
| **3-finger slide anywhere** | Adjust display brightness (drop to 1 finger for fine control) |
| **4-finger slide anywhere** | Adjust keyboard backlight (drop to 1 finger for fine control) |
| **Tap right-hand `%` on slider** | Dismiss slider immediately (returns to previous expanded view or home) |
| **Tap waveform / clock** | Morph open pinned Media Overlay without pausing |
| **Long-press anywhere (~0.4s)** | Pause media &amp; open auto-dismissing Media Overlay |
| **Swipe song title/art (Media)** | Spotify-iOS swipe left = Next track, swipe right = Previous track |
| **Swipe / Hold lyrics (Media)** | Swipe = jump prev/next line; Hold 0.4s + slide = live sync nudge (`±0.1s`) |
| **Tap AirPods slot (Home)** | Morph open persistent AirPods Pro 2 Control Center (Off/Trans/Adaptive/ANC) |
| **Tap any telemetry panel** | 60 FPS hero-morph into live expanded Inspector (CPU/RAM/Thermal/Agent/Power/Net) |
| **Tap `AUTO` / `MAX` / `CUSTOM` (Thermal)** | Switch MacBook fan speed or open the 60 FPS Turbine Matrix RPM slider (opt-in) |
| **Tap `LIVE` / `MUTED` (On-Call)** | Toggle OS-wide microphone mute across all real input devices |
| **Single-tap `Fn`** | Pause cockpit &amp; restore macOS's native Touch Bar (tap `Fn` again to resume) |
| **Menu bar Touch Bar icon** | Live summary, OS Mic Mute &amp; Idle Auto-Mute, Fan Control (SMC Helper), Keep Awake, Pause/Resume, Re-attach, Quit |

---

## Quick Start

### Requirements
* Apple Silicon MacBook Pro with Touch Bar (M1 / M2 13")
* macOS 14.2+ (uses CoreAudio Process Taps)
* Xcode Command Line Tools (`xcode-select --install`)

### Build &amp; Run
```bash
git clone https://github.com/mebinthattil/touchbar-cockpit.git
cd touchbar-cockpit
./Scripts/build-app.sh
open build/TouchBarCockpit.app
```

> `build-app.sh` automatically signs with your local `Apple Development` certificate if present so macOS permissions persist across rebuilds (falling back to ad-hoc signing otherwise).

### Auto-Start at Login (Optional)
```bash
./Scripts/install-launchagent.sh

# To uninstall:
./Scripts/install-launchagent.sh --uninstall
```

### Recommended One-Time Setup
1. **Accessibility (for native macOS HUD popups &amp; zero-polling `Fn` tap):** Click the menu bar Touch Bar icon → **Enable macOS HUD Popup (Grant Accessibility)...** and enable `TouchBarCockpit`.
2. **Disable `Fn` Emoji Picker (optional):** Set **System Settings → Keyboard → Press 🌐 key to → Do Nothing** (or run `defaults write com.apple.HIToolbox AppleFnUsageType -int 0`).
3. **System Audio Recording Only &amp; Automation:** macOS will prompt once when you play audio (for the live FFT waveform) and once when opening Media Overlay with Apple Music or Spotify (for album art &amp; scrubbing).

---

## Agent &amp; Shell Hooks

Trigger alerts from any local script via CLI flags (~4 ms, zero-polling `DistributedNotificationCenter`):

```bash
# Agent turn-complete warm amber flash
build/TouchBarCockpit.app/Contents/MacOS/TouchBarCockpit --flash "Claude"

# Long-command completion emerald / coral flash
build/TouchBarCockpit.app/Contents/MacOS/TouchBarCockpit --cmd-done ok 18s "swift build"
build/TouchBarCockpit.app/Contents/MacOS/TouchBarCockpit --cmd-done fail 12s "pytest"

# Preview the 60 FPS rotating AirPods Pro 2 battery toast
build/TouchBarCockpit.app/Contents/MacOS/TouchBarCockpit --airpods-toast
```

* **Zsh Long-Command Hook:** Source `Scripts/shell-cmd-hook.zsh` in your `~/.zshrc` (flashes for non-interactive commands ≥ 10s).
* **Antigravity / Claude Code / Codex:** Wire `Stop` / `notify` hooks to `Scripts/notify-agent-ready.sh` or `Scripts/codex-notify-wrapper.sh`.
* **Remote SSH Alerts (Zero-Polling Authenticated Unix Socket):** Forward `RemoteForward 127.0.0.1:47891 ~/.cache/touchbar-cockpit/alert.sock` over SSH and send `v1 <token> <agent>\n` or `v1 <token> cmd:ok:<dur>:<cmd>\n` (token at `~/.cache/touchbar-cockpit/alert.token`, `0600`).

---

## Project Structure

```text
Sources/
├── CPrivateAPIs/                   # DFRFoundation, DisplayServices, Keyboard Backlight, AppleSMC, IOHID, libproc, ARM64 atomics
└── TouchBarCockpit/
    ├── main.swift                  # Bootstrap, single-instance guard, --flash / --cmd-done / --airpods-toast / --render-screenshots
    ├── AppDelegate.swift           # Coalesced 1 Hz loop, event-driven Fn toggle, sleep/wake, AirPods & terminal focus observers
    ├── RemoteAlertSocketServer.swift # Zero-polling kqueue Unix socket listener for token-authenticated SSH alerts
    ├── Telemetry/                  # CPUSampler, MemorySampler, ThermalSampler, PowerSampler, NetworkSampler, AgentHarnessMonitor, AudioSpectrumTap
    ├── Controls/                   # AudioController (+ BTAudioHAL AirPods modes), BrightnessController, MediaController, LyricsProvider, KeepAwakeManager
    └── UI/                         # TouchBarController, CockpitView (CoreGraphics OLED + 60fps morphs/matrix/AirPods), NumericTextRoller, AgentMascotRenderer
Resources/
├── AppIcon.icns / AppIcon-1024.png # App icon
└── airpods_pro_2_sheet.png         # 360-frame 60 FPS transparent OLED rotating AirPods Pro 2 sprite sheet
Scripts/
├── build-app.sh                    # Release build, .app packaging, Apple Development / ad-hoc signing
├── install-launchagent.sh          # Login LaunchAgent installer / uninstaller
├── shell-cmd-hook.zsh              # Zero-polling zsh preexec/precmd hook for long commands (>= 10s)
├── notify-agent-ready.sh           # Hook script for Antigravity / Claude Code
└── codex-notify-wrapper.sh         # Codex notify wrapper
```

---

## License

[MIT](LICENSE)
