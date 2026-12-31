import AgentStatus
import SwiftUI

/// The thin line round a chat's card that says what goes on in it (HD-206): the owner sees who works, failed, waits or has
/// a new answer without reading. It never moves and takes no place. `limit` and `unknown` have none: nothing runs and nothing
/// is broken, the icon and the words tell; a seen answer and a quiet chat need none. Not in the rail: the icon on the tile's corner would lie on the line.
enum StateOutline: CaseIterable, Equatable {
    case working, done, failed, waiting

    /// `seen`: the answer was looked at; only «done» asks.
    init?(_ state: AgentState, seen: Bool) {
        switch state {
        case .working: self = .working
        case .failed: self = .failed
        case .waiting: self = .waiting
        case .done where !seen: self = .done
        case .limit, .unknown, .done, .idle: return nil
        }
    }

    /// «Increase contrast»: every line at full strength; who waits still has the fill to itself.
    static func opacity(_ outline: StateOutline, increaseContrast: Bool) -> CGFloat {
        switch outline {
        case .working, .done: increaseContrast ? 1 : Theme.Opacity.outline
        case .failed: increaseContrast ? 1 : Theme.Opacity.outlineFailed
        case .waiting: 1
        }
    }

    var color: Color {
        let role = switch self {
        case .working: Theme.ui.working
        case .done: Theme.ui.done
        case .failed: Theme.ui.failed
        case .waiting: Theme.ui.waiting
        }
        return role.opacity(Self.opacity(self, increaseContrast: Theme.store.increaseContrast))
    }
}

extension HoverPalette {
    /// The fills of a card: who waits is lit, and hover, press and choice shine through.
    static func card(_ outline: StateOutline?) -> HoverPalette {
        guard outline == .waiting else { return .standard }
        let p = Theme.palette
        func lit(_ base: Hex) -> Color { Theme.ui.of(Theme.mix(base, p.waiting, Theme.Opacity.fill)) }
        return HoverPalette(hover: lit(p.hover), pressed: lit(p.hover2), selected: lit(p.selected))
    }

    /// What a card shows at rest; nil — the sidebar itself.
    static func rest(_ outline: StateOutline?, selected: Bool) -> Color? {
        if selected { return card(outline).selected }
        return outline == .waiting ? Theme.ui.of(Theme.mix(Theme.palette.bg1, Theme.palette.waiting, Theme.Opacity.fill)) : nil
    }
}

/// A chat's card in the sidebar: the fill, the outline, and the gap to the next one, which is there in every state, so frames
/// never touch and nothing jumps.
struct ChatCard: ViewModifier {
    let outline: StateOutline?
    let selected: Bool
    @Environment(\.rowHighlight) private var highlight

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: highlight.radius)
        content
            .environment(\.hoverPalette, .card(outline))
            .background {
                if let fill = HoverPalette.rest(outline, selected: selected) { inset(shape.fill(fill)) }
            }
            .overlay {
                if let outline { inset(shape.strokeBorder(outline.color, lineWidth: Theme.outlineWidth)).allowsHitTesting(false) }
            }
            .padding(.bottom, Theme.chatGap)
    }

    private func inset(_ view: some View) -> some View {
        view.padding(.leading, highlight.leading).padding(.trailing, highlight.trailing)
    }
}
