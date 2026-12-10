import AppKit
import CoreGraphics

/// Pure CoreGraphics procedural sprite + vector mascot animator for active AI coding harnesses.
/// Renders colourful, quirky, butter-smooth ~18 FPS OLED animations inside the split right half
/// of the Battery/Power panel (~82x30pt = 164x60 Retina px) with zero raster bloat.
enum AgentMascotRenderer {
    private static let rgbSpace = CGColorSpaceCreateDeviceRGB()

    // Exact unaltered official Google Antigravity contour (viewBox 0 0 24 24, Y flipped to CoreGraphics)
    private static let officialAgyPath: CGPath = {
        let p = CGMutablePath()
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: 24.0 - y) }
        p.move(to: pt(21.751, 22.607))
        p.addCurve(to: pt(23.259, 21.099), control1: pt(23.091, 23.612), control2: pt(25.101, 22.942))
        p.addCurve(to: pt(12.037, 1.0),    control1: pt(17.730, 15.740), control2: pt(18.904, 1.0))
        p.addCurve(to: pt(0.815, 21.1),    control1: pt(5.170, 1.0),     control2: pt(6.342, 15.740))
        p.addCurve(to: pt(2.322, 22.606),  control1: pt(-1.195, 23.109), control2: pt(0.982, 23.611))
        p.addCurve(to: pt(12.037, 12.892), control1: pt(7.514, 19.089),  control2: pt(7.179, 12.892))
        p.addCurve(to: pt(21.751, 22.607), control1: pt(16.894, 12.892), control2: pt(16.559, 19.089))
        p.closeSubpath()
        return p
    }()

    // Pre-built radial color gradients matching the exact official Antigravity mesh
    private static let agyBlobs: [(center: CGPoint, radius: CGFloat, grad: CGGradient)] = {
        func makeBlob(_ cx: CGFloat, _ cySVG: CGFloat, _ r: CGFloat, _ rgb: (CGFloat, CGFloat, CGFloat), _ alpha: CGFloat) -> (CGPoint, CGFloat, CGGradient)? {
            let c0 = NSColor(calibratedRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha).cgColor
            let c1 = NSColor(calibratedRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha * 0.65).cgColor
            let c2 = NSColor(calibratedRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.0).cgColor
            guard let g = CGGradient(colorsSpace: rgbSpace, colors: [c0, c1, c2] as CFArray, locations: [0.0, 0.45, 1.0]) else { return nil }
            return (CGPoint(x: cx, y: 24.0 - cySVG), r, g)
        }
        return [
            makeBlob(5.5,  10.5, 9.5, (0.14, 0.74, 0.40), 0.95), // Official Google Green left flank
            makeBlob(9.5,   2.5, 7.5, (0.99, 0.76, 0.04), 1.00), // Official Warm Yellow-Gold apex
            makeBlob(16.5,  4.5, 8.8, (0.96, 0.27, 0.23), 0.98), // Official Coral-Red right shoulder
            makeBlob(12.5, 14.5, 8.5, (0.19, 0.52, 1.00), 0.92), // Official Google Blue inner bridge
            makeBlob(1.5,  22.0, 5.0, (0.36, 0.66, 1.00), 0.75), // Left foot cyan-blue highlight
            makeBlob(22.5, 22.0, 5.0, (0.36, 0.66, 1.00), 0.75)  // Right foot cyan-blue highlight
        ].compactMap { $0 }
    }()

    // Exact official OpenAI Codex 6-lobe blossom silhouette + `>_` cutout (viewBox 0 0 24 24, Y flipped to CoreGraphics)
    private static let officialCodexPath: CGPath = {
        let p = CGMutablePath()
        let cx: CGFloat = 12.0, cy: CGFloat = 12.0
        let lobeDist: CGFloat = 5.4
        let lobeR: CGFloat = 6.0
        let outer = CGMutablePath()
        let steps = 180
        for i in 0..<steps {
            let ang = CGFloat(i) * (.pi * 2.0) / CGFloat(steps)
            let ux = cos(ang), uy = sin(ang)
            var bestR: CGFloat = 0
            for k in 0..<6 {
                let phi = CGFloat(k) * (.pi / 3.0) + (.pi / 6.0)
                let bx = lobeDist * cos(phi)
                let by = lobeDist * sin(phi)
                let proj = bx * ux + by * uy
                let perpSq = (bx * bx + by * by) - proj * proj
                let disc = lobeR * lobeR - perpSq
                if disc >= 0 {
                    let r = proj + sqrt(disc)
                    if r > bestR { bestR = r }
                }
            }
            let pt = CGPoint(x: cx + ux * bestR, y: cy + uy * bestR)
            if i == 0 { outer.move(to: pt) } else { outer.addLine(to: pt) }
        }
        outer.closeSubpath()
        p.addPath(outer)

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: 24.0 - y) }
        let chevStroke = CGMutablePath()
        chevStroke.move(to: pt(6.55, 8.72))
        chevStroke.addLine(to: pt(8.98, 12.0))
        chevStroke.addLine(to: pt(6.55, 15.28))
        p.addPath(chevStroke.copy(strokingWithWidth: 1.72, lineCap: .round, lineJoin: .round, miterLimit: 4))

        let underStroke = CGMutablePath()
        underStroke.move(to: pt(12.73, 15.4))
        underStroke.addLine(to: pt(17.58, 15.4))
        p.addPath(underStroke.copy(strokingWithWidth: 1.72, lineCap: .round, lineJoin: .round, miterLimit: 4))

        return p
    }()

    private static let codexTileGradient: CGGradient? = {
        let c1 = NSColor(calibratedRed: 0.54, green: 0.62, blue: 1.00, alpha: 1.0).cgColor
        let c2 = NSColor(calibratedRed: 0.30, green: 0.44, blue: 1.00, alpha: 1.0).cgColor
        return CGGradient(colorsSpace: rgbSpace, colors: [c1, c2] as CFArray, locations: [0.0, 1.0])
    }()
    private static let badgeLabelFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    private static let codexLabelFont = NSFont.systemFont(ofSize: 9.0, weight: .semibold)
    private static var staticBadgeCache: [String: CGImage] = [:]

    /// Renders static AGY / Codex badge once into a 2x Retina CGImage so repeated frames are a single GPU blit.
    private static func cachedStaticBadge(key: String, size: CGSize, render: (CGContext, CGRect) -> Void) -> CGImage? {
        let w = max(1, Int(round(size.width)))
        let h = max(1, Int(round(size.height)))
        let cacheKey = "\(key)|\(w)x\(h)"
        if let hit = staticBadgeCache[cacheKey] { return hit }

        let scale: CGFloat = 2.0
        guard let offCtx = CGContext(
            data: nil,
            width: w * 2,
            height: h * 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: rgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        offCtx.scaleBy(x: scale, y: scale)
        let prevGfx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: offCtx, flipped: false)
        render(offCtx, CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        NSGraphicsContext.current = prevGfx

        guard let img = offCtx.makeImage() else { return nil }
        if staticBadgeCache.count >= 8 { staticBadgeCache.removeAll(keepingCapacity: true) }
        staticBadgeCache[cacheKey] = img
        return img
    }

    // MARK: - Public Entry Point
    static func drawMascot(
        ctx: CGContext,
        in rect: CGRect,
        harness: AgentHarness,
        state: AgentActivityState,
        time: CFAbsoluteTime
    ) {
        ctx.saveGState()
        ctx.clip(to: rect)

        // Subtle OLED stage tint matching active harness
        let tint = harness.accentColor.withAlphaComponent(state == .waiting ? 0.14 : 0.06)
        ctx.setFillColor(tint.cgColor)
        let stagePill = rect.insetBy(dx: 2, dy: 1.5)
        ctx.addPath(CGPath(roundedRect: stagePill, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()

        switch harness {
        case .claude:
            drawClawd(ctx: ctx, rect: rect, state: state, t: time)
        case .agy:
            drawAgyStaticLogo(ctx: ctx, rect: rect)
        case .codex:
            drawCodexStaticLogo(ctx: ctx, rect: rect)
        }

        ctx.restoreGState()
    }

    /// Compact icon for the left pill of the Expanded Agent Inspector (animated for Clawd, crisp static for AGY & Codex)
    static func drawMiniIcon(ctx: CGContext, center: CGPoint, harness: AgentHarness, time: CFAbsoluteTime) {
        ctx.saveGState()
        switch harness {
        case .claude:
            let bob = CGFloat(sin(time * 4.5)) * 1.1
            ctx.translateBy(x: center.x, y: center.y + bob)
            drawClawdBody(ctx: ctx, scaleX: 0.62, scaleY: 0.62, legPhase: CGFloat(time * 6), armLift: 0.2, eyeMode: .normal, lookDir: 0, headphones: false)
        case .agy:
            ctx.translateBy(x: center.x, y: center.y)
            drawOfficialAgyLogo(ctx: ctx, size: 13.5)
        case .codex:
            ctx.translateBy(x: center.x, y: center.y)
            drawOfficialCodexMark(ctx: ctx, size: 13.5)
        }
        ctx.restoreGState()
    }

    // =========================================================================
    // MARK: - 1. CLAUDE CODE: "Clawd" (Terracotta Pixel Critter inspired by ClawdBar)
    // =========================================================================
    private enum EyeMode {
        case normal, blink, happy, wide, cool, focused
    }

    private static func drawClawd(ctx: CGContext, rect: CGRect, state: AgentActivityState, t: CFAbsoluteTime) {
        let floorY = rect.minY + 4.5
        let minX = rect.minX + 14.0
        let maxX = rect.maxX - 14.0
        let midX = rect.midX

        // Cycle through 6 fun choreographed acts every 3.8s (or energetic waiting bounce!)
        let actDuration = 3.8
        let actIndex = state == .waiting ? 99 : Int(floor(t / actDuration)) % 6
        let p = CGFloat(t.truncatingRemainder(dividingBy: actDuration) / actDuration) // 0...1 within act

        var cx = midX
        var cy = floorY + 7.5
        var scaleX: CGFloat = 1.0
        var scaleY: CGFloat = 1.0
        var rotation: CGFloat = 0.0
        var legPhase: CGFloat = 0.0
        var armLift: CGFloat = 0.0
        var lookDir: CGFloat = 0.0
        var eyeMode: EyeMode = .normal
        var showHeadphones = false

        // Natural occasional blink
        let blinkCycle = t.truncatingRemainder(dividingBy: 3.1)
        let isBlinking = (blinkCycle > 2.94)

        switch actIndex {
        case 99:
            // WAITING: Excited pogo jumps + glowing amber "!" / sparkle
            let hop = abs(sin(t * 7.5))
            cx = midX + CGFloat(sin(t * 2.5)) * 10.0
            cy = floorY + 7.5 + CGFloat(hop) * 7.5
            let sq = hop < 0.14 ? 0.16 : 0.0
            scaleX = 1.0 + CGFloat(sq)
            scaleY = 1.0 - CGFloat(sq)
            armLift = CGFloat(0.4 + hop * 0.6)
            eyeMode = hop > 0.3 ? .happy : .wide
            drawSparkle(ctx: ctx, center: CGPoint(x: cx + 10, y: min(rect.maxY - 4, cy + 8)), radius: 2.8, color: NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.22, alpha: 1.0), rot: CGFloat(t * 4))
            drawSparkle(ctx: ctx, center: CGPoint(x: cx - 10, y: min(rect.maxY - 4, cy + 7)), radius: 2.1, color: NSColor(calibratedRed: 0.99, green: 0.56, blue: 0.34, alpha: 0.9), rot: CGFloat(-t * 3))

        case 0:
            // ACT 0: Cheerful Scuttle Patrol left <-> right with little hop turns
            let sweep = sin(p * .pi * 2.0 - .pi / 2.0) // -1 -> +1 -> -1
            let dir: CGFloat = cos(p * .pi * 2.0 - .pi / 2.0) >= 0 ? 1.0 : -1.0
            cx = midX + sweep * ((maxX - minX) * 0.44)
            let stepBounce = abs(sin(p * .pi * 10.0))
            cy = floorY + 7.5 + stepBounce * 2.2
            legPhase = p * .pi * 16.0
            lookDir = dir
            armLift = stepBounce * 0.25
            eyeMode = isBlinking ? .blink : .normal

        case 1:
            // ACT 1: Joyful Double Jump + Terracotta/Gold Starbursts!
            cx = midX + CGFloat(sin(t * 1.4)) * 8.0
            let jumpCycle = (p * 2.0).truncatingRemainder(dividingBy: 1.0)
            if jumpCycle < 0.16 {
                // Anticipation squash
                let f = jumpCycle / 0.16
                scaleX = 1.0 + 0.20 * sin(f * .pi)
                scaleY = 1.0 - 0.20 * sin(f * .pi)
                cy = floorY + 7.5 - 1.2 * sin(f * .pi)
                eyeMode = .normal
            } else if jumpCycle < 0.78 {
                // Parabolic leap!
                let u = (jumpCycle - 0.16) / 0.62
                let arc = 4.0 * u * (1.0 - u)
                cy = floorY + 7.5 + arc * 7.5
                scaleX = 0.90 + 0.10 * (1.0 - arc)
                scaleY = 1.12 - 0.12 * (1.0 - arc)
                armLift = arc
                eyeMode = .happy
                if arc > 0.55 {
                    let spAlpha = min(1.0, (arc - 0.55) * 2.5)
                    drawSparkle(ctx: ctx, center: CGPoint(x: cx - 11.5, y: min(rect.maxY - 4.0, cy + 4.5)), radius: 2.4, color: NSColor(calibratedRed: 1.0, green: 0.80, blue: 0.30, alpha: spAlpha), rot: CGFloat(t * 5))
                    drawSparkle(ctx: ctx, center: CGPoint(x: cx + 11.5, y: min(rect.maxY - 4.0, cy + 3.5)), radius: 2.0, color: NSColor(calibratedRed: 0.98, green: 0.54, blue: 0.40, alpha: spAlpha), rot: CGFloat(-t * 4))
                }
            } else {
                // Landing squash
                let u = (jumpCycle - 0.78) / 0.22
                let s = sin(u * .pi)
                scaleX = 1.0 + 0.18 * s
                scaleY = 1.0 - 0.18 * s
                cy = floorY + 7.5 - 1.0 * s
                eyeMode = .happy
            }

        case 2:
            // ACT 2: Headphones & Lo-Fi Groove with floating music notes!
            showHeadphones = true
            let beat = sin(p * .pi * 8.0)
            cx = midX + sin(p * .pi * 2.0) * 6.0
            cy = floorY + 7.5 + abs(beat) * 2.0
            rotation = beat * 0.12
            scaleX = 1.0 + (1.0 - abs(beat)) * 0.06
            scaleY = 1.0 - (1.0 - abs(beat)) * 0.06
            armLift = 0.25 + max(0, beat) * 0.35
            eyeMode = .happy
            // Two floating musical notes drifting up
            let note1Y = rect.minY + 12 + ((p * 2.2).truncatingRemainder(dividingBy: 1.0)) * 14
            let note1A = 1.0 - ((p * 2.2).truncatingRemainder(dividingBy: 1.0))
            drawMusicNote(ctx: ctx, at: CGPoint(x: cx + 13 + sin(p * 12) * 2, y: note1Y), color: NSColor(calibratedRed: 0.38, green: 0.86, blue: 1.0, alpha: note1A))
            let note2P = ((p * 2.2 + 0.5).truncatingRemainder(dividingBy: 1.0))
            drawMusicNote(ctx: ctx, at: CGPoint(x: cx - 14 - cos(p * 10) * 2, y: rect.minY + 11 + note2P * 14), color: NSColor(calibratedRed: 1.0, green: 0.74, blue: 0.36, alpha: 1.0 - note2P))

        case 3:
            // ACT 3: Mid-air 360 Backflip Trick across the stage!
            let u = p
            cx = minX + 6 + u * (maxX - minX - 12)
            if u < 0.25 {
                legPhase = u * 30
                cy = floorY + 7.5 + abs(sin(u * 24)) * 1.8
                lookDir = 1.0
                eyeMode = .normal
            } else if u < 0.72 {
                let fu = (u - 0.25) / 0.47
                let arc = 4.0 * fu * (1.0 - fu)
                cy = floorY + 7.5 + arc * 7.8
                rotation = -fu * .pi * 2.0
                armLift = 0.8
                eyeMode = .wide
                // Sparkle trail behind somersault
                drawSparkle(ctx: ctx, center: CGPoint(x: cx - 10, y: cy - 2), radius: 2.2 * arc, color: NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.34, alpha: 0.85), rot: fu * 6)
            } else {
                let lu = (u - 0.72) / 0.28
                let sq = lu < 0.35 ? sin((lu / 0.35) * .pi) : 0
                scaleX = 1.0 + 0.20 * sq
                scaleY = 1.0 - 0.20 * sq
                cy = floorY + 7.5 - sq * 1.0
                armLift = lu > 0.35 ? 0.9 : 0
                eyeMode = .happy
                if lu > 0.4 {
                    drawSparkle(ctx: ctx, center: CGPoint(x: cx + 9, y: rect.maxY - 5), radius: 2.4, color: NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.35, alpha: 1.0 - (lu - 0.4) * 1.4), rot: lu * 5)
                }
            }

        case 4:
            // ACT 4: Brainstorm / Working Sparks (thought bubbles -> glowing starburst!)
            cx = midX - 8.0 + sin(p * .pi * 2.0) * 5.0
            cy = floorY + 7.5 + abs(sin(p * .pi * 4.0)) * 1.2
            legPhase = p * .pi * 6.0
            lookDir = 1.0
            eyeMode = isBlinking ? .blink : .focused
            // Rising thought dots leading to a spinning Anthropic coral/gold starburst on the right!
            let bPulse = CGFloat(sin(t * 6.0) * 0.5 + 0.5)
            ctx.setFillColor(NSColor(calibratedWhite: 0.88, alpha: 0.55 + 0.35 * bPulse).cgColor)
            ctx.fillEllipse(in: CGRect(x: cx + 10, y: cy + 3, width: 2.0, height: 2.0))
            ctx.fillEllipse(in: CGRect(x: cx + 13.5, y: cy + 5.5, width: 2.8, height: 2.8))
            drawSparkle(ctx: ctx, center: CGPoint(x: cx + 21, y: min(rect.maxY - 6, cy + 7.5)), radius: 3.4 + bPulse * 0.9, color: NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.32, alpha: 0.95), rot: CGFloat(t * 2.6))

        default:
            // ACT 5: Friendly Wave + Cute Peek Blink + Floating Heart/Star
            cx = midX + sin(p * .pi) * 4.0
            cy = floorY + 7.5 + sin(p * .pi * 4.0) * 1.0
            armLift = 0.5 + 0.5 * sin(p * .pi * 10.0)
            eyeMode = isBlinking ? .blink : (p > 0.35 && p < 0.75 ? .happy : .normal)
            if p > 0.25 && p < 0.85 {
                let fp = (p - 0.25) / 0.60
                drawSparkle(ctx: ctx, center: CGPoint(x: cx + 11, y: cy + 4 + fp * 7), radius: 2.3, color: NSColor(calibratedRed: 1.0, green: 0.52, blue: 0.58, alpha: 1.0 - fp * 0.8), rot: fp * 3)
            }
        }

        // Soft warm ground shadow that shrinks as Clawd jumps higher
        let heightAboveFloor = max(0, cy - (floorY + 7.5))
        let shadowScale = max(0.35, 1.0 - heightAboveFloor / 16.0)
        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedRed: 0.90, green: 0.48, blue: 0.36, alpha: 0.24 * shadowScale).cgColor)
        ctx.fillEllipse(in: CGRect(x: cx - 7.5 * shadowScale, y: floorY - 1.5, width: 15.0 * shadowScale, height: 3.0))
        ctx.restoreGState()

        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)
        ctx.rotate(by: rotation)
        drawClawdBody(ctx: ctx, scaleX: scaleX, scaleY: scaleY, legPhase: legPhase, armLift: armLift, eyeMode: eyeMode, lookDir: lookDir, headphones: showHeadphones)
        ctx.restoreGState()
    }

    private static func drawClawdBody(
        ctx: CGContext,
        scaleX: CGFloat,
        scaleY: CGFloat,
        legPhase: CGFloat,
        armLift: CGFloat,
        eyeMode: EyeMode,
        lookDir: CGFloat,
        headphones: Bool
    ) {
        ctx.saveGState()
        ctx.scaleBy(x: scaleX, y: scaleY)

        let bodyMain = NSColor(calibratedRed: 0.89, green: 0.48, blue: 0.35, alpha: 1.0)  // Anthropic terracotta
        let bodyLight = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.49, alpha: 1.0) // Top highlight
        let bodyDark = NSColor(calibratedRed: 0.72, green: 0.34, blue: 0.23, alpha: 1.0)  // Stubby legs

        // 4 little pixel legs with alternating waddle
        let legShiftA = sin(legPhase) * 1.4
        let legShiftB = -legShiftA
        ctx.setFillColor(bodyDark.cgColor)
        let legXs: [(CGFloat, CGFloat)] = [(-5.4, legShiftA), (-2.4, legShiftB), (0.8, legShiftA), (3.8, legShiftB)]
        for (lx, ly) in legXs {
            let lr = CGRect(x: lx, y: -7.2 + max(0, ly), width: 1.8, height: 3.4 - max(0, ly * 0.5))
            ctx.addPath(CGPath(roundedRect: lr, cornerWidth: 0.6, cornerHeight: 0.6, transform: nil))
            ctx.fillPath()
        }

        // Cute side arm-nubs (characteristic blocky Clawd silhouette!)
        let armY = -0.8 + armLift * 2.6
        ctx.setFillColor(bodyMain.cgColor)
        ctx.addPath(CGPath(roundedRect: CGRect(x: -9.4, y: armY, width: 2.6, height: 3.0), cornerWidth: 0.9, cornerHeight: 0.9, transform: nil))
        ctx.fillPath()
        ctx.addPath(CGPath(roundedRect: CGRect(x: 6.8, y: armY + (armLift > 0.3 ? sin(armLift * 6) * 1.0 : 0), width: 2.6, height: 3.0), cornerWidth: 0.9, cornerHeight: 0.9, transform: nil))
        ctx.fillPath()

        // Main chunky rounded-pixel torso/head
        let torso = CGRect(x: -7.2, y: -4.2, width: 14.4, height: 9.8)
        ctx.setFillColor(bodyMain.cgColor)
        ctx.addPath(CGPath(roundedRect: torso, cornerWidth: 2.2, cornerHeight: 2.2, transform: nil))
        ctx.fillPath()

        // Warm top bevel highlight
        ctx.setFillColor(bodyLight.cgColor)
        ctx.addPath(CGPath(roundedRect: CGRect(x: -5.6, y: 3.6, width: 11.2, height: 1.5), cornerWidth: 0.75, cornerHeight: 0.75, transform: nil))
        ctx.fillPath()

        // Expressive dark pixel eyes
        let eyeOffset = lookDir * 1.1
        let eyeColor = NSColor(calibratedRed: 0.10, green: 0.08, blue: 0.08, alpha: 1.0).cgColor
        ctx.setFillColor(eyeColor)
        ctx.setStrokeColor(eyeColor)
        ctx.setLineWidth(1.3)
        ctx.setLineCap(.round)

        switch eyeMode {
        case .blink:
            ctx.fill(CGRect(x: -4.2 + eyeOffset, y: 0.4, width: 2.6, height: 1.0))
            ctx.fill(CGRect(x: 1.6 + eyeOffset, y: 0.4, width: 2.6, height: 1.0))
        case .happy:
            for ex in [-2.9 + eyeOffset, 2.9 + eyeOffset] {
                ctx.move(to: CGPoint(x: ex - 1.3, y: 0.2))
                ctx.addLine(to: CGPoint(x: ex, y: 1.7))
                ctx.addLine(to: CGPoint(x: ex + 1.3, y: 0.2))
                ctx.strokePath()
            }
        case .wide:
            ctx.fillEllipse(in: CGRect(x: -4.1 + eyeOffset, y: -0.4, width: 2.5, height: 3.1))
            ctx.fillEllipse(in: CGRect(x: 1.6 + eyeOffset, y: -0.4, width: 2.5, height: 3.1))
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            ctx.fillEllipse(in: CGRect(x: -3.5 + eyeOffset, y: 1.3, width: 0.9, height: 0.9))
            ctx.fillEllipse(in: CGRect(x: 2.2 + eyeOffset, y: 1.3, width: 0.9, height: 0.9))
        case .focused:
            ctx.fill(CGRect(x: -4.0 + eyeOffset, y: -0.2, width: 2.2, height: 2.4))
            ctx.fill(CGRect(x: 1.8 + eyeOffset, y: -0.2, width: 2.2, height: 2.4))
            // Tiny focused brow slant
            ctx.setFillColor(bodyDark.cgColor)
            ctx.fill(CGRect(x: -4.4 + eyeOffset, y: 2.2, width: 2.8, height: 0.8))
            ctx.fill(CGRect(x: 1.6 + eyeOffset, y: 2.2, width: 2.8, height: 0.8))
        default:
            ctx.addPath(CGPath(roundedRect: CGRect(x: -4.0 + eyeOffset, y: -0.4, width: 2.2, height: 2.9), cornerWidth: 0.6, cornerHeight: 0.6, transform: nil))
            ctx.fillPath()
            ctx.addPath(CGPath(roundedRect: CGRect(x: 1.8 + eyeOffset, y: -0.4, width: 2.2, height: 2.9), cornerWidth: 0.6, cornerHeight: 0.6, transform: nil))
            ctx.fillPath()
        }

        // Optional cute cyan headphones when grooving!
        if headphones {
            let hpCol = NSColor(calibratedRed: 0.30, green: 0.86, blue: 1.0, alpha: 1.0).cgColor
            ctx.setStrokeColor(hpCol)
            ctx.setLineWidth(1.4)
            ctx.addArc(center: CGPoint(x: 0, y: 1.5), radius: 8.2, startAngle: 0.12, endAngle: .pi - 0.12, clockwise: false)
            ctx.strokePath()
            ctx.setFillColor(hpCol)
            ctx.addPath(CGPath(roundedRect: CGRect(x: -9.4, y: -1.4, width: 2.2, height: 4.8), cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
            ctx.fillPath()
            ctx.addPath(CGPath(roundedRect: CGRect(x: 7.2, y: -1.4, width: 2.2, height: 4.8), cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
            ctx.fillPath()
        }

        ctx.restoreGState()
    }

    // =========================================================================
    // MARK: - 2. AGY (Google Antigravity): Exact Official Unaltered Logo
    // =========================================================================
    private static func drawAgyStaticLogo(ctx: CGContext, rect: CGRect) {
        if let cached = cachedStaticBadge(key: "agy", size: rect.size, render: { offCtx, localRect in
            let label = "AGY" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.badgeLabelFont,
                .foregroundColor: NSColor(calibratedWhite: 0.90, alpha: 1.0)
            ]
            let textSz = label.size(withAttributes: attrs)
            let iconSize: CGFloat = 19.5
            let gap: CGFloat = 5.5
            let totalW = iconSize + gap + textSz.width
            let startX = localRect.midX - totalW / 2.0

            offCtx.saveGState()
            offCtx.translateBy(x: startX + iconSize / 2.0, y: localRect.midY)
            drawOfficialAgyLogo(ctx: offCtx, size: iconSize)
            offCtx.restoreGState()

            label.draw(at: NSPoint(x: startX + iconSize + gap, y: localRect.midY - textSz.height / 2.0), withAttributes: attrs)
        }) {
            ctx.draw(cached, in: rect)
        }
    }

    private static func drawOfficialAgyLogo(ctx: CGContext, size: CGFloat) {
        ctx.saveGState()
        let scale = size / 24.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -12.0, y: -12.0)

        ctx.addPath(Self.officialAgyPath)
        ctx.clip()

        // Base official Google Blue (#3186FF)
        ctx.setFillColor(NSColor(calibratedRed: 0.192, green: 0.525, blue: 1.0, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: -2, y: -2, width: 28, height: 28))

        // Official blurred radial color mesh (Green, Yellow-Gold, Coral-Red, Blue)
        for blob in Self.agyBlobs {
            ctx.drawRadialGradient(blob.grad, startCenter: blob.center, startRadius: 0, endCenter: blob.center, endRadius: blob.radius, options: [])
        }
        ctx.restoreGState()
    }

    // =========================================================================
    // MARK: - 3. CODEX (OpenAI Codex): Exact Official Unaltered Blossom `>_` Logo
    // =========================================================================
    private static func drawCodexStaticLogo(ctx: CGContext, rect: CGRect) {
        if let cached = cachedStaticBadge(key: "codex", size: rect.size, render: { offCtx, localRect in
            let label = "CODEX" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.codexLabelFont,
                .foregroundColor: NSColor(calibratedWhite: 0.90, alpha: 1.0)
            ]
            let textSz = label.size(withAttributes: attrs)
            let iconSize: CGFloat = 19.0
            let gap: CGFloat = 5.5
            let totalW = iconSize + gap + textSz.width
            let startX = localRect.midX - totalW / 2.0

            offCtx.saveGState()
            offCtx.translateBy(x: startX + iconSize / 2.0, y: localRect.midY)
            drawOfficialCodexMark(ctx: offCtx, size: iconSize)
            offCtx.restoreGState()

            label.draw(at: NSPoint(x: startX + iconSize + gap, y: localRect.midY - textSz.height / 2.0), withAttributes: attrs)
        }) {
            ctx.draw(cached, in: rect)
        }
    }

    private static func drawOfficialCodexMark(ctx: CGContext, size: CGFloat) {
        ctx.saveGState()
        let scale = size / 24.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -12.0, y: -12.0)

        ctx.addPath(Self.officialCodexPath)
        ctx.clip(using: .evenOdd)
        if let grad = Self.codexTileGradient {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 24), end: CGPoint(x: 24, y: 0), options: [])
        } else {
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        ctx.restoreGState()
    }

    // =========================================================================
    // MARK: - Cute Particle Helpers
    // =========================================================================
    private static func drawSparkle(ctx: CGContext, center: CGPoint, radius: CGFloat, color: NSColor, rot: CGFloat) {
        guard radius > 0.3 else { return }
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: rot)
        let p = CGMutablePath()
        let inner = radius * 0.32
        for i in 0..<8 {
            let r = (i % 2 == 0) ? radius : inner
            let a = CGFloat(i) * (.pi / 4.0)
            let pt = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.setFillColor(color.cgColor)
        ctx.addPath(p)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawMusicNote(ctx: CGContext, at pt: CGPoint, color: NSColor) {
        ctx.saveGState()
        ctx.setFillColor(color.cgColor)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.0)
        ctx.fillEllipse(in: CGRect(x: pt.x - 1.5, y: pt.y - 1.1, width: 2.6, height: 2.0))
        ctx.move(to: CGPoint(x: pt.x + 0.9, y: pt.y))
        ctx.addLine(to: CGPoint(x: pt.x + 0.9, y: pt.y + 4.4))
        ctx.addLine(to: CGPoint(x: pt.x + 3.0, y: pt.y + 3.6))
        ctx.strokePath()
        ctx.restoreGState()
    }
}
