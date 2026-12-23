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

    /// A media type whose first bytes aren't text: `.ts` is both TypeScript and an MPEG transport stream.
    static func isMedia(_ path: String) async -> Bool {
        guard isMediaType(path), let head = try? EditorIO.header(path) else { return false }
        // The last character may be cut at the end of the header.
        return head.contains(0) || String(decoding: head, as: UTF8.self).dropLast(3).contains("\u{FFFD}")
    }

    /// The file ready to play, streamed from disk; nil: macOS can't play the format or the file is damaged.
    static func load(path: String) async -> AVURLAsset? {
        // An agent's file: a reference movie must not reach other files or the network.
        let asset = AVURLAsset(url: URL(fileURLWithPath: path), options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
        guard let (playable, tracks) = try? await asset.load(.isPlayable, .tracks), playable, !tracks.isEmpty else { return nil }
        let video = tracks.filter { $0.mediaType == .video }
        guard !video.isEmpty else { return asset }
        // Sound alone with an undecodable picture would be a black view.
        for track in video where (try? await track.load(.isDecodable)) == true { return asset }
        return nil
    }
}

/// The editor's player, or its notice (HD-174). Never starts by itself; hidden (another tab, chat, the diff, «Сессии») →
/// paused; `stop()` releases the file.
@MainActor final class MediaPreviewView: NSView {
    private let app: AppState
    private let path: String
    private(set) var playerView: MediaPlayerView?
    private var failure: NSKeyValueObservation?
    var onFocus: (() -> Void)?

    /// `asset` nil: the notice.
    init(app: AppState, path: String, asset: AVURLAsset?) {
        self.app = app
        self.path = path
        super.init(frame: .zero)
        guard let asset else { showNotice(); return }
        let item = AVPlayerItem(asset: asset)
        let view = MediaPlayerView()
        view.player = AVPlayer(playerItem: item)
        view.controlsStyle = .inline
        view.updatesNowPlayingInfoCenter = false  // a media key must not start a hidden tab
        view.allowsVideoFrameAnalysis = false
        view.onFocus = { [weak self] in self?.onFocus?() }
        fill(with: view)
        playerView = view
        // Damage past the header shows only once the item is read.
        failure = item.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.failed() } }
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

    func stop() {
        failure = nil
        playerView?.player?.pause()
        playerView?.player?.replaceCurrentItem(with: nil)
        playerView?.player = nil
        playerView?.removeFromSuperview()
        playerView = nil
    }

    private func failed() {
        guard let view = playerView else { return }
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: view) == true
        stop()
        showNotice()
        if focused { window?.makeFirstResponder(self) }
    }

    private func showNotice() {
        fill(with: NSHostingView(rootView: MediaNotice(app: app, path: path)))
    }

    private func fill(with view: NSView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }
}

final class MediaPlayerView: AVPlayerView {
    var onFocus: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onFocus?()
        super.mouseDown(with: event)
    }
}

private struct MediaNotice: View {
    let app: AppState
    let path: String

    var body: some View {
        let _ = app.language
        EmptyPrompt(text: L10n.editorMediaUnplayable) {
            Button(L10n.revealInFinder) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                .buttonStyle(.hangar())
        }
        .background(Theme.ui.bg0)
    }
}
