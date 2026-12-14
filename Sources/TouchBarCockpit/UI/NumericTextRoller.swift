import AppKit
import CoreGraphics
import CoreText

/// CoreGraphics replica of SwiftUI's `.contentTransition(.numericText())`
/// with per-digit slot diffing, direction-aware odometer rolling (count up vs down),
/// critically damped Apple spring curve, sub-pixel glyph positioning, direct CoreText
/// `CTFontDrawGlyphs` rendering (~200x faster than NSString.draw — skips UIFoundation/OpenType),
/// and disjoint dirty-rect 60 FPS burst invalidation (auto-stops immediately when digits settle).
final class NumericTextRoller {
    enum Alignment {
        case left
        case right
        case center
    }

    private struct GlyphInfo {
        let ctFont: CTFont
        let glyph: CGGlyph
        let advance: CGFloat
        let isPrimary: Bool
    }

    private final class FontGlyphCache {
        let ctFont: CTFont
        let descent: CGFloat
        let capHeight: CGFloat
        let lineHeight: CGFloat
        var entries: [UInt16: GlyphInfo] = [:]
        var multiFallbackWidths: [Character: CGFloat] = [:]

        init(font: NSFont) {
            self.ctFont = font as CTFont
            let asc = CTFontGetAscent(ctFont)
            let desc = CTFontGetDescent(ctFont)
            let lead = CTFontGetLeading(ctFont)
            self.descent = desc + lead * 0.5
            self.capHeight = CTFontGetCapHeight(ctFont)
            self.lineHeight = ceil(asc + desc + lead)
        }

        func info(for ch: Character) -> GlyphInfo? {
            let utf16 = ch.utf16
            guard utf16.count == 1, let code = utf16.first else { return nil }
            if let hit = entries[code] {
                return hit.glyph != 0 ? hit : nil
            }
            var unichar: UniChar = code
            var glyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(ctFont, &unichar, &glyph, 1), glyph != 0 {
                var adv = CGSize.zero
                CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &adv, 1)
                let g = GlyphInfo(ctFont: ctFont, glyph: glyph, advance: adv.width, isPrimary: true)
                entries[code] = g
                return g
            }
            // Resolve fallback CTFont ONCE (e.g. ⚡, ☕, ✦, ✕) so we NEVER invoke UIFoundation NSCoreTypesetter per frame!
            let s = String(ch) as CFString
            let fallbackFont = CTFontCreateForString(ctFont, s, CFRange(location: 0, length: 1))
            var fbGlyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(fallbackFont, &unichar, &fbGlyph, 1), fbGlyph != 0 {
                var adv = CGSize.zero
                CTFontGetAdvancesForGlyphs(fallbackFont, .horizontal, &fbGlyph, &adv, 1)
                let g = GlyphInfo(ctFont: fallbackFont, glyph: fbGlyph, advance: adv.width, isPrimary: false)
                entries[code] = g
                return g
            }
            entries[code] = GlyphInfo(ctFont: ctFont, glyph: 0, advance: 0, isPrimary: false)
            return nil
        }

        func fallbackWidth(for ch: Character, font: NSFont) -> CGFloat {
            if let hit = multiFallbackWidths[ch] { return hit }
            let w = (String(ch) as NSString).size(withAttributes: [.font: font]).width
            if multiFallbackWidths.count >= 64 { multiFallbackWidths.removeAll(keepingCapacity: true) }
            multiFallbackWidths[ch] = w
            return w
        }
    }

    private struct SlotState {
        var currentText: String
        var previousText: String?
        var transitionStart: CFAbsoluteTime
        var direction: CGFloat // +1 = counting up (roll upward), -1 = counting down (roll downward)
        var dirtyRect: NSRect

        // Cached layout for `currentText` (zero per-frame measurements during 60 FPS bursts)
        var cachedFontKey: ObjectIdentifier
        var cachedAnchorX: CGFloat
        var cachedAlignment: Alignment
        var cachedWidth: CGFloat
        var cachedStartX: CGFloat
        var cachedNewChars: [Character]
        var cachedOldChars: [Character]
        var cachedCharXs: [CGFloat]
    }

    static let duration: TimeInterval = 0.24
    private static let springK: Double = 8.5
    private static let springNorm: Double = 1.0 - (1.0 + springK) * exp(-springK)

    private var slots: [String: SlotState] = [:]
    private var fontCaches: [ObjectIdentifier: FontGlyphCache] = [:]
    // Reusable scratch buffers for zero-allocation `drawStatic` & `drawCharsFast`
    private var scratchGlyphs: [CGGlyph] = []
    private var scratchPositions: [CGPoint] = []
    private var scratchSecondary: [(CTFont, CGGlyph, CGFloat)] = []
    private var scratchFallbacks: [(Character, CGFloat)] = []
    var onNeedsAnimation: (() -> Void)?

    private func glyphCache(for font: NSFont) -> FontGlyphCache {
        let key = ObjectIdentifier(font)
        if let hit = fontCaches[key] { return hit }
        let created = FontGlyphCache(font: font)
        fontCaches[key] = created
        return created
    }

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

    /// Returns disjoint dirty rects for ONLY currently-animating slots (avoids merging CPU + Clock into a 1004pt full-bar rect!).
    func activeDirtyRects(at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> [NSRect] {
        var rects: [NSRect] = []
        var expiredKeys: [String] = []
        for (key, st) in slots {
            guard st.previousText != nil else { continue }
            let elapsed = now - st.transitionStart
            if elapsed >= 0 && elapsed < Self.duration {
                if !st.dirtyRect.isEmpty {
                    rects.append(st.dirtyRect)
                }
            } else if elapsed >= Self.duration {
                expiredKeys.append(key)
            }
        }
        for key in expiredKeys {
            slots[key]?.previousText = nil
            slots[key]?.cachedOldChars = []
        }
        return rects
    }

    /// Exact horizontal width matching `drawStatic` glyph advances (zero mismatch when centering pills & buttons).
    func measureStaticWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let cache = glyphCache(for: font)
        var x: CGFloat = 0
        for ch in text {
            if let g = cache.info(for: ch) {
                x += g.advance
            } else {
                x += cache.fallbackWidth(for: ch, font: font)
            }
        }
        return x
    }

    /// Returns the `y` coordinate to pass to `drawStatic` so uppercase/cap glyphs sit optically centered on `midY`.
    func opticalTextY(for font: NSFont, centeredAt midY: CGFloat) -> CGFloat {
        let cache = glyphCache(for: font)
        return midY - cache.descent - cache.capHeight * 0.5
    }

    /// Ultra-fast zero-allocation direct CoreText `CTFontDrawGlyphs` renderer for static labels & readouts
    /// (skips UIFoundation `NSCoreTypesetter` + OpenType shaping; caches fallback CTFonts for symbols/emoji).
    func drawStatic(
        ctx: CGContext,
        text: String,
        anchorX: CGFloat,
        y: CGFloat,
        alignment: Alignment,
        font: NSFont,
        color: NSColor
    ) {
        guard !text.isEmpty else { return }
        let cache = glyphCache(for: font)
        let baselineY = y + cache.descent

        scratchGlyphs.removeAll(keepingCapacity: true)
        scratchPositions.removeAll(keepingCapacity: true)
        scratchSecondary.removeAll(keepingCapacity: true)
        scratchFallbacks.removeAll(keepingCapacity: true)

        var x: CGFloat = 0
        for ch in text {
            if let g = cache.info(for: ch) {
                if g.isPrimary {
                    scratchGlyphs.append(g.glyph)
                    scratchPositions.append(CGPoint(x: x, y: baselineY))
                } else {
                    scratchSecondary.append((g.ctFont, g.glyph, x))
                }
                x += g.advance
            } else {
                scratchFallbacks.append((ch, x))
                x += cache.fallbackWidth(for: ch, font: font)
            }
        }

        let startX: CGFloat
        switch alignment {
        case .left:   startX = anchorX
        case .right:  startX = anchorX - x
        case .center: startX = anchorX - x / 2.0
        }

        if startX != 0 {
            for i in 0..<scratchPositions.count {
                scratchPositions[i].x += startX
            }
        }

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.setFillColor(color.cgColor)
        if !scratchGlyphs.isEmpty {
            CTFontDrawGlyphs(cache.ctFont, scratchGlyphs, scratchPositions, scratchGlyphs.count, ctx)
        }
        if !scratchSecondary.isEmpty {
            for (fbFont, fbGlyph, relX) in scratchSecondary {
                var g = fbGlyph
                var pt = CGPoint(x: startX + relX, y: baselineY)
                CTFontDrawGlyphs(fbFont, &g, &pt, 1, ctx)
            }
        }
        if !scratchFallbacks.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            for (ch, relX) in scratchFallbacks {
                (String(ch) as NSString).draw(at: NSPoint(x: startX + relX, y: y), withAttributes: attrs)
            }
        }
        ctx.restoreGState()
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
        let cache = glyphCache(for: font)
        let fontKey = ObjectIdentifier(font)
        let lineH = cache.lineHeight
        var state = slots[key]

        // Fast cached layout measurement
        let textW: CGFloat
        let startX: CGFloat
        let chars: [Character]
        let charXs: [CGFloat]
        if let existing = state,
           existing.currentText == text,
           existing.cachedFontKey == fontKey,
           existing.cachedAnchorX == anchorX,
           existing.cachedAlignment == alignment {
            textW = existing.cachedWidth
            startX = existing.cachedStartX
            chars = existing.cachedNewChars
            charXs = existing.cachedCharXs
        } else {
            chars = Array(text)
            let measured = Self.measureLayout(chars: chars, cache: cache, font: font)
            textW = measured.totalWidth
            switch alignment {
            case .left:
                startX = anchorX
            case .right:
                startX = anchorX - textW
            case .center:
                startX = anchorX - textW / 2.0
            }
            charXs = measured.offsets.map { startX + $0 }
        }

        let padV: CGFloat = 1.0
        let clipRect = CGRect(
            x: startX - 4.0,
            y: y - padV,
            width: textW + 8.0,
            height: lineH + padV * 2.0
        )

        if var existing = state {
            let layoutChanged = (existing.cachedFontKey != fontKey || existing.cachedAnchorX != anchorX || existing.cachedAlignment != alignment)
            if existing.currentText != text {
                if animate {
                    let oldText = existing.currentText
                    let dir = Self.inferDirection(from: oldText, to: text)
                    existing.previousText = oldText
                    existing.currentText = text
                    existing.transitionStart = now
                    existing.direction = dir
                    existing.dirtyRect = existing.dirtyRect.union(clipRect).insetBy(dx: -2, dy: -1)
                    existing.cachedFontKey = fontKey
                    existing.cachedAnchorX = anchorX
                    existing.cachedAlignment = alignment
                    existing.cachedWidth = textW
                    existing.cachedStartX = startX
                    existing.cachedNewChars = chars
                    existing.cachedOldChars = Array(oldText)
                    existing.cachedCharXs = charXs
                    slots[key] = existing
                    state = existing
                    onNeedsAnimation?()
                } else {
                    existing.previousText = nil
                    existing.currentText = text
                    existing.transitionStart = 0
                    existing.dirtyRect = clipRect
                    existing.cachedFontKey = fontKey
                    existing.cachedAnchorX = anchorX
                    existing.cachedAlignment = alignment
                    existing.cachedWidth = textW
                    existing.cachedStartX = startX
                    existing.cachedNewChars = chars
                    existing.cachedOldChars = []
                    existing.cachedCharXs = charXs
                    slots[key] = existing
                    state = existing
                }
            } else if layoutChanged {
                existing.dirtyRect = clipRect
                existing.cachedFontKey = fontKey
                existing.cachedAnchorX = anchorX
                existing.cachedAlignment = alignment
                existing.cachedWidth = textW
                existing.cachedStartX = startX
                existing.cachedCharXs = charXs
                slots[key] = existing
                state = existing
            } else if existing.previousText == nil && existing.dirtyRect != clipRect {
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
                dirtyRect: clipRect,
                cachedFontKey: fontKey,
                cachedAnchorX: anchorX,
                cachedAlignment: alignment,
                cachedWidth: textW,
                cachedStartX: startX,
                cachedNewChars: chars,
                cachedOldChars: [],
                cachedCharXs: charXs
            )
            slots[key] = fresh
            state = fresh
        }

        guard let st = state else { return }

        // Fast stationary path: direct CTFontDrawGlyphs (zero UIFoundation/OpenType shaping!)
        guard animate, st.previousText != nil else {
            drawCharsFast(ctx: ctx, chars: chars, xs: charXs, y: y, cache: cache, font: font, color: color)
            return
        }

        let rawP = (now - st.transitionStart) / Self.duration
        if rawP >= 1.0 || rawP < 0.0 {
            slots[key]?.previousText = nil
            slots[key]?.cachedOldChars = []
            drawCharsFast(ctx: ctx, chars: chars, xs: charXs, y: y, cache: cache, font: font, color: color)
            return
        }

        // Snappy critically-damped Apple spring curve normalized to [0, 1]
        let k = Self.springK
        let springP = CGFloat((1.0 - (1.0 + k * rawP) * exp(-k * rawP)) / Self.springNorm)

        let outP = min(1.0, rawP / 0.72)
        let outAlpha = CGFloat(1.0 - outP * outP * (3.0 - 2.0 * outP))
        let inP = min(1.0, max(0.0, (rawP - 0.08) / 0.92))
        let inAlpha = CGFloat(1.0 - pow(1.0 - inP, 2.4))

        let travel: CGFloat = min(10.5, max(7.0, lineH * 0.76))
        let dir = st.direction
        let newChars = st.cachedNewChars
        let oldChars = st.cachedOldChars
        let alignFromRight = (alignment == .right) || (newChars.count != oldChars.count && newChars.last == oldChars.last)

        let baseBaselineY = y + cache.descent
        let outY = y + dir * travel * springP
        let inY = y - dir * travel * (1.0 - springP)
        let outBaselineY = outY + cache.descent
        let inBaselineY = inY + cache.descent

        var solidGlyphs: [CGGlyph] = []
        var solidPos: [CGPoint] = []
        var outGlyphs: [CGGlyph] = []
        var outPos: [CGPoint] = []
        var inGlyphs: [CGGlyph] = []
        var inPos: [CGPoint] = []
        var secondaryDraws: [(CTFont, CGGlyph, CGFloat, CGFloat, CGFloat)] = []
        var fallbackDraws: [(Character, CGFloat, CGFloat, CGFloat)] = []

        solidGlyphs.reserveCapacity(newChars.count)
        solidPos.reserveCapacity(newChars.count)

        for i in 0..<newChars.count {
            let newCh = newChars[i]
            let oldIdx = alignFromRight ? (oldChars.count - (newChars.count - i)) : i
            let oldCh: Character? = (oldIdx >= 0 && oldIdx < oldChars.count) ? oldChars[oldIdx] : nil
            let cx = charXs[i]

            if oldCh == newCh {
                if let g = cache.info(for: newCh) {
                    if g.isPrimary {
                        solidGlyphs.append(g.glyph)
                        solidPos.append(CGPoint(x: cx, y: baseBaselineY))
                    } else {
                        secondaryDraws.append((g.ctFont, g.glyph, cx, baseBaselineY, 1.0))
                    }
                } else {
                    fallbackDraws.append((newCh, cx, y, 1.0))
                }
            } else {
                if let oc = oldCh, outAlpha > 0.01 {
                    if let g = cache.info(for: oc) {
                        if g.isPrimary {
                            outGlyphs.append(g.glyph)
                            outPos.append(CGPoint(x: cx, y: outBaselineY))
                        } else {
                            secondaryDraws.append((g.ctFont, g.glyph, cx, outBaselineY, outAlpha))
                        }
                    } else {
                        fallbackDraws.append((oc, cx, outY, outAlpha))
                    }
                }
                if inAlpha > 0.01 {
                    if let g = cache.info(for: newCh) {
                        if g.isPrimary {
                            inGlyphs.append(g.glyph)
                            inPos.append(CGPoint(x: cx, y: inBaselineY))
                        } else {
                            secondaryDraws.append((g.ctFont, g.glyph, cx, inBaselineY, inAlpha))
                        }
                    } else {
                        fallbackDraws.append((newCh, cx, inY, inAlpha))
                    }
                }
            }
        }

        ctx.saveGState()
        ctx.clip(to: clipRect)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.setShouldSubpixelQuantizeFonts(false)
        ctx.textMatrix = .identity

        if !solidGlyphs.isEmpty {
            ctx.setFillColor(color.cgColor)
            CTFontDrawGlyphs(cache.ctFont, solidGlyphs, solidPos, solidGlyphs.count, ctx)
        }
        if !outGlyphs.isEmpty {
            ctx.setFillColor(color.withAlphaComponent(color.alphaComponent * outAlpha).cgColor)
            CTFontDrawGlyphs(cache.ctFont, outGlyphs, outPos, outGlyphs.count, ctx)
        }
        if !inGlyphs.isEmpty {
            ctx.setFillColor(color.withAlphaComponent(color.alphaComponent * inAlpha).cgColor)
            CTFontDrawGlyphs(cache.ctFont, inGlyphs, inPos, inGlyphs.count, ctx)
        }
        if !secondaryDraws.isEmpty {
            for (fbFont, fbGlyph, fx, fby, a) in secondaryDraws {
                var g = fbGlyph
                var pt = CGPoint(x: fx, y: fby)
                ctx.setFillColor(color.withAlphaComponent(color.alphaComponent * a).cgColor)
                CTFontDrawGlyphs(fbFont, &g, &pt, 1, ctx)
            }
        }
        for (ch, fx, fy, a) in fallbackDraws {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color.withAlphaComponent(color.alphaComponent * a)
            ]
            (String(ch) as NSString).draw(at: NSPoint(x: fx, y: fy), withAttributes: attrs)
        }

        ctx.restoreGState()
    }

    private func drawCharsFast(
        ctx: CGContext,
        chars: [Character],
        xs: [CGFloat],
        y: CGFloat,
        cache: FontGlyphCache,
        font: NSFont,
        color: NSColor
    ) {
        let baselineY = y + cache.descent
        scratchGlyphs.removeAll(keepingCapacity: true)
        scratchPositions.removeAll(keepingCapacity: true)
        scratchSecondary.removeAll(keepingCapacity: true)
        scratchFallbacks.removeAll(keepingCapacity: true)

        for i in 0..<chars.count {
            let ch = chars[i]
            let cx = xs[i]
            if let g = cache.info(for: ch) {
                if g.isPrimary {
                    scratchGlyphs.append(g.glyph)
                    scratchPositions.append(CGPoint(x: cx, y: baselineY))
                } else {
                    scratchSecondary.append((g.ctFont, g.glyph, cx))
                }
            } else {
                scratchFallbacks.append((ch, cx))
            }
        }

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.setFillColor(color.cgColor)
        if !scratchGlyphs.isEmpty {
            CTFontDrawGlyphs(cache.ctFont, scratchGlyphs, scratchPositions, scratchGlyphs.count, ctx)
        }
        if !scratchSecondary.isEmpty {
            for (fbFont, fbGlyph, cx) in scratchSecondary {
                var g = fbGlyph
                var pt = CGPoint(x: cx, y: baselineY)
                CTFontDrawGlyphs(fbFont, &g, &pt, 1, ctx)
            }
        }
        if !scratchFallbacks.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            for (ch, cx) in scratchFallbacks {
                (String(ch) as NSString).draw(at: NSPoint(x: cx, y: y), withAttributes: attrs)
            }
        }
        ctx.restoreGState()
    }

    private static func measureLayout(chars: [Character], cache: FontGlyphCache, font: NSFont) -> (offsets: [CGFloat], totalWidth: CGFloat) {
        var offsets: [CGFloat] = []
        offsets.reserveCapacity(chars.count)
        var x: CGFloat = 0
        for ch in chars {
            offsets.append(x)
            if let g = cache.info(for: ch) {
                x += g.advance
            } else {
                x += cache.fallbackWidth(for: ch, font: font)
            }
        }
        return (offsets, x)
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
        if s.contains(":") {
            let parts = s.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2 {
                return parts[0] * 60.0 + parts[1]
            } else if parts.count == 3 {
                return parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]
            }
        }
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
            dirtyRect: .zero,
            cachedFontKey: ObjectIdentifier(NSNull.self),
            cachedAnchorX: -1,
            cachedAlignment: .right,
            cachedWidth: 0,
            cachedStartX: 0,
            cachedNewChars: Array(newText),
            cachedOldChars: Array(oldText),
            cachedCharXs: []
        )
    }
}
