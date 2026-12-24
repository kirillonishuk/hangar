import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// Which files the editor tab plays instead of «Бинарный файл», and whether macOS can (HD-174).
enum MediaPreview {
    /// Containers macOS declares no type for: known here only so they get the «can't play» notice, not «binary file».
    private static let undeclared: Set<String> = ["mkv", "mka", "weba"]

    static func isMediaType(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return undeclared.contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .audiovisualContent) == true
    }

    /// A media type whose first bytes aren't text. Off the main thread.
    static func isMedia(_ path: String) async -> Bool {
        guard isMediaType(path), let head = try? EditorIO.header(path) else { return false }
        // `.ts` and `.mts` are TypeScript too, in any encoding: only transport stream packets are a video.
        let ext = (path as NSString).pathExtension
        if UTType(filenameExtension: ext)?.conforms(to: .mpeg2TransportStream) == true { return isTransportStream(head) }
        // The last character may be cut at the end of the header.
        return head.contains(0) || String(decoding: head, as: UTF8.self).dropLast(3).contains("\u{FFFD}")
    }

    /// The sync byte 0x47 opens two packets in a row: 188 bytes each, or 192 with a 4-byte timestamp in front (m2ts).
    static func isTransportStream(_ head: Data) -> Bool {
        let bytes = [UInt8](head)
        return [(0, 188), (4, 196)].contains { bytes.count > $1 && bytes[$0] == 0x47 && bytes[$1] == 0x47 }
    }

    /// The file ready to play, streamed from disk; nil: macOS can't play the format, the file is damaged, or its
    /// media is in other files.
    static func load(path: String) async -> Playable? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path), options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
        guard let (playable, tracks) = try? await asset.load(.isPlayable, .tracks), playable, !tracks.isEmpty else { return nil }
        // An agent's file must not reach other files: `forbidAll` still plays a reference movie of a `file:///` path.
        for track in tracks where (try? await track.load(.isSelfContained)) != true { return nil }
        let video = tracks.filter { $0.mediaType == .video }
        guard !video.isEmpty else { return Playable(asset: asset, hasVideo: false) }
        // Sound alone with an undecodable picture would be a black view.
        for track in video where (try? await track.load(.isDecodable)) == true { return Playable(asset: asset, hasVideo: true) }
        return nil
    }

    struct Playable: Sendable {
        let asset: AVURLAsset
        let hasVideo: Bool
    }

    /// What the editor shows for a media file.
    enum Content {
        case player(Playable)
        case unplayable
        case missing
    }
}

/// The editor's player, or its notice (HD-174), on the theme's background: a video fills the pane, sound is the file's
/// name over a player bar. Never starts by itself; hidden (another tab, chat, the diff, «Сессии») → paused; `stop()`
/// releases the file.
@MainActor final class MediaPreviewView: NSView {
    private let app: AppState
    private let path: String
    private let backdrop = MediaBackdrop()
    private(set) var playerView: MediaPlayerView?
    /// The icon and name over the bar; nil for a video or a notice.
    private var title: NSView?
    private var observers: [NSKeyValueObservation] = []
    var onFocus: (() -> Void)?

    init(app: AppState, path: String, content: MediaPreview.Content) {
        self.app = app
        self.path = path
        super.init(frame: .zero)
        addSubview(backdrop)
        switch content {
        case .player(let playable): showPlayer(playable)
        case .unplayable: showNotice(.unplayable)
        case .missing: showNotice(.missing)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// What takes the keys (space, arrows): the player, else this view (off the Monaco under it).
    var keyView: NSView { playerView ?? self }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(keyView)
        onFocus?()
    }

    override func viewDidHide() {
        super.viewDidHide()
        playerView?.player?.pause()
    }

    override func layout() {
        super.layout()
        for view in subviews where view !== title && view !== playerView { view.frame = bounds }
        guard let title else { playerView?.frame = bounds; return }
        let width = min(Theme.sheetWidth, bounds.width)
        let nameHeight = Theme.Typography.body.lineHeight, barHeight = Theme.Height.barToolbar
        let x = ((bounds.width - width) / 2).rounded()
        let y = ((bounds.height - nameHeight - Theme.Space.s3 - barHeight) / 2).rounded()
        playerView?.frame = NSRect(x: x, y: y, width: width, height: barHeight)
        title.frame = NSRect(x: x, y: y + barHeight + Theme.Space.s3, width: width, height: nameHeight)
    }

    func stop() {
        observers = []
        playerView?.player?.pause()
        playerView?.player?.replaceCurrentItem(with: nil)
        playerView?.player = nil
        playerView?.removeFromSuperview()
        playerView = nil
        title?.removeFromSuperview()
        title = nil
    }

    private func showPlayer(_ playable: MediaPreview.Playable) {
        let item = AVPlayerItem(asset: playable.asset)
        let view = MediaPlayerView()
        view.player = AVPlayer(playerItem: item)
        view.controlsStyle = .inline
        view.updatesNowPlayingInfoCenter = false  // a media key must not start a hidden tab
        view.allowsVideoFrameAnalysis = false
        view.onFocus = { [weak self] in self?.onFocus?() }
        // AVPlayerView's own background (black, or grey with a logo for sound) can't be set: the theme's goes over it.
        let cover = MediaBackdrop()
        if let overlay = view.contentOverlayView {
            cover.frame = overlay.bounds
            cover.autoresizingMask = [.width, .height]
            overlay.addSubview(cover)
        }
        addSubview(view)
        playerView = view
        if !playable.hasVideo {
            let label = NSHostingView(rootView: MediaTitle(name: (path as NSString).lastPathComponent))
            label.sizingOptions = []
            addSubview(label)
            title = label
        }
        observers = [
            // Damage past the header shows only once the item is read.
            item.observe(\.status) { [weak self] item, _ in
                let failed = item.status == .failed
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { if failed { self?.failed() } else { self?.playerView?.keepKeyboard() } } }
            },
            item.observe(\.presentationSize, options: .initial) { [weak cover] item, _ in
                let size = item.presentationSize
                DispatchQueue.main.async { [weak cover] in MainActor.assumeIsolated { cover?.picture = size } }
            },
        ]
        needsLayout = true
    }

    private func failed() {
        guard let view = playerView else { return }
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: view) == true
        stop()
        showNotice(.unplayable)
        if focused { window?.makeFirstResponder(self) }
    }

    private func showNotice(_ kind: MediaNotice.Kind) {
        let notice = NSHostingView(rootView: MediaNotice(app: app, path: path, kind: kind))
        notice.sizingOptions = []
        addSubview(notice)
        needsLayout = true
    }
}

/// The theme's `bg0` everywhere but the video's picture (`picture`: its size, zero for none); never takes the mouse.
final class MediaBackdrop: NSView {
    var picture = CGSize.zero { didSet { if picture != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        observeTheme(#selector(themeChanged))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func themeChanged() { needsDisplay = true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.bg0.setFill()
        bounds.fill()
        guard picture.width > 0, picture.height > 0 else { return }
        // Rounded outwards: never a strip over the picture's edge.
        backingAlignedRect(AVMakeRect(aspectRatio: picture, insideRect: bounds), options: .alignAllEdgesOutward).fill(using: .clear)
    }
}

final class MediaPlayerView: AVPlayerView {
    var onFocus: (() -> Void)?
    private var tookKeyboard = false

    override func becomeFirstResponder() -> Bool {
        tookKeyboard = true
        return super.becomeFirstResponder()
    }

    /// AVKit rebuilds its controls once the file is read: the one with the keyboard goes, and the keys with it, to the window.
    func keepKeyboard() {
        guard tookKeyboard, let window, window.firstResponder === window else { return }
        window.makeFirstResponder(self)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onFocus?()
        super.mouseDown(with: event)
    }
}

/// A sound file's icon and name over its player bar.
private struct MediaTitle: View {
    let name: String

    var body: some View {
        HStack(spacing: Theme.Space.iconGap) {
            FileIconView(name: name)
            Text(verbatim: name)
                .font(Theme.Typography.body.font(.semibold))
                .foregroundStyle(Theme.ui.text0)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, Theme.Space.s3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MediaNotice: View {
    enum Kind { case unplayable, missing }
    let app: AppState
    let path: String
    let kind: Kind

    var body: some View {
        let _ = app.language
        EmptyPrompt(text: kind == .missing ? L10n.editorMissing : L10n.editorMediaUnplayable) {
            if kind == .unplayable {
                Button(L10n.revealInFinder) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    .buttonStyle(.hangar())
            }
        }
    }
}
