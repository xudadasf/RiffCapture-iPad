import AVKit
import SwiftUI

/// Only the editor's AVPlayer reads this mutable value. Exports use their saved value.
final class ScoreOverlayPreviewLayout: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: ScoreOverlayLayout

    init(_ layout: ScoreOverlayLayout) { storage = layout }

    var value: ScoreOverlayLayout {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

struct RecordingEditorPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let viewport: CGSize?
    var heightScale: CGFloat = 1
    let placement: ScoreOverlayLayout
    let liveLayout: ScoreOverlayPreviewLayout
    @Binding var selected: Bool
    let showScore: Bool
    let commit: (ScoreOverlayLayout) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ host: Controller, context: Context) {
        if host.playback.player !== player { host.playback.player = player }
        host.canvas.onSelect = { selected = $0 }
        host.canvas.onCommit = commit
        host.canvas.live = liveLayout
        host.canvas.player = player
        host.canvas.configure(viewport: showScore ? viewport : nil, heightScale: heightScale, placement: placement, selected: selected)
        host.exposeScoreToAccessibility(showScore && viewport != nil)
    }

    final class Controller: UIViewController {
        let playback = AVPlayerViewController()
        let canvas = ScoreCanvas()
        private lazy var picture = UIAccessibilityElement(accessibilityContainer: view as UIView)
        private var boundsObserver: NSKeyValueObservation?

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(playback)
            view.addSubview(playback.view)
            playback.didMove(toParent: self)
            playback.videoGravity = .resizeAspect
            playback.showsPlaybackControls = false
            playback.allowsVideoFrameAnalysis = false
            playback.view.isUserInteractionEnabled = false
            picture.accessibilityLabel = "视频画面"
            picture.accessibilityIdentifier = "editor.preview.picture"
            picture.accessibilityTraits = .image
            view.accessibilityElements = [picture]
            playback.allowsPictureInPicturePlayback = false
            view.addSubview(canvas)
            boundsObserver = playback.observe(\.videoBounds, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.updateVideoBounds() }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            playback.view.frame = view.bounds
            updateVideoBounds()
        }

        func exposeScoreToAccessibility(_ visible: Bool) {
            guard view.accessibilityElements?.count != (visible ? 2 : 1) else { return }
            view.accessibilityElements = visible ? [picture, canvas] : [picture]
        }

        private func updateVideoBounds() {
            let rect = playback.videoBounds
            canvas.frame = rect.isEmpty || rect.isInfinite ? .zero : playback.view.convert(rect, to: view)
            picture.accessibilityFrameInContainerSpace = canvas.frame
            canvas.setNeedsLayout()
        }
    }
}

/// The hit area follows the composited score within the upright picture, excluding its letterbox.
final class ScoreCanvas: UIView {
    private let move = UIButton(type: .custom)
    private var handles: [ScoreOverlayLayout.Corner: UIButton] = [:]
    private var viewport: CGSize?
    private var heightScale: CGFloat = 1
    private var modelPlacement = ScoreOverlayLayout()
    private var current = ScoreOverlayLayout()
    private var startPlacement: ScoreOverlayLayout?
    private var isSelected = false
    private var lastFrameRefresh = 0.0

    var onSelect: (Bool) -> Void = { _ in }
    var onCommit: (ScoreOverlayLayout) -> Void = { _ in }
    var live: ScoreOverlayPreviewLayout?
    weak var player: AVPlayer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        move.accessibilityLabel = "移动滚动谱"
        move.accessibilityIdentifier = "scoreOverlay.move"
        move.addTarget(self, action: #selector(selectStrip), for: .touchUpInside)
        move.layer.borderColor = UIColor(CapturePalette.accent).cgColor
        addSubview(move)
        for corner in ScoreOverlayLayout.Corner.allCases {
            let handle = UIButton(type: .custom)
            handle.accessibilityIdentifier = "scoreOverlay.resize.\(corner.rawValue)"
            handle.accessibilityLabel = "缩放滚动谱" + (corner.left ? "左" : "右") + (corner.top ? "上角" : "下角")
            handle.backgroundColor = UIColor(CapturePalette.accent)
            handle.layer.cornerRadius = 7
            handle.layer.borderColor = UIColor.white.cgColor
            handle.layer.borderWidth = 2
            handle.isHidden = true
            handles[corner] = handle
            addSubview(handle)
        }
        for control in subviews {
            control.isExclusiveTouch = true
            let drag = UIPanGestureRecognizer(target: self, action: #selector(dragStrip(_:)))
            drag.maximumNumberOfTouches = 1
            control.addGestureRecognizer(drag)
        }
        let outside = UITapGestureRecognizer(target: self, action: #selector(tapCanvas(_:)))
        outside.cancelsTouchesInView = false
        addGestureRecognizer(outside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(viewport: CGSize?, heightScale: CGFloat, placement: ScoreOverlayLayout, selected: Bool) {
        guard isHidden != (viewport == nil) || self.viewport != viewport || self.heightScale != heightScale || modelPlacement != placement
                || (startPlacement == nil && isSelected != selected) else { return }
        self.viewport = viewport
        self.heightScale = heightScale
        isHidden = viewport == nil
        accessibilityElementsHidden = isHidden
        if viewport == nil { startPlacement = nil }
        if startPlacement == nil { isSelected = selected }
        if startPlacement == nil, modelPlacement != placement {
            modelPlacement = placement
            current = placement
            displayLive(force: true)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let viewport, !bounds.isEmpty else { return }
        let rect = current.frame(in: bounds, viewport: viewport, heightScale: heightScale)
        let visible = rect.intersection(bounds)
        move.frame = visible
        move.layer.borderWidth = isSelected ? 2 : 0
        // Keep both rows reachable even when a small strip sits flush against an edge.
        let top = max(7, min(bounds.height - 27, visible.minY))
        let bottom = min(bounds.height - 7, max(top + 20, visible.maxY))
        for (corner, handle) in handles {
            handle.isHidden = !isSelected || visible.isEmpty
            guard !handle.isHidden else { continue }
            let x = corner.left ? visible.minX : visible.maxX
            handle.frame = CGRect(x: max(0, min(bounds.width - 14, x - 7)),
                                  y: (corner.top ? top : bottom) - 7, width: 14, height: 14)
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let target = super.hitTest(point, with: event) else { return nil }
        // Split overlapping touch areas on thin strips and leave the middle free to move.
        let rect = move.frame
        guard isSelected else { return target }
        if abs(point.x - rect.midX) > rect.width / 4,
           let handle = handles.values.filter({ !$0.isHidden && $0.frame.insetBy(dx: -15, dy: -15).contains(point) })
            .min(by: { abs($0.center.y - point.y) < abs($1.center.y - point.y) }) {
            return handle
        }
        let padding = max(0, (44 - rect.height) / 2)
        return rect.insetBy(dx: 0, dy: -padding).contains(point) ? move : target
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.contains(point) && (isSelected || move.frame.insetBy(dx: -2, dy: -4).contains(point))
    }

    @objc private func tapCanvas(_ gesture: UITapGestureRecognizer) {
        if hitTest(gesture.location(in: self), with: nil) === self {
            isSelected = false
            onSelect(false)
            setNeedsLayout()
        }
    }

    @objc private func selectStrip() {
        player?.pause()
        isSelected = true
        onSelect(true)
        setNeedsLayout()
    }

    @objc private func dragStrip(_ gesture: UIPanGestureRecognizer) {
        guard let viewport, !bounds.isEmpty else { return }
        if gesture.state == .began {
            player?.pause()
            isSelected = true
            startPlacement = current
        }
        guard let initial = startPlacement else { return }
        if gesture.state == .cancelled || gesture.state == .failed {
            startPlacement = nil
            current = initial
            displayLive(force: true)
            return
        }
        let delta = gesture.translation(in: self)
        if let corner = handles.first(where: { $0.value === gesture.view })?.key {
            current = initial.resized(from: corner, by: delta, in: bounds, viewport: viewport, heightScale: heightScale)
        } else {
            let original = initial.frame(in: bounds, viewport: viewport, heightScale: heightScale)
            current = initial.centered(at: CGPoint(x: original.midX + delta.x, y: original.midY + delta.y),
                                       in: bounds, viewport: viewport, heightScale: heightScale)
        }
        let finished = gesture.state == .ended
        displayLive(force: finished)
        if finished {
            startPlacement = nil
            modelPlacement = current
            onCommit(current)
            onSelect(true)
        }
    }

    private func displayLive(force: Bool) {
        live?.value = current
        setNeedsLayout()
        guard let item = player?.currentItem, player?.rate == 0,
              let composition = item.videoComposition else { return }
        let now = CACurrentMediaTime()
        guard force || now - lastFrameRefresh >= 1.0 / 24 else { return }
        lastFrameRefresh = now
        // Apple QA1966: a new composition instance re-renders the displayed paused
        // frame. The CI handler, cached engraving and underlying asset stay the same.
        item.videoComposition = composition.mutableCopy() as? AVVideoComposition
    }
}
