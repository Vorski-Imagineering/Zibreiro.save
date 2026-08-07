// Drives the screen saver view through the host lifecycle that produces a black
// screen: a session runs, macOS posts its stop notification, and a new session
// then starts inside the same host process.
//
// The check is whether the second session attaches a renderer. The view adds its
// MTKView as a subview only when the renderer is successfully attached, so a
// subview count of zero after startAnimation() means the session is rendering
// nothing — which is what reaches the display as black.
import AppKit
import Foundation
import ScreenSaver

guard CommandLine.arguments.count == 2 || CommandLine.arguments.count == 3 else {
    fputs("usage: lifecycle-test /path/to/Zibreiro.saver [idle-exit]\n", stderr)
    exit(2)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let bundlePath = CommandLine.arguments[1]
guard let bundle = Bundle(path: bundlePath), bundle.load(),
      let saverType = bundle.principalClass as? ScreenSaverView.Type,
      let screen = NSScreen.main else {
    fputs("could not load screen saver bundle or main screen\n", stderr)
    exit(1)
}

let frame = NSRect(x: 0, y: 0, width: 1280, height: 720)

func makeHostedSaver() -> ScreenSaverView? {
    let window = NSWindow(contentRect: frame, styleMask: .borderless,
                          backing: .buffered, defer: false)
    // Off-screen but genuinely on a display, matching a real saver window
    // closely enough that visibleRect is non-empty.
    window.setFrameOrigin(NSPoint(x: screen.frame.minX, y: screen.frame.minY))
    window.level = .normal
    window.alphaValue = 0.01
    guard let saver = saverType.init(frame: frame, isPreview: false) else { return nil }
    window.contentView = saver
    window.orderFrontRegardless()
    return saver
}

func spinRunLoop(seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
}

var failures = 0

// Session one: the baseline. This has always worked.
guard let first = makeHostedSaver() else {
    fputs("first session could not be created\n", stderr)
    exit(1)
}
first.startAnimation()
spinRunLoop(seconds: 0.4)
let firstAttached = first.subviews.count
print("session 1: renderer subviews=\(firstAttached)")
if firstAttached == 0 {
    print("FAIL session 1 attached no renderer")
    failures += 1
}

// macOS posts this when the saver stops. The host process is reused.
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("com.apple.screensaver.willstop"), object: nil,
    userInfo: nil, deliverImmediately: true)
spinRunLoop(seconds: 0.6)
first.stopAnimation()

// Session two, in the same process — exactly what the logs show happening.
guard let second = makeHostedSaver() else {
    fputs("second session could not be created\n", stderr)
    exit(1)
}
second.startAnimation()
spinRunLoop(seconds: 0.4)
let secondAttached = second.subviews.count
print("session 2: renderer subviews=\(secondAttached)")
if secondAttached == 0 {
    print("FAIL session 2 attached no renderer — this session renders black")
    failures += 1
}

// A view retained from the old session, with no window, must still be refused
// after a stop notification. Rejecting these is the whole point of the latch,
// and the fix must not have traded one bug for the other.
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("com.apple.screensaver.willstop"), object: nil,
    userInfo: nil, deliverImmediately: true)
spinRunLoop(seconds: 0.6)

if let stale = saverType.init(frame: frame, isPreview: false) {
    stale.startAnimation()
    spinRunLoop(seconds: 0.3)
    print("stale windowless view: renderer subviews=\(stale.subviews.count)")
    if stale.subviews.count != 0 {
        print("FAIL a windowless view attached a renderer after the stop notification")
        failures += 1
    }
} else {
    print("FAIL stale view could not be created")
    failures += 1
}

// The idle host must still exit, which is what bounds IOSurface and GPU heap
// growth across runs. Reaching the end of this wait means it did not.
if CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "idle-exit" {
    second.stopAnimation()
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name("com.apple.screensaver.willstop"), object: nil,
        userInfo: nil, deliverImmediately: true)
    spinRunLoop(seconds: 4.0)
    print("FAIL idle host did not exit within 4s of the stop notification")
    exit(1)
}

if failures == 0 {
    print("PASS both sessions attached a renderer; stale view refused")
    exit(0)
}
exit(1)
