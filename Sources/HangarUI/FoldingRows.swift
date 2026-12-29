import SwiftUI

/// Rows «name — reason» of a sheet (HD-192): five and «ещё N», which shows them all; a long list then scrolls.
struct FoldingRows: View {
    struct Row: Equatable, Identifiable {
        let id: String
        let title: String
        let reason: String
        /// The whole story, for the tooltip.
        let detail: String
    }

    let rows: [Row]
    @Binding var unfolded: Bool

    var body: some View {
        let folds = rows.count > Theme.deleteStaysShown + 1
        VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
            if unfolded, rows.count > Theme.deleteStaysUnfolded {
                ScrollView { list(rows) }.frame(height: Theme.deleteStaysHeight)
            } else {
                list(folds && !unfolded ? Array(rows.prefix(Theme.deleteStaysShown)) : rows)
            }
            if folds, !unfolded {
                Button(L10n.moreCount(rows.count - Theme.deleteStaysShown)) { unfolded = true }
                    .buttonStyle(.hangar(.plain, .small))
                    .padding(.leading, -Theme.Space.s2)  // its text in line with the rows
            }
        }
    }

    private func list(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
            ForEach(rows) { row in
                HStack(spacing: Theme.Space.s3) {
                    Text(verbatim: row.title).foregroundStyle(Theme.ui.text1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text(verbatim: row.reason).foregroundStyle(Theme.ui.text3).truncationMode(.middle).layoutPriority(1)
                }
                .font(Theme.Typography.secondary.font())
                .help(row.detail.isEmpty ? row.title : row.title + "\n" + row.detail)
            }
        }
    }
}

/// An explanation in a sheet: `secondary`, wraps.
struct SheetLine: View {
    let text: String
    let color: Color
    init(_ text: String, _ color: Color = Theme.ui.text2) { (self.text, self.color) = (text, color) }

    var body: some View {
        Text(verbatim: text).font(Theme.Typography.secondary.font()).foregroundStyle(color)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
    }
}
