import Foundation

/// The files of one editor tab on the Swift side: what was loaded (stamp), dirty, read-only, conflict; it reads and
/// saves through `EditorIO` and tells the page what to show through `send` (HD-080). The buffers live in Monaco.
@MainActor final class EditorSession {
    struct File {
        var stamp: FileStamp?
        var dirty = false
        var readOnly = false
        /// Not loaded (too large, binary, missing): the tab shows only its notice.
        var refused = false
        var conflict = false
        /// The conflict is that the file is no longer on disk.
        var gone = false

        /// A buffer carried to the other page: the latest stamp / conflict (a save may have finished meanwhile), but
        /// still unsaved — text typed on the old page during the move is not what that save wrote.
        static func carried(_ moved: File, latest: File?) -> File {
            guard var file = latest else { return moved }
            file.dirty = moved.dirty
            return file
        }
    }

    let io: EditorIO
    let limits: EditorLimits
    private let send: (EditorCommand) -> Void
    private(set) var files: [String: File] = [:]
    /// A file's dirty flag changed (the tab's dot).
    var onDirty: ((String, Bool) -> Void)?
    /// An editable text file is now in the page (path, text): the language server gets it.
    var onOpened: ((String, String) -> Void)?
    /// A binary or too large file got its notice: the pane may show it as an image, a document or
    /// play it instead (HD-142, HD-174, HD-177).
    var onNotText: ((String) -> Void)?

    init(io: EditorIO, limits: EditorLimits = EditorLimits(), send: @escaping (EditorCommand) -> Void) {
        self.io = io
        self.limits = limits
        self.send = send
    }

    func isDirty(_ path: String) -> Bool { files[path]?.dirty == true }
    func isReadOnly(_ path: String) -> Bool { files[path]?.readOnly == true }
    var anyDirty: Bool { files.values.contains { $0.dirty } }

    /// Loads the file into the page (once) and focuses it at the line / column.
    func open(path: String, line: Int?, column: Int?) async {
        if files[path] != nil {
            send(.activate(path: path, line: line, column: line == nil ? column : column ?? 1))
            return
        }
        // A second open while this one reads only activates; `refused` until loaded keeps disk checks and saves off it.
        files[path] = File(readOnly: true, refused: true)
        var open = EditorOpen(path: path, text: nil, readOnly: true, notice: nil, line: line ?? 1, column: column ?? 1)
        var file = File(readOnly: true, refused: true)
        var notText = false
        do {
            // A document of this Mac is shown over the page (HD-177): no «binary file» flash while it loads.
            let document = io.isLocal && DocumentPreview.isDocumentType(realPath(path))
            switch try await io.read(path, limits.refuse) {
            case .text(let text, _) where document && DocumentPreview.isNotText(text, path: realPath(path)): notText = true
            case .text(let text, let stamp):
                let large = text.utf8.count > limits.editable
                // Go to definition lands in node_modules (or site-packages, the Go / Cargo caches): shown, never edited by accident.
                let dependency = LspMap.isDependency(path)
                open.text = text
                open.readOnly = large || dependency
                open.notice = large ? L10n.editorLargeReadOnly : dependency ? L10n.editorDependencyReadOnly : nil
                file = File(stamp: stamp, readOnly: large || dependency)
            case .tooLarge(let size): open.notice = document ? nil : L10n.editorTooLarge(size); notText = true
            case .binary: open.notice = document ? nil : L10n.editorBinary; notText = true
            case .special: open.notice = L10n.editorSpecialFile  // not to the image preview either: it would read it
            case .missing: open.notice = L10n.editorMissing
            }
        } catch {
            open.notice = L10n.editorReadFailed(String(describing: error))
        }
        guard files[path] != nil else { return }  // closed while reading
        files[path] = file
        send(.open(open))
        if let text = open.text, text.utf8.count <= limits.editable { onOpened?(path, text) }
        if notText { onNotText?(path) }
    }

    /// The diff's working side: read here and tracked like an open file (the page gets it inside `.diff`).
    /// nil: not a text file the editor takes (missing, binary, too large).
    func adopt(path: String) async -> (text: String, readOnly: Bool)? {
        guard case .text(let text, let stamp)? = try? await io.read(path, limits.refuse) else { return nil }
        let large = text.utf8.count > limits.editable
        files[path] = File(stamp: stamp, readOnly: large)
        return (text, large)
    }

    /// An editor pane moved to the other Monaco page with this buffer (maybe unsaved): it opens there as it was.
    func adopt(path: String, text: String, file: File, line: Int?, column: Int?) {
        files[path] = file
        send(.open(EditorOpen(path: path, text: text, readOnly: file.readOnly, notice: nil, line: line ?? 1, column: column ?? 1,
                              dirty: file.dirty)))
        onDirty?(path, file.dirty)
        if file.conflict { send(.conflict(path: path, shown: true, gone: file.gone)) }
        if text.utf8.count <= limits.editable { onOpened?(path, text) }
    }

    func close(path: String) {
        files[path] = nil
    }

    func handle(_ message: BridgeMessage) async {
        switch message {
        case .changed(let path, let dirty):
            guard files[path] != nil, files[path]?.dirty != dirty else { return }
            files[path]?.dirty = dirty
            onDirty?(path, dirty)
        case .save(let path, let text): await save(path, text)
        case .conflict(let path, let keepMine):
            guard files[path]?.conflict == true else { return }
            setConflict(path, false)
            if keepMine {
                // Gone: without a stamp the next save makes the file anew — the user asked for it.
                do { files[path]?.stamp = try await io.stat(path) } catch {}
            } else {
                await reload(path)
            }
        default: break
        }
    }

    private func save(_ path: String, _ text: String) async {
        guard let file = files[path], !file.readOnly, !file.refused else { return }
        guard !file.conflict else { setConflict(path, true, gone: file.gone); return }
        do {
            // Changed on disk since the load (no watcher event yet, or a server): ask instead of overwriting. Gone since
            // then (renamed, moved, deleted): ask too, or the old path would appear again.
            let current = try await io.stat(path)
            if current != file.stamp {
                setConflict(path, true, gone: current == nil)
                return
            }
            let stamp = try await io.write(path, text)
            guard files[path] != nil else { return }
            files[path]?.stamp = stamp
            files[path]?.dirty = false
            onDirty?(path, false)
            send(.saved(path: path))
        } catch {
            send(.notice(path: path, text: L10n.editorSaveFailed(String(describing: error))))
        }
    }

    /// Re-stats the open files (FSEvents for local ones, focus for remote): clean buffers reload, dirty ones get the bar.
    func checkDisk(_ only: Set<String>? = nil) async {
        for (path, file) in files where !file.refused && (only?.contains(path) ?? true) {
            guard let current = try? await io.stat(path), let latest = files[path] else { continue }
            switch diskChange(loaded: latest.stamp, current: current, dirty: latest.dirty) {
            case .none: if latest.conflict { setConflict(path, false) }  // as it was loaded again (put back)
            case .reload: await reload(path)
            case .conflict:
                guard !latest.conflict || latest.gone else { continue }
                setConflict(path, true)
            }
        }
    }

    private func setConflict(_ path: String, _ shown: Bool, gone: Bool = false) {
        files[path]?.conflict = shown
        files[path]?.gone = gone
        send(.conflict(path: path, shown: shown, gone: gone))
    }

    private func reload(_ path: String) async {
        guard case .text(let text, let stamp)? = try? await io.read(path, limits.refuse), files[path] != nil else { return }
        files[path]?.stamp = stamp
        files[path]?.dirty = false
        if files[path]?.conflict == true { setConflict(path, false) }  // gone for a moment (a stash, a formatter) and back
        onDirty?(path, false)
        send(.reload(path: path, text: text))
    }
}
