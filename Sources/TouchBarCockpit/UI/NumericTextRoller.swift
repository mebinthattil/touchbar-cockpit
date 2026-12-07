import AppKit
import CoreGraphics

/// CoreGraphics replica of SwiftUI's `.contentTransition(.numericText())`
/// with per-digit slot diffing, direction-aware odometer rolling (count up vs down),
/// critically damped Apple spring curve, sub-pixel glyph positioning, and zero-idle-CPU
/// 60 FPS burst invalidation (auto-stops immediately when digits settle).
final class NumericTextRoller {
    enum Alignment {
        case left
        case right
        case center
    }

    private struct SlotState {
        var currentText: String
        var previousText: String?
        var transitionStart: CFAbsoluteTime
        var direction: CGFloat // +1 = counting up (roll upward), -1 = counting down (roll downward)
        var dirtyRect: NSRect
    }

    static let duration: TimeInterval = 0.24

    private var slots: [String: SlotState] = [:]
    var onNeedsAnimation: (() -> Void)?

    /// Clears a specific key (e.g. when switching tracks so elapsed time doesn't roll from previous song).
    func reset(key: String) {
        slots.removeValue(forKey: key)
    }

    /// Clears all keys sharing a prefix (e.g. "home." or "media.").
    func resetPrefix(_ prefix: String) {
        for k in Array(slots.keys) where k.hasPrefix(prefix) {
            slots.removeValue(forKey: k)
        }
    }

    /// Returns the union of dirty rects for all currently-animating slots, or nil once all animations settle.
    func activeDirtyRect(at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> NSRect? {
        var unionRect: NSRect? = nil
        for (key, st) in slots {
            guard st.previousText != nil else { continue }
            let elapsed = now - st.transitionStart
            if elapsed >= 0 && elapsed < Self.duration {
                if let existing = unionRect {
                    unionRect = existing.union(st.dirtyRect)
                } else {
                    unionRect = st.dirtyRect
                }
            } else if elapsed >= Self.duration {
                slots[key]?.previousText = nil
            }
        }
        return unionRect
    }

    /// Draws numeric text with per-character rolling odometer transitions when the string changes.
    func draw(
        ctx: CGContext,
        key: String,
        text: String,
        anchorX: CGFloat,
        y: CGFloat,
        alignment: Alignment,
        font: NSFont,
        color: NSColor,
        animate: Bool = true,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: font]
        let textSize = (text as NSString).size(withAttributes: baseAttrs)
        let lineH = ceil(textSize.height)

        let startX: CGFloat
        switch alignment {
        case .left:
            startX = anchorX
        case .right:
            startX = anchorX - textSize.width
        case .center:
            startX = anchorX - textSize.width / 2.0
        }

        // Tight vertical clip box so rolling digits emerge/vanish cleanly without bleeding into adjacent rows
        let padV: CGFloat = 1.0
        let clipRect = CGRect(
            x: startX - 4.0,
            y: y - padV,
            width: textSize.width + 8.0,
            height: lineH + padV * 2.0
        )

        var state = slots[key]
        if var existing = state {
            if existing.currentText != text {
                if animate {
                    let dir = Self.inferDirection(from: existing.currentText, to: text)
                    existing.previousText = existing.currentText
                    existing.currentText = text
                    existing.transitionStart = now
                    existing.direction = dir
                    existing.dirtyRect = existing.dirtyRect.union(clipRect).insetBy(dx: -2, dy: -1)
                    slots[key] = existing
                    state = existing
                    onNeedsAnimation?()
                } else {
                    existing.previousText = nil
                    existing.currentText = text
                    existing.transitionStart = 0
                    existing.dirtyRect = clipRect
                    slots[key] = existing
                    state = existing
                }
            } else {
                existing.dirtyRect = clipRect
                slots[key] = existing
                state = existing
            }
        } else {
            let fresh = SlotState(
                currentText: text,
                previousText: nil,
                transitionStart: 0,
                direction: 1.0,
                dirtyRect: clipRect
            )
            slots[key] = fresh
            state = fresh
        }

        guard let st = state else { return }

        // Fast path: stationary (no active transition)
        guard animate, let prevText = st.previousText else {
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            (text as NSString).draw(at: NSPoint(x: startX, y: y), withAttributes: attrs)
            return
        }

        let rawP = (now - st.transitionStart) / Self.duration
        if rawP >= 1.0 || rawP < 0.0 {
            slots[key]?.previousText = nil
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            (text as NSString).draw(at: NSPoint(x: startX, y: y), withAttributes: attrs)
            return
        }

        // Snappy critically-damped Apple spring curve normalized to [0, 1]
        let k = 8.5
        let norm = 1.0 - (1.0 + k) * exp(-k)
        let springP = CGFloat((1.0 - (1.0 + k * rawP) * exp(-k * rawP)) / norm)

        // Smooth cross-dissolve alpha curves (outgoing fades cleanly slightly before midpoint)
        let outP = min(1.0, rawP / 0.72)
        let outAlpha = CGFloat(1.0 - outP * outP * (3.0 - 2.0 * outP))
        let inP = min(1.0, max(0.0, (rawP - 0.08) / 0.92))
        let inAlpha = CGFloat(1.0 - pow(1.0 - inP, 2.4))

        let travel: CGFloat = min(10.5, max(7.0, lineH * 0.76))
        let dir = st.direction

        let newChars = Array(text)
        let oldChars = Array(prevText)

        // Compute per-character X positions for the new string
        var charXs: [CGFloat] = []
        charXs.reserveCapacity(newChars.count)
        var prefix = ""
        for ch in newChars {
            let xOff = prefix.isEmpty ? 0 : (prefix as NSString).size(withAttributes: baseAttrs).width
            charXs.append(startX + xOff)
            prefix.append(ch)
        }

        // Align old vs new characters from the right when right-aligned (or when suffix units match, e.g. "9%" -> "10%")
        let alignFromRight = (alignment == .right) || (newChars.count != oldChars.count && newChars.last == oldChars.last)

        let solidAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let outAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color.withAlphaComponent(color.alphaComponent * outAlpha)]
        let inAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color.withAlphaComponent(color.alphaComponent * inAlpha)]

        ctx.saveGState()
        ctx.clip(to: clipRect)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.setShouldSubpixelQuantizeFonts(false)

        for i in 0..<newChars.count {
            let newCh = newChars[i]
            let oldIdx = alignFromRight ? (oldChars.count - (newChars.count - i)) : i
            let oldCh: Character? = (oldIdx >= 0 && oldIdx < oldChars.count) ? oldChars[oldIdx] : nil
            let cx = charXs[i]

            if oldCh == newCh {
                // Unchanged digit/punctuation stays rock-steady!
                (String(newCh) as NSString).draw(at: NSPoint(x: cx, y: y), withAttributes: solidAttrs)
            } else {
                // Outgoing character rolls out smoothly
                if let oc = oldCh, outAlpha > 0.01 {
                    let outY = y + dir * travel * springP
                    (String(oc) as NSString).draw(at: NSPoint(x: cx, y: outY), withAttributes: outAttrs)
                }
                // Incoming character rolls in smoothly from opposite edge
                if inAlpha > 0.01 {
                    let inY = y - dir * travel * (1.0 - springP)
                    (String(newCh) as NSString).draw(at: NSPoint(x: cx, y: inY), withAttributes: inAttrs)
                }
            }
        }

        ctx.restoreGState()
    }

    /// Infers numeric roll direction (+1 = increasing / roll up, -1 = decreasing / roll down)
    /// supporting time strings (`1:48`, `9:40:47`) and standard numbers (`24%`, `14.4W`, `11.2/16G`, `48°C`).
    private static func inferDirection(from oldStr: String, to newStr: String) -> CGFloat {
        if let oldVal = extractComparableValue(oldStr),
           let newVal = extractComparableValue(newStr),
           abs(newVal - oldVal) > 0.0001 {
            return newVal > oldVal ? 1.0 : -1.0
        }
        return 1.0
    }

    private static func extractComparableValue(_ s: String) -> Double? {
        // Time format: m:ss or h:mm:ss
        if s.contains(":") {
            let parts = s.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2 {
                return parts[0] * 60.0 + parts[1]
            } else if parts.count == 3 {
                return parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]
            }
        }
        // First numeric token (handles "24%", "11.2/16G", "48°C", "14.4W", etc.)
        var numBuf = ""
        var seenDigit = false
        for ch in s {
            if ch.isNumber || (ch == "." && seenDigit && !numBuf.contains(".")) {
                numBuf.append(ch)
                seenDigit = true
            } else if seenDigit {
                break
            }
        }
        return Double(numBuf)
    }

    /// Seed a preview mid-roll state for deterministic Retina screenshot verification.
    func seedPreviewRoll(key: String, from oldText: String, to newText: String, progress: Double, now: CFAbsoluteTime) {
        let dir = Self.inferDirection(from: oldText, to: newText)
        slots[key] = SlotState(
            currentText: newText,
            previousText: oldText,
            transitionStart: now - Self.duration * min(0.99, max(0.01, progress)),
            direction: dir,
            dirtyRect: .zero
        )
    }
}
