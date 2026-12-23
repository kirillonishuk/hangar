import AppKit
import AVFoundation
import Foundation
import Testing
import TestSupport
@testable import HangarUI
import Workspace

/// Video and audio in the editor tab (HD-174): which files, never playing by itself, stopped and released with the tab.
@MainActor @Suite struct MediaPreviewTests {
    /// A second of silence: PCM 16 bit, mono, 8 kHz.
    private func wav(seconds: Int = 1) -> Data {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        let size = UInt32(16_000 * seconds)
        var d = Data("RIFF".utf8)
        d += le(36 + size)
        d += Data("WAVEfmt ".utf8)
        for v in [le(UInt32(16)), le(UInt16(1)), le(UInt16(1)), le(UInt32(8_000)), le(UInt32(16_000)), le(UInt16(2)), le(UInt16(16))] { d += v }
        d += Data("data".utf8)
        d += le(size)
        return d + Data(count: Int(size))
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hg медиа \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An editor pane with `file` open, not in a window.
    private func open(_ file: URL, in dir: URL) throws -> (pane: EditorPane, app: AppState, host: EditorHost) {
        var s = WorkspaceState()
        let t = s.addTask(projectId: s.addProject(name: "app", path: dir.path), name: "a")
        let tab = s.addTab(taskId: t, kind: .editor, openFile: file.path)
        let leaf = try #require(s.tasks[0].tabs.first { $0.id == tab }?.root.leaves.first?.id)
        let app = AppState(state: s, store: StateStore(directory: dir), config: HangarConfig(), configURL: dir.appendingPathComponent("c.toml"))
        let host = EditorHost(minimap: false, appearance: EditorAppearance(app.config))
        let pane = EditorPane(leafId: leaf, app: app, host: host)
        pane.load()
        return (pane, app, host)
    }

    @Test func typeDecision() {
        for name in ["a.mp4", "a.MOV", "a.m4v", "a.mp3", "a.m4a", "a.wav", "a.aac", "a.aiff", "a.flac", "a.webm", "a.mkv", "a.ogg"] {
            #expect(MediaPreview.isMediaType("/r/" + name), "\(name)")
        }
        for name in ["a.png", "a.gif", "a.tsx", "a.swift", "a.pdf", "a.zip", "a.m3u8", "mp4", "a"] {
            #expect(!MediaPreview.isMediaType("/r/" + name), "\(name)")
        }
    }

    /// `.ts` is a transport stream to macOS: a TypeScript file (also one too large for the editor) stays text.
    @Test func typeScriptIsNotAVideo() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.ts")
        try Data(("x" + String(repeating: "ы", count: 6000)).utf8).write(to: file)  // the header ends inside a letter
        #expect(await !MediaPreview.isMedia(file.path))
        try Data([0x47, 0x40, 0x00, 0x10, 0x00]).write(to: file)
        #expect(await MediaPreview.isMedia(file.path))
        #expect(await !MediaPreview.isMedia(dir.appendingPathComponent("gone.mp4").path))
    }

    /// Larger than the editor and image caps, too: played from disk.
    @Test func largeFilePlays() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("long.wav")
        try wav(seconds: 400).write(to: file)  // 6.4 MB
        let (pane, _, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        #expect(await waitUntil { pane.media?.view.playerView?.player != nil })
    }

    @Test func pausedWhenHiddenReleasedOnClose() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.wav")
        try wav(seconds: 60).write(to: file)
        let (pane, app, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        try #require(await waitUntil { pane.media != nil })
        let player = try #require(pane.media?.view.playerView?.player)
        #expect(player.rate == 0)  // never by itself
        #expect(app.editorImage.contains(pane.leafId))

        let tab = NSView()
        tab.addSubview(pane)
        player.play()
        #expect(player.rate == 1)
        tab.isHidden = true  // another tab, chat or the diff is shown
        #expect(player.rate == 0 && player.currentItem != nil)
        tab.isHidden = false
        #expect(player.rate == 0)

        player.play()
        pane.tearDown()
        #expect(player.rate == 0 && player.currentItem == nil)
        #expect(pane.media == nil && !app.editorImage.contains(pane.leafId))
    }

    /// The file is rewritten: the old player goes, the new file opens paused.
    @Test func rewrittenFileReplacesThePlayer() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.wav")
        try wav(seconds: 60).write(to: file)
        let (pane, _, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        try #require(await waitUntil { pane.media != nil })
        let old = try #require(pane.media?.view.playerView?.player)
        old.play()
        try wav(seconds: 30).write(to: file)
        pane.setVisible(true)  // checks the disk, as a file event does
        try #require(await waitUntil { pane.media.map { $0.view.playerView?.player !== old } == true })
        #expect(old.rate == 0 && old.currentItem == nil)
        #expect(pane.media?.view.playerView?.player?.rate == 0)
    }

    @Test func damagedFileShowsNotice() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.mp4")
        try Data([0, 1, 2, 3] + Array(repeating: 0xFF, count: 4096)).write(to: file)
        #expect(await MediaPreview.load(path: file.path) == nil)
        let (pane, app, host) = try open(file, in: dir)
        defer { pane.tearDown(); host.tearDown() }
        #expect(await waitUntil { pane.media != nil })
        #expect(pane.media != nil && pane.media?.view.playerView == nil)
        #expect(app.editorImage.contains(pane.leafId))
    }

    /// Closed while the file is still loading: no player appears afterwards.
    @Test func closedWhileLoading() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.wav")
        try wav().write(to: file)
        let (pane, _, host) = try open(file, in: dir)
        defer { host.tearDown() }
        try #require(await waitUntil { pane.session.files[file.path] != nil })
        pane.tearDown()
        _ = await MediaPreview.load(path: file.path)
        for _ in 0..<20 { await Task.yield() }
        #expect(pane.media == nil)
    }
}
