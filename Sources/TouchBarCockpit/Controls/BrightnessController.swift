import Foundation
import CPrivateAPIs

final class BrightnessController {
    static let shared = BrightnessController()

    func getDisplayBrightness() -> Float {
        var val: Float = 0.5
        if TBGetDisplayBrightness(&val) {
            return val
        }
        return 0.5
    }

    @discardableResult
    func setDisplayBrightness(_ value: Float, showOSD: Bool = true) -> Float {
        let clamped = max(0.0, min(1.0, value))
        TBSetDisplayBrightness(clamped)
        if showOSD {
            TBShowBrightnessOSD(clamped)
        }
        return clamped
    }

    /// Fine-grained 1/64th native macOS HID brightness step (triggers real macOS 27 HUD!)
    func nudgeDisplayBrightnessFine(steps: Int) {
        guard steps != 0 else { return }
        if TBIsAccessibilityTrusted(false) {
            let key: Int32 = steps > 0 ? 2 : 3 // NX_KEYTYPE_BRIGHTNESS_UP=2, DOWN=3
            let count = min(8, abs(steps))
            for _ in 0..<count {
                TBPostAuxKey(key, true)
            }
            return
        }
        _ = setDisplayBrightness(getDisplayBrightness() + Float(steps) / 64.0, showOSD: true)
    }

    func getKeyboardBrightness() -> Float {
        return max(0.0, min(1.0, TBGetKeyboardBrightness()))
    }

    @discardableResult
    func setKeyboardBrightness(_ value: Float, showOSD: Bool = true) -> Float {
        let clamped = max(0.0, min(1.0, value))
        TBSetKeyboardBrightness(clamped)
        if showOSD {
            TBShowKeyboardBrightnessOSD(clamped)
        }
        return clamped
    }

    /// Fine-grained 1/64th native macOS HID keyboard backlight step (triggers native macOS HUD when Accessibility granted!)
    func nudgeKeyboardBrightnessFine(steps: Int) {
        guard steps != 0 else { return }
        if TBIsAccessibilityTrusted(false) {
            let key: Int32 = steps > 0 ? 21 : 22 // NX_KEYTYPE_ILLUMINATION_UP=21, DOWN=22
            let count = min(8, abs(steps))
            for _ in 0..<count {
                TBPostAuxKey(key, true)
            }
            return
        }
        _ = setKeyboardBrightness(getKeyboardBrightness() + Float(steps) / 64.0, showOSD: true)
    }
}
