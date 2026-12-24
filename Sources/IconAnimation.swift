import Cocoa

// The menu bar icon's animation (this fork). Setting `button.image` for every frame makes AppKit redraw
// the status item and re-snapshot it for the menu bar each time: about 7% of a core at 15 fps. Handing
// Core Animation all frames once costs next to nothing, because the window server then plays them.

// Which frames play when: an intro once, a loop until the work ends, then an outro (both may be empty).
struct AnimationPlan {
    let intro: [Int], loop: [Int], outro: [Int]
    let fps: Double

    init(bodyCount: Int, loopStart: Int, totalCount: Int, advance: Int, fps: Double) {
        let step = max(1, advance)
        intro = Array(stride(from: 0, to: loopStart, by: step))
        loop = Array(stride(from: loopStart, to: max(bodyCount, loopStart + 1), by: step))
        outro = Array(stride(from: bodyCount, to: totalCount, by: step))
        self.fps = max(1, fps)
    }

    var introDuration: Double { Double(intro.count) / fps }
    var loopDuration: Double { Double(loop.count) / fps }
    var outroDuration: Double { Double(outro.count) / fps }

    func frame(at elapsed: Double) -> Int {
        let i = Int(max(0, elapsed) * fps + 1e-6)
        return i < intro.count ? intro[i] : loop[(i - intro.count) % loop.count]
    }

    func outroFrame(at elapsed: Double) -> Int {
        outro[min(outro.count - 1, Int(max(0, elapsed) * fps + 1e-6))]
    }
}

// Plays a plan on the status item's button. With one display the frames run in a layer of their own above
// an empty image that keeps the space. With several, each menu bar shows a snapshot of the item, which may
// not carry a layer's animation, so there a timer sets the image frame by frame as before.
final class IconAnimator {
    private enum Phase { case off, running(since: Double), outro(since: Double) }

    private let button: NSStatusBarButton
    private let onEnd: () -> Void              // the outro has played: show the resting icon
    private var phase = Phase.off
    private var plan = AnimationPlan(bodyCount: 1, loopStart: 0, totalCount: 1, advance: 1, fps: 1)
    private var image: (Int) -> NSImage = { _ in NSImage() }
    private var config = ""                    // what the running animation was built from
    private var layer: CALayer?
    private var frameTimer: Timer?
    private var endTimer: Timer?
    private var blanks: [String: NSImage] = [:]
    private var resized: NSObjectProtocol?

    init(button: NSStatusBarButton, onEnd: @escaping () -> Void) {
        self.button = button
        self.onEnd = onEnd
        // The menu bar resizes the button some time after its text changed.
        button.postsFrameChangedNotifications = true
        resized = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: nil) { [weak self] _ in
            self?.place()
        }
    }

    deinit { resized.map(NotificationCenter.default.removeObserver) }

    private var dark: Bool { button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    // Called on every tick while something works: starts the animation, or keeps it going. `key` names the
    // style and color; a change of these, of light/dark or of the displays rebuilds it at the same point.
    func run(_ newPlan: AnimationPlan, key: String, image newImage: @escaping (Int) -> NSImage) {
        let now = CACurrentMediaTime(), layered = NSScreen.screens.count <= 1
        let wanted = "\(key)|\(newPlan.fps)|\(dark)|\(layered)"
        var since = now
        switch phase {
        case .running(let s):
            let alive = layered ? layer?.superlayer != nil && layer?.animation(forKey: "loop") != nil : frameTimer != nil
            if wanted == config, alive { return }
            since = s
        case .outro: since = now - newPlan.introDuration   // back to work: straight into the loop
        case .off: break
        }
        clear()
        (plan, image, config, phase) = (newPlan, newImage, wanted, .running(since: since))
        if layered {
            let l = makeLayer(first: plan.frame(at: now - since))
            if !plan.intro.isEmpty { l.add(keyframes(plan.intro, begin: since, duration: plan.introDuration), forKey: "intro") }
            let a = keyframes(plan.loop, begin: since + plan.introDuration, duration: plan.loopDuration)
            a.repeatCount = .infinity
            l.add(a, forKey: "loop")
        } else {
            startFrameTimer()
        }
    }

    // The work ended. True while the outro plays (it calls `onEnd` when done): leave the icon alone.
    func finish() -> Bool {
        switch phase {
        case .off: return false
        case .outro: return true
        case .running(let since):
            let now = CACurrentMediaTime()
            guard !plan.outro.isEmpty, now - since >= plan.introDuration else { stop(); return false }
            phase = .outro(since: now)
            if let l = layer {
                l.removeAllAnimations()
                l.add(keyframes(plan.outro, begin: now, duration: plan.outroDuration), forKey: "outro")
            }
            let t = Timer(timeInterval: plan.outroDuration, repeats: false) { [weak self] _ in
                self?.stop()
                self?.onEnd()
            }
            RunLoop.main.add(t, forMode: .common)
            endTimer = t
            return true
        }
    }

    func stop() {
        phase = .off
        clear()
    }

    // The icon moves when the text next to it appears or goes: keep the layer where the image is.
    func place() {
        guard let l = layer, let cell = button.cell as? NSButtonCell else { return }
        let r = cell.imageRect(forBounds: button.bounds)
        guard l.frame != r else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        l.frame = r
        CATransaction.commit()
    }

    private func clear() {
        endTimer?.invalidate(); endTimer = nil
        frameTimer?.invalidate(); frameTimer = nil
        layer?.removeFromSuperlayer(); layer = nil
    }

    private func startFrameTimer() {
        let t = Timer(timeInterval: 1 / plan.fps, repeats: true) { [weak self] _ in self?.showFrame() }
        RunLoop.main.add(t, forMode: .common)
        frameTimer = t
        showFrame()
    }

    private func showFrame() {
        let now = CACurrentMediaTime()
        switch phase {
        case .off: break
        case .running(let since): button.image = image(plan.frame(at: now - since))
        case .outro(let since): button.image = image(plan.outroFrame(at: now - since))
        }
    }

    private func makeLayer(first: Int) -> CALayer {
        let size = image(first).size, key = "\(size)"
        let blank = blanks[key] ?? NSImage(size: size, flipped: false) { _ in true }
        blanks[key] = blank
        button.image = blank
        button.wantsLayer = true
        let l = CALayer()
        l.contentsScale = 2
        l.contents = Self.bitmap(image(first), dark: dark)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        button.layer?.addSublayer(l)
        CATransaction.commit()
        layer = l
        place()
        return l
    }

    private func keyframes(_ frames: [Int], begin: Double, duration: Double) -> CAKeyframeAnimation {
        let a = CAKeyframeAnimation(keyPath: "contents")
        let dark = self.dark
        a.values = frames.compactMap { Self.bitmap(image($0), dark: dark) }
        a.calculationMode = .discrete
        a.beginTime = begin
        a.duration = duration
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        return a
    }

    // A frame as a 2x bitmap. A template image is only a mask: nothing colors it in a layer, so paint it
    // like the menu bar would.
    static func bitmap(_ img: NSImage, dark: Bool) -> CGImage? {
        let s = img.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(s.width * 2), pixelsHigh: Int(s.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = s   // before the context, which takes its 2x scale from it
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let r = NSRect(origin: .zero, size: s)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
        if img.isTemplate {
            (dark ? NSColor.white : NSColor.black).setFill()
            r.fill(using: .sourceAtop)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}
