// Tests the frame order and timing of the menu bar animation (Sources/IconAnimation.swift).
import Cocoa

@main struct Tests {
    static func main() {
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "ok   \(name)" : "FAIL \(name)"); if !ok { fails += 1 } }

        // Like "mark": 4 intro frames, a body up to 10, 4 outro frames, every 2nd frame shown at 10 fps.
        let mark = AnimationPlan(bodyCount: 10, loopStart: 4, totalCount: 14, advance: 2, fps: 10)
        check("intro, loop and outro", mark.intro == [0, 2] && mark.loop == [4, 6, 8] && mark.outro == [10, 12])
        check("the intro plays once", mark.frame(at: 0) == 0 && mark.frame(at: 0.15) == 2)
        check("then the loop repeats without it", mark.frame(at: 0.25) == 4 && mark.frame(at: 0.45) == 8 && mark.frame(at: 0.55) == 4)
        check("durations", abs(mark.introDuration - 0.2) < 1e-9 && abs(mark.outroDuration - 0.2) < 1e-9)
        check("the outro ends on its last frame", mark.outroFrame(at: 0.05) == 10 && mark.outroFrame(at: 9) == 12)

        // Like the other styles: only a loop.
        let web = AnimationPlan(bodyCount: 3, loopStart: 0, totalCount: 3, advance: 1, fps: 10)
        check("a plain loop", web.intro.isEmpty && web.loop == [0, 1, 2] && web.outro.isEmpty && web.frame(at: 0.35) == 0)
        check("a time before the start shows the first frame", web.frame(at: -1) == 0)

        // A frame fills its whole 2x bitmap, and a template (a black mask) takes the menu bar's color.
        func corners(_ color: NSColor, template: Bool, dark: Bool) -> [[Int]] {
            let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in color.setFill(); r.fill(); return true }
            img.isTemplate = template
            guard let cg = IconAnimator.bitmap(img, dark: dark), cg.width == 36, cg.height == 36 else { return [] }
            let rep = NSBitmapImageRep(cgImage: cg)
            return [(1, 1), (34, 1), (1, 34), (34, 34)].map { x, y in
                var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return p
            }
        }
        check("a frame fills its bitmap", corners(.black, template: false, dark: true) == Array(repeating: [0, 0, 0, 255], count: 4))
        check("a template is white in a dark menu bar", corners(.black, template: true, dark: true) == Array(repeating: [255, 255, 255, 255], count: 4))
        check("a template is black in a light menu bar", corners(.black, template: true, dark: false) == Array(repeating: [0, 0, 0, 255], count: 4))

        // The menu bar resizes the button some time after its text changed: the icon moves along at once.
        if NSScreen.screens.count <= 1 {
            let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 30, height: 24))
            button.imagePosition = .imageOnly
            let animator = IconAnimator(button: button) {}
            animator.run(web, key: "k") { _ in NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in true } }
            func midX() -> CGFloat { button.layer?.sublayers?.first { $0.animation(forKey: "loop") != nil }?.frame.midX ?? -1 }
            let before = midX()
            button.setFrameSize(NSSize(width: 60, height: 24))
            check("the icon follows the button's size (\(before) -> \(midX()))", abs(before - 15) <= 1 && abs(midX() - 30) <= 1)
            animator.stop()
        }

        print(fails == 0 ? "\nall passed" : "\n\(fails) failed")
        exit(fails == 0 ? 0 : 1)
    }
}
