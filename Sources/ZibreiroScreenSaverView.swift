import AppKit
import Darwin
import Metal
import MetalKit
import OSLog
import QuartzCore
import ScreenSaver

@objc(ZibreiroScreenSaverView)
final class ZibreiroScreenSaverView: ScreenSaverView {
    private static let previewMaximumDimension: CGFloat = 1024
    private static let saverMaximumDimension: CGFloat = 2560
    private static let logger = Logger(subsystem: "com.example.Zibreiro", category: "lifecycle")
    // Names each composition on screen as it starts, so a composition can be
    // identified without reading the log. Set to false to remove the overlay.
    private static let showsCompositionName = true
    private static let compositionNameFadeSeconds: TimeInterval = 5
    // Stop notifications apply to the dedicated legacy host process, not to
    // one particular view. New views can arrive during the two-second exit
    // transition, so they must inherit the process-wide stopping state.
    private static var processIsStopping = false
    private static var pendingProcessExit: DispatchWorkItem?

    private let isPreviewMode: Bool
    private var metalView: MTKView?
    private var renderer: MetalRenderer?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var compositionNameLayer: CATextLayer?

    override init?(frame: NSRect, isPreview: Bool) {
        // legacyScreenSaver has shipped regressions where isPreview is wrong.
        // Aerial and ScreenSaverMinimal both use the tiny Settings frame as the
        // reliable discriminator on affected macOS releases.
        isPreviewMode = frame.width < 400 && frame.height < 300
        super.init(frame: frame, isPreview: isPreviewMode)
        configureInactiveAppearance()
        configureLifecycleObservers()
        let build = Bundle(for: ZibreiroScreenSaverView.self).object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        Self.logger.notice("view init build=\(build, privacy: .public) pid=\(ProcessInfo.processInfo.processIdentifier) frame=\(Int(frame.width))x\(Int(frame.height)) hostPreviewArgument=\(isPreview) detectedPreview=\(self.isPreviewMode)")
    }

    required init?(coder: NSCoder) {
        // ScreenSaverView's archive path is only used by older hosts. Treat it
        // conservatively as preview-sized; the regular screen-saver path uses
        // the designated initializer above.
        isPreviewMode = true
        super.init(coder: coder)
        configureInactiveAppearance()
    }

    deinit {
        Self.logger.notice("view deinit preview=\(self.isPreviewMode)")
        for observer in lifecycleObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        releaseRenderer()
    }

    override func animateOneFrame() {
        // ScreenSaverView is the sole frame scheduler. MetalKit's own timer is
        // deliberately disabled in configureRenderer().
        guard shouldKeepRenderer else {
            releaseRenderer()
            return
        }
        configureRendererIfNeeded()
        metalView?.draw()
    }

    override func startAnimation() {
        if Self.processIsStopping {
            // The stop notification arrives for the session that is ending, but
            // macOS reuses this host process and can create the next session's
            // views before delivering it. A view that is on screen and being
            // asked to animate is that next session, not a retained corpse of
            // the last one, so the process is being reused rather than shut
            // down: clear the latch and call off the exit.
            //
            // Retained views from the old session do not reach here, because
            // they no longer satisfy these conditions. Leaving the latch set
            // for them was what rendered the new session black.
            guard isPresentable else {
                Self.logger.notice("startAnimation rejected because legacy host process is stopping")
                return
            }
            Self.logger.notice("legacy host process reused for a new session; cancelling scheduled exit")
            Self.processIsStopping = false
            Self.pendingProcessExit?.cancel()
            Self.pendingProcessExit = nil
        }
        let isNewStart = !isAnimating
        Self.logger.notice("startAnimation new=\(isNewStart) preview=\(self.isPreviewMode) frame=\(Int(self.frame.width))x\(Int(self.frame.height)) bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)) windowAttached=\(self.window != nil) hidden=\(self.isHiddenOrHasHiddenAncestor)")
        if isNewStart {
            super.startAnimation()
        }
        guard shouldKeepRenderer else {
            Self.logger.error("startAnimation could not keep renderer windowAttached=\(self.window != nil) hidden=\(self.isHiddenOrHasHiddenAncestor) visibleRectEmpty=\(self.visibleRect.isEmpty)")
            self.layer?.backgroundColor = NSColor.systemRed.cgColor
            releaseRenderer()
            return
        }
        configureRendererIfNeeded()
        if isNewStart {
            renderer?.startNewComposition()
            showCompositionName()
        }
        metalView?.draw()
    }

    override func stopAnimation() {
        Self.logger.notice("stopAnimation preview=\(self.isPreviewMode) isAnimating=\(self.isAnimating)")
        if isAnimating {
            super.stopAnimation()
        }
        releaseRenderer()
    }

    override func viewDidHide() {
        super.viewDidHide()
        Self.logger.notice("viewDidHide preview=\(self.isPreviewMode)")
        // System Settings does not reliably balance startAnimation() with
        // stopAnimation() when its preview is replaced or navigated away from.
        releaseRenderer()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        Self.logger.notice("viewDidUnhide preview=\(self.isPreviewMode) windowAttached=\(self.window != nil)")
        reconcileRendererWithVisibility()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        Self.logger.notice("viewDidMoveToWindow preview=\(self.isPreviewMode) attached=\(self.window != nil) hidden=\(self.isHiddenOrHasHiddenAncestor)")
        reconcileRendererWithVisibility()
    }

    override func layout() {
        super.layout()
        metalView?.frame = bounds
        updateDrawableSize()
    }

    private func configureInactiveAppearance() {
        animationTimeInterval = 1.0 / 30.0
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    // On screen and able to draw, independent of whether animation has started.
    // startAnimation() needs this before calling super, when isAnimating is
    // still false, so the two checks are kept apart.
    private var isPresentable: Bool {
        window != nil && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
    }

    private var shouldKeepRenderer: Bool {
        // The Wallpaper bridge does not expose reliable NSWindow visibility or
        // occlusion state during startup. Use ScreenSaverView's own lifecycle
        // signals here; the willstop host-exit workaround below is the hard
        // guarantee against retained off-screen instances.
        !Self.processIsStopping && isAnimating && isPresentable
    }

    private func configureLifecycleObservers() {
        guard !isPreviewMode else { return }

        // Sonoma and later can omit stopAnimation(), retain every old view,
        // and keep their timers running in the Wallpaper legacy host. This
        // distributed notification is the lifecycle workaround used by Aerial
        // and the AerialScreensaver/ScreenSaverMinimal reference project.
        let center = DistributedNotificationCenter.default()
        for name in ["com.apple.screensaver.willstop", "com.apple.screensaver.didstop"] {
            let observer = center.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                self?.screenSaverHostWillStop()
            }
            lifecycleObservers.append(observer)
        }
    }

    private func reconcileRendererWithVisibility() {
        if shouldKeepRenderer {
            configureRendererIfNeeded()
        } else {
            releaseRenderer()
        }
    }

    private func screenSaverHostWillStop() {
        guard !isPreviewMode else { return }
        Self.logger.notice("received screen saver stop notification; releasing renderer and scheduling host exit")
        Self.processIsStopping = true
        releaseRenderer()

        guard Self.pendingProcessExit == nil else { return }

        // The process is a dedicated legacyScreenSaver host. macOS 14+ may
        // leave it alive indefinitely with all old ScreenSaverViews retained.
        // A short delay lets the host finish its exit transition, then process
        // termination provides a hard guarantee that IOSurfaces and GPU heaps
        // cannot survive into the next saver run.
        //
        // The delay is also the window in which the host may be handed a new
        // session instead. startAnimation() cancels this if that happens, so
        // the exit only ever lands on a genuinely idle host.
        let exitWork = DispatchWorkItem {
            Self.pendingProcessExit = nil
            guard Self.processIsStopping else {
                Self.logger.notice("scheduled host exit abandoned; process is serving a new session")
                return
            }
            Darwin.exit(0)
        }
        Self.pendingProcessExit = exitWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: exitWork)
    }

    private func configureRendererIfNeeded() {
        guard metalView == nil, shouldKeepRenderer else { return }
        Self.logger.notice("configuring renderer preview=\(self.isPreviewMode) bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)) windowAttached=\(self.window != nil) hidden=\(self.isHiddenOrHasHiddenAncestor)")

        guard let device = MTLCreateSystemDefaultDevice() else {
            Self.logger.error("MTLCreateSystemDefaultDevice returned nil")
            layer?.backgroundColor = NSColor.systemRed.cgColor
            return
        }

        let view = MTKView(frame: bounds, device: device)
        view.autoresizingMask = [.width, .height]
        // The WebGL reference's shader values are display-referred sRGB values.
        // Preserve those values in a float drawable and tag them accordingly.
        view.colorPixelFormat = .rgba16Float
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = isPreviewMode ? 12 : 30
        view.autoResizeDrawable = false
        if let metalLayer = view.layer as? CAMetalLayer {
            // Two buffers are enough for a manually driven 30 FPS saver and
            // bound the largest IOSurface pool MTKView can retain.
            metalLayer.maximumDrawableCount = 2
        }

        updateDrawableSize(for: view)

        do {
            let renderer = try MetalRenderer(device: device, bundle: Bundle(for: ZibreiroScreenSaverView.self))
            addSubview(view)
            updateDrawableSize(for: view)
            renderer.attach(to: view)
            view.delegate = renderer
            metalView = view
            self.renderer = renderer
            Self.logger.notice("renderer attached preview=\(self.isPreviewMode) drawable=\(Int(view.drawableSize.width))x\(Int(view.drawableSize.height))")
        } catch {
            view.releaseDrawables()
            view.removeFromSuperview()
            Self.logger.error("renderer creation failed error=\(error.localizedDescription, privacy: .public)")
            layer?.backgroundColor = NSColor.magenta.cgColor
        }
    }

    // The overlay is a CATextLayer rather than a subview so it composites above
    // the MTKView without taking part in layout, and so the fade is a Core
    // Animation property animation that needs no frame-by-frame involvement
    // from the renderer.
    private func showCompositionName() {
        guard Self.showsCompositionName, let renderer else { return }
        removeCompositionName()
        guard let hostLayer = layer else { return }

        let text = CATextLayer()
        text.string = renderer.currentScenarioName
        text.font = "Menlo" as CFTypeRef
        text.fontSize = isPreviewMode ? 11 : 34
        text.alignmentMode = .right
        text.truncationMode = .none
        text.contentsScale = window?.backingScaleFactor ?? 2
        // Dark type on the light compositions, light type on the dark ones.
        text.foregroundColor = renderer.currentModeIsDay
            ? NSColor(white: 0.10, alpha: 0.75).cgColor
            : NSColor(white: 0.95, alpha: 0.70).cgColor
        // Bottom right, inset by a margin that scales with the frame so it sits
        // the same distance in on a preview tile as on a 5K display.
        let height = text.fontSize * 1.5
        let margin = max(text.fontSize, min(bounds.width, bounds.height) * 0.04)
        text.frame = CGRect(x: 0, y: margin, width: bounds.width - margin, height: height)
        // AppKit reorders sublayers to match subview order during layout, which
        // would otherwise put the MTKView's layer over this one. zPosition is
        // independent of sublayer order and survives that.
        text.zPosition = 1000
        hostLayer.addSublayer(text)
        compositionNameLayer = text

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = Self.compositionNameFadeSeconds
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        // The layer holds at zero once the animation completes rather than
        // snapping back to full opacity, which is CATextLayer's default.
        text.opacity = 0
        text.add(fade, forKey: "fade")
        Self.logger.notice("composition name shown name=\(renderer.currentScenarioName, privacy: .public)")
    }

    private func removeCompositionName() {
        compositionNameLayer?.removeFromSuperlayer()
        compositionNameLayer = nil
    }

    private func updateDrawableSize() {
        guard let metalView else { return }
        updateDrawableSize(for: metalView)
    }

    private func updateDrawableSize(for metalView: MTKView) {
        // The artwork is deliberately soft. A bounded render size is visually
        // equivalent on high-DPI displays while preventing one 5K/6K view from
        // allocating hundreds of megabytes per drawable and pigment texture.
        let maximumDimension = isPreviewMode
            ? Self.previewMaximumDimension
            : Self.saverMaximumDimension
        let nativeSize = metalView.convertToBacking(metalView.bounds).size
        let longestSide = max(nativeSize.width, nativeSize.height)
        guard longestSide > 0 else { return }
        let scale = min(1, maximumDimension / longestSide)
        metalView.drawableSize = CGSize(
            width: max(1, floor(nativeSize.width * scale)),
            height: max(1, floor(nativeSize.height * scale)))
    }

    private func releaseRenderer() {
        // MTKView owns Core Animation drawable pools. Removing the view and
        // releasing its delegate lets the legacy host return both those pools
        // and Zibreiro's offscreen Metal texture while it remains idle.
        let releasedRenderer = renderer
        if releasedRenderer != nil || metalView != nil {
            Self.logger.notice("releasing renderer preview=\(self.isPreviewMode)")
        }
        renderer = nil
        metalView?.delegate = nil
        metalView?.isPaused = true
        releasedRenderer?.shutdown()
        metalView?.releaseDrawables()
        metalView?.removeFromSuperview()
        metalView = nil
        removeCompositionName()
    }
}
