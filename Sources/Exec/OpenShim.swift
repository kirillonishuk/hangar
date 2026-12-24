import Foundation
import Workspace

/// Hangar's own `open`, first on the PATH of its local tabs (HD-176): `<state dir>/bin/open` is a link to this app's `hangar`,
/// which shows a local page in Hangar and hands everything else to /usr/bin/open. A link left without its app is skipped
/// by the shells' PATH lookup. Nothing of the user's is touched.
public struct OpenShim: Equatable, Sendable {
    public var bin: String
    /// The `.zshenv` that puts `bin` first again after the user's own rc files (a login zsh runs path_helper before them).
    var zsh: String

    /// Creates or refreshes both under `directory`; nil when that fails or there is no `cli`: tabs then have the system's `open`.
    public static func install(in directory: URL, cli: String?) -> OpenShim? {
        let fm = FileManager.default
        guard let cli, fm.isExecutableFile(atPath: cli) else { return nil }
        let bin = directory.appendingPathComponent("bin"), zsh = directory.appendingPathComponent("zsh")
        let link = bin.appendingPathComponent("open").path, env = zsh.appendingPathComponent(".zshenv")
        do {
            for dir in [bin, zsh] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            if (try? fm.destinationOfSymbolicLink(atPath: link)) != cli {
                // Renamed into place: a running tab always finds one or the other.
                let fresh = link + ".new"
                try? fm.removeItem(atPath: fresh)
                try fm.createSymbolicLink(atPath: fresh, withDestinationPath: cli)
                guard rename(fresh, link) == 0 else { return nil }
            }
            if (try? String(contentsOf: env, encoding: .utf8)) != zshenv { try zshenv.write(to: env, atomically: true, encoding: .utf8) }
        } catch { return nil }
        return OpenShim(bin: bin.path, zsh: zsh.path)
    }

    /// Before the tab's command, after the login shell's rc files: agents and scripts inherit it.
    static let exportPath = #"export PATH="$HANGAR_OPEN_DIR:$PATH"; "#

    /// zsh prefix for the tab's own interactive shell, after Ghostty's (`ghosttyZshIntegration`), whose ZDOTDIR it keeps for our
    /// `.zshenv`. Skipped when the file is gone: a ZDOTDIR without it would lose the user's rc files.
    var zshPrefix: String {
        let dir = shellQuote(zsh)
        return "[[ -r \(dir)/.zshenv ]] && { [[ -n ${ZDOTDIR+x} ]] && export HANGAR_ZDOTDIR=\"$ZDOTDIR\"; export ZDOTDIR=\(dir); }; "
    }

    /// Same trick as Ghostty's own integration: ZDOTDIR is given back at once, so the user's files load as ever; PATH changes
    /// before the first prompt, after all of them.
    static let zshenv = #"""
    # Written by Hangar (HD-176): its `open` goes first on PATH once your own files have run. Nothing else changes.
    if [[ -n "${HANGAR_ZDOTDIR+x}" ]]; then
      'builtin' 'export' ZDOTDIR="$HANGAR_ZDOTDIR"
      'builtin' 'unset' HANGAR_ZDOTDIR
    else
      'builtin' 'unset' ZDOTDIR
    fi
    if [[ -o 'interactive' && -n "${HANGAR_OPEN_DIR-}" ]]; then
      _hangar_open_path() {
        'builtin' 'emulate' '-L' 'zsh'
        PATH="$HANGAR_OPEN_DIR:$PATH"
        precmd_functions=("${(@)precmd_functions:#_hangar_open_path}")
        'builtin' 'unfunction' '_hangar_open_path'
      }
      'builtin' 'typeset' '-ga' precmd_functions
      precmd_functions+=(_hangar_open_path)
    fi
    if [[ -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then
      'builtin' 'source' "${ZDOTDIR-$HOME}/.zshenv"
    fi

    """#
}
