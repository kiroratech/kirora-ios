#if canImport(UIKit) && !os(watchOS)
import AVFoundation
import AVKit
import Network
import UIKit
import WebKit

/// A custom HTML document (format 17.4), with `allowCustomHtml`: a web view that keeps
/// nothing, may not navigate, and whose policy allows no network but HTTPS images and
/// fonts. Its only way out is `kirora.perform(action)`, whose action is checked.
final class InAppHTMLView: UIView, WKNavigationDelegate, WKScriptMessageHandler, WKUIDelegate {
    /// Runs first in the document: `kirora.perform(action)`, and links within the page, which
    /// WebKit would take for a navigation.
    private static let bridge = """
    window.kirora={perform:function(a){var u=navigator.userActivation;\
    webkit.messageHandlers.kirora.postMessage({kind:"perform",action:a,active:u?u.isActive:null})}};\
    addEventListener("click",function(v){var a=v.target.closest&&v.target.closest('a[href^="#"]');if(!a)return;\
    v.preventDefault();var i=decodeURIComponent(a.getAttribute("href").slice(1)),t=i&&document.getElementById(i);\
    if(t)t.scrollIntoView()});
    """

    /// The document's height, for a component without one: where its lowest element ends, as
    /// `scrollHeight` is never less than the view's own height. What a closed `<details>` or a
    /// clipping box hides takes no room. It goes with whether only the view's height has just
    /// changed.
    private static let heightReport = """
    addEventListener("load",function(){var r=false,w=innerWidth,e=document.documentElement,\
    m=function(n){var h=n.getBoundingClientRect().bottom+scrollY;\
    if(n===e||n===document.body||getComputedStyle(n).overflowY==="visible"&&(n.tagName!=="DETAILS"||n.open))\
    for(var c=n.firstElementChild;c;c=c.nextElementSibling)h=Math.max(h,m(c));return h},\
    s=function(){\
    webkit.messageHandlers.kirora.postMessage({kind:"height",height:Math.min(e.scrollHeight,Math.ceil(m(e))),resized:r})};s();\
    addEventListener("resize",function(){r=w===(w=innerWidth);\
    requestAnimationFrame(function(){setTimeout(function(){r=false})})});\
    if(window.ResizeObserver)new ResizeObserver(s).observe(e)});
    """

    /// How long the document may take to load before the message gives up (format 17.4).
    static let loadWait: Double = 5
    /// How long a touch counts as the contact's own, for a link the document opens.
    private static let touchCounts: Double = 5

    private var web: WKWebView?
    private let fixedHeight: Int?
    private var height: NSLayoutConstraint?
    private var documentHeight = HTMLDocumentHeight()
    private let onAction: (JSONValue, Bool) -> Void
    private var touchedAt = Date.distantPast
    private var loads = 0
    private(set) var loaded = false
    var onLoad: () -> Void = {}

    init(_ document: HTMLComponent, language: String, onAction: @escaping (JSONValue, Bool) -> Void) {
        fixedHeight = document.height
        self.onAction = onAction
        super.init(frame: .zero)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = WKUserContentController()
        for script in document.height == nil ? [Self.bridge, Self.heightReport] : [Self.bridge] {
            controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        // Held weakly: the controller would otherwise keep this view alive.
        controller.add(WeakMessageHandler(self), name: "kirora")
        configuration.userContentController = controller
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.isScrollEnabled = fixedHeight != nil
        web.scrollView.bounces = false
        web.accessibilityLabel = document.title
        addSubview(web)
        pinEdges(web, to: self)
        let height = heightAnchor.constraint(equalToConstant: CGFloat(fixedHeight ?? 0))
        height.isActive = true
        self.height = height
        // Touches are noted, never taken: the document gets them all.
        let touch = TouchRecognizer { [weak self] in self?.touchedAt = Date() }
        web.addGestureRecognizer(touch)
        self.web = web
        let policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src https:; font-src https:; form-action 'none'"
        let body = document.html.replacingOccurrences(of: #"^\s*<!doctype[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
        let page = """
        <!DOCTYPE html><html lang="\(language)"><head><meta http-equiv="Content-Security-Policy" content="\(policy)">\
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">\
        <style>html{-webkit-text-size-adjust:\(Self.textSize(UIApplication.shared.preferredContentSizeCategory))}</style></head><body style="margin:0">\(body)</body></html>
        """
        web.loadHTMLString(page, baseURL: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The user's text size, as a percentage of the default, so the document's words grow
    /// with Dynamic Type as the rest of the message does.
    private static func textSize(_ size: UIContentSizeCategory) -> String {
        let traits = UITraitCollection(preferredContentSizeCategory: size)
        return "\(Int(UIFontMetrics(forTextStyle: .body).scaledValue(for: 100, compatibleWith: traits).rounded()))%"
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        let size = Self.textSize(traitCollection.preferredContentSizeCategory)
        web?.evaluateJavaScript("document.documentElement.style.webkitTextSizeAdjust='\(size)'")
    }

    func stop() {
        web?.stopLoading()
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "kirora")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        switch kind {
        case "perform":
            guard let raw = body["action"], let action = try? JSONValue.from(raw) else { return }
            // A tap the view saw lately, and the document's own say where it has one.
            let recent = Date().timeIntervalSince(touchedAt) < Self.touchCounts
            let active = (body["active"] as? Bool) ?? true
            onAction(action, recent && active)
        case "height":
            guard fixedHeight == nil, let value = body["height"] as? Double,
                  let shown = documentHeight.reported(value, viewResized: body["resized"] as? Bool ?? false)
            else { return }
            height?.constant = CGFloat(shown)
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // Only its own first load: a document navigating itself goes, as on the web.
        loads += 1
        if loads > 1 || action.targetFrame?.isMainFrame == false {
            decisionHandler(.cancel)
            // Gone with its space.
            if loads > 1, action.targetFrame?.isMainFrame == true { isHidden = true }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !loaded else { return }
        loaded = true
        onLoad()
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}

/// Holds a script handler weakly.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// Notes each touch on a view without taking it from the view's own handling.
private final class TouchRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let noticed: @MainActor () -> Void

    init(_ noticed: @escaping @MainActor () -> Void) {
        self.noticed = noticed
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        noticed()
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// A video (format 6.11): its poster with a play button until it plays. A file plays here,
/// with buttons to pause, turn the sound on or off and fill the screen; YouTube and Vimeo
/// play in their own players, started only by a tap.
final class InAppVideoView: InAppBoxView {
    private let video: Video
    private let poster = UIImageView()
    private let play = UIButton(type: .custom)
    private let dim = UIView()
    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var embed: WKWebView?
    private var embedShown = false
    private var playback: VideoPlayback
    private let controls = UIStackView()
    private let pauseButton = UIButton(type: .custom)
    private let soundButton = UIButton(type: .custom)
    private let fullScreenButton = UIButton(type: .custom)
    /// The system's player over the whole screen, while it's open.
    private var fullScreen: AVPlayerViewController?
    /// Follows how much of the video shows.
    private var watch: Timer?
    private let onPlay: (Bool) -> Void
    private let failed: () -> Void
    #if compiler(>=5.10)
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    #else
    private var observers: [NSObjectProtocol] = []
    #endif
    /// Ready or failed, playing, and silent or not: the last two change in full screen too.
    private var watching: [NSKeyValueObservation] = []
    /// Whether the device asks apps to use less data.
    private static let network: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "io.kirora.sdk.video-network"))
        return monitor
    }()

    /// `onPlay` hears that it started (true) and reached its end (false).
    init(_ video: Video, style: InAppStyle, onPlay: @escaping (Bool) -> Void, failed: @escaping () -> Void) {
        self.video = video
        self.onPlay = onPlay
        self.failed = failed
        playback = VideoPlayback(autoplay: video.autoplay)
        super.init(frame: .zero)
        apply(Box(backgroundColor: .exact(.black), borderRadius: video.borderRadius ?? style.theme.borderRadius), style: style)
        clipsToBounds = true
        heightAnchor.constraint(equalTo: widthAnchor, multiplier: CGFloat(video.height) / CGFloat(max(video.width, 1))).isActive = true
        if case .fixed(let width) = video.displayWidth {
            let fixed = widthAnchor.constraint(equalToConstant: CGFloat(width))
            fixed.priority = .defaultHigh
            fixed.isActive = true
        }
        poster.contentMode = .scaleAspectFill
        poster.clipsToBounds = true
        poster.ignoreItsOwnSize()
        poster.isAccessibilityElement = false
        addSubview(poster)
        pinEdges(poster, to: self)
        for view in [play, controls] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            play.centerXAnchor.constraint(equalTo: centerXAnchor), play.centerYAnchor.constraint(equalTo: centerYAnchor),
            play.widthAnchor.constraint(equalToConstant: 56), play.heightAnchor.constraint(equalToConstant: 56),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor), controls.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        // The accent's round button, over the poster dimmed a little.
        play.setImage(UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)), for: .normal)
        play.tintColor = style.buttonText
        play.backgroundColor = style.accent
        play.layer.cornerRadius = 28
        dim.backgroundColor = UIColor(red: 10 / 255, green: 14 / 255, blue: 24 / 255, alpha: 0.12)
        dim.isUserInteractionEnabled = false
        poster.addSubview(dim)
        pinEdges(dim, to: poster)
        // Its name says what plays; English, as the SDK has no words of the message's own.
        play.accessibilityLabel = "Play video: \(video.label)"
        play.addTarget(self, action: #selector(tappedPlay), for: .touchUpInside)
        buildControls()
        Task { [weak self] in
            guard let image = await InAppImages.shared.load(video.poster) else { return }
            self?.poster.image = image
        }
        // The app's, and its own window's where the app has several.
        observers.append(onNotification(UIApplication.didEnterBackgroundNotification) { [weak self] in self?.pause() })
        observers.append(onNotification(UIScene.didEnterBackgroundNotification) { [weak self] in
            if self?.window?.windowScene?.activationState == .background { self?.pause() }
        })
        // A call or another app took the sound, or headphones were unplugged: iOS paused it.
        for (name, key, value) in [
            (AVAudioSession.interruptionNotification, AVAudioSessionInterruptionTypeKey, AVAudioSession.InterruptionType.began.rawValue),
            (AVAudioSession.routeChangeNotification, AVAudioSessionRouteChangeReasonKey, AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue),
        ] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard note.userInfo?[key] as? UInt == value else { return }
                MainActor.assumeIsolated { self?.soundTaken() }
            })
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Small and white on a dark circle, in the corner, once a file plays.
    private func buildControls() {
        controls.isHidden = true
        for (button, action) in [
            (pauseButton, #selector(tappedPause)), (soundButton, #selector(tappedSound)), (fullScreenButton, #selector(tappedFullScreen)),
        ] {
            button.tintColor = .white
            button.addTarget(self, action: action, for: .touchUpInside)
            let circle = UIView()
            circle.backgroundColor = UIColor.black.withAlphaComponent(0.55)
            circle.layer.cornerRadius = 15
            circle.isUserInteractionEnabled = false
            circle.translatesAutoresizingMaskIntoConstraints = false
            button.insertSubview(circle, at: 0)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 44), button.heightAnchor.constraint(equalToConstant: 44),
                circle.centerXAnchor.constraint(equalTo: button.centerXAnchor), circle.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                circle.widthAnchor.constraint(equalToConstant: 30), circle.heightAnchor.constraint(equalToConstant: 30),
            ])
            controls.addArrangedSubview(button)
        }
        set(pauseButton, "pause.fill", "Pause video")
        set(fullScreenButton, "arrow.up.left.and.arrow.down.right", "Full screen")
    }

    private func set(_ button: UIButton, _ icon: String, _ label: String) {
        button.setImage(UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        if let image = button.imageView { button.bringSubviewToFront(image) }
        button.accessibilityLabel = label
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer?.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        watch?.invalidate()
        watch = nil
        guard window != nil else {
            closeFullScreen()
            return pause()
        }
        if video.autoplay { _ = Self.network.currentPath }
        watchIfNeeded()
    }

    /// Only while there's something to watch for: one that may start by itself, plays, or
    /// is open in full screen or a service's player.
    private func watchIfNeeded() {
        guard watch == nil, window != nil, video.autoplay || playback.playing || embed != nil || fullScreen != nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }

    /// Starts one that plays by itself once enough of it shows, and pauses one scrolled away
    /// or in a tab that's closed.
    private func check() {
        if let fullScreen {
            guard fullScreen.presentingViewController == nil else { return }
            leftFullScreen()
        }
        guard video.autoplay || playback.playing || embed != nil else {
            watch?.invalidate()
            watch = nil
            return
        }
        // An app without scenes has only its own state to go by.
        guard window?.windowScene?.activationState != .background, UIApplication.shared.applicationState != .background else { return }
        let visible = visibleShare
        if embed != nil {
            if embedShown, visible <= 0 { pauseEmbed() }
            embedShown = visible > 0
            return
        }
        guard case .file = video.source else { return }
        switch playback.seen(visible, allowed: self.mayStartByItself) {
        case .play?: startFile(silent: player?.isMuted ?? true)
        case .pause?: showPaused()
        case nil: break
        }
    }

    /// Not for someone who asked for less motion, no video previews or less data.
    private var mayStartByItself: Bool {
        guard video.autoplay, !UIAccessibility.isReduceMotionEnabled, UIAccessibility.isVideoAutoplayEnabled else { return false }
        let path = Self.network.currentPath
        return path.status == .satisfied && !path.isConstrained
    }

    @objc private func tappedPlay() {
        switch video.source {
        case .file:
            playback.played()
            watchIfNeeded()
            // One that began by itself keeps the sound as it is; the contact's own start has it on.
            startFile(silent: player?.isMuted ?? false)
        case .youtube(let id):
            showEmbed("https://www.youtube-nocookie.com/embed/\(id)?autoplay=1&playsinline=1")
        case .vimeo(let id, let hash):
            showEmbed("https://player.vimeo.com/video/\(id)?\(hash.map { "h=\($0)&" } ?? "")autoplay=1&playsinline=1")
        }
    }

    @objc private func tappedPause() {
        playback.stopped()
        showPaused()
        UIAccessibility.post(notification: .layoutChanged, argument: play)
    }

    @objc private func tappedSound() {
        guard let player else { return }
        player.isMuted.toggle()
        soundChanged()
    }

    /// The system's player over the screen: `overFullScreen`, so the message stays where it is.
    @objc private func tappedFullScreen() {
        guard let player, let presenter = nearestViewController?.topmost else { return }
        let full = AVPlayerViewController()
        full.player = player
        full.modalPresentationStyle = .overFullScreen
        // One picture at a time: the layer here gets it back after.
        playerLayer?.player = nil
        fullScreen = full
        watchIfNeeded()
        presenter.present(full, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    /// Full screen closed: plays on here, or stays paused as the contact left it.
    private func leftFullScreen() {
        fullScreen = nil
        playerLayer?.player = player
        guard let player else { return }
        if player.timeControlStatus == .paused {
            playback.stopped()
            showPaused()
        } else {
            playback.played()
            showPlaying()
        }
    }

    private func startFile(silent: Bool) {
        guard case .file(let url) = video.source else { return }
        if player == nil {
            let player = AVPlayer(url: url)
            player.isMuted = silent
            let layer = AVPlayerLayer(player: player)
            layer.videoGravity = .resizeAspect
            layer.frame = bounds
            self.layer.insertSublayer(layer, above: poster.layer)
            playerLayer = layer
            self.player = player
            watchPlayer(player)
        }
        showPlaying()
        soundChanged()
        // Once its sound tracks are known, so a silent one never takes over the device's sound.
        if player?.currentItem?.status == .readyToPlay { player?.play() }
    }

    private func watchPlayer(_ player: AVPlayer) {
        observers.append(onNotification(.AVPlayerItemDidPlayToEndTime, from: player.currentItem) { [weak self] in self?.ended() })
        observers.append(onNotification(.AVPlayerItemFailedToPlayToEndTime, from: player.currentItem) { [weak self] in self?.couldNotPlay() })
        // A file that can't load fails here, not at the end of playing.
        if let item = player.currentItem {
            watching.append(item.observe(\.status) { [weak self] item, _ in
                let status = item.status
                DispatchQueue.main.async { [weak self] in self?.loaded(status) }
            })
        }
        watching.append(player.observe(\.timeControlStatus) { [weak self] player, _ in
            guard player.timeControlStatus == .playing else { return }
            DispatchQueue.main.async { [weak self] in self?.onPlay(true) }
        })
        watching.append(player.observe(\.isMuted) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.soundChanged() }
        })
    }

    private func loaded(_ status: AVPlayerItem.Status) {
        switch status {
        case .failed: couldNotPlay()
        case .readyToPlay:
            soundChanged()
            if playback.playing { player?.play() }
        default: break
        }
    }

    /// The sound button as the player is. A silent player's sound tracks are off, not only
    /// muted: a muted one still stops the music another app is playing.
    private func soundChanged() {
        guard let player else { return }
        for track in player.currentItem?.tracks ?? [] where track.assetTrack?.mediaType == .audio {
            track.isEnabled = !player.isMuted
        }
        set(soundButton, player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", player.isMuted ? "Turn sound on" : "Turn sound off")
    }

    private func showEmbed(_ address: String) {
        guard embed == nil, let url = URL(string: address) else { return }
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: bounds, configuration: configuration)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.accessibilityLabel = video.label
        addSubview(web)
        // YouTube plays only for a page or an app that says who it is; an app does with
        // its bundle id as an address.
        var request = URLRequest(url: url)
        if let app = Bundle.main.bundleIdentifier { request.setValue("https://\(app.lowercased())", forHTTPHeaderField: "Referer") }
        web.load(request)
        embed = web
        watchIfNeeded()
        play.isHidden = true
        poster.isHidden = true
        onPlay(true)
    }

    private func showPlaying() {
        play.isHidden = true
        controls.isHidden = false
    }

    private func showPaused() {
        player?.pause()
        play.isHidden = player == nil
        controls.isHidden = true
    }

    /// Paused until the contact plays it again, from where it was. A silent one plays on, and
    /// full screen has the system's own controls.
    private func soundTaken() {
        guard playback.playing, let player, !player.isMuted, fullScreen == nil else { return }
        playback.stopped()
        showPaused()
    }

    /// Stopped with the step, the message or the app.
    func pause() {
        if player != nil {
            playback.interrupted()
            showPaused()
        }
        pauseEmbed()
    }

    private func pauseEmbed() {
        embed?.evaluateJavaScript("document.querySelectorAll('video').forEach(function(v){v.pause()})")
    }

    /// The poster again, without the play button, and the failure reported once.
    private func couldNotPlay() {
        guard player != nil else { return }
        playback.stopped()
        watching = []
        watch?.invalidate()
        player?.pause()
        player = nil
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        controls.isHidden = true
        play.isHidden = true
        closeFullScreen()
        failed()
    }

    private func closeFullScreen() {
        fullScreen?.presentingViewController?.dismiss(animated: true)
        fullScreen = nil
    }

    private func ended() {
        onPlay(false)
        player?.seek(to: .zero)
        if video.loop {
            player?.play()
        } else {
            playback.stopped()
            // In full screen, the system's player shows its own button.
            if fullScreen == nil { showPaused() }
        }
    }
}
#endif
