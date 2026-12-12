import SwiftUI
import WeightroomCore

/// Card-grid alternative to the table: browse the library visually.
struct GalleryView: View {
    @Environment(LibraryStore.self) private var store

    private let columns = [GridItem(.adaptive(minimum: 230, maximum: 320), spacing: 12)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(store.sortedRecords) { record in
                    ModelCard(record: record)
                        .draggable(record.id)
                        .onTapGesture {
                            store.selection = [record.id]
                        }
                        .contextMenu {
                            BulkContextMenu(ids: [record.id])
                        }
                }
            }
            .padding(14)
        }
        .background(Theme.background)
        .scrollContentBackground(.hidden)
    }
}

/// A single model tile: identity, chips, proportional size bar, status.
struct ModelCard: View {
    @Environment(LibraryStore.self) private var store
    let record: ModelRecord

    private var maxBytes: Int64 {
        store.records.map(\.totalBytes).max() ?? 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if store.isRecordInUse(record) { PulsingDot() }
                        Text(record.displayName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let publisher = record.publisher, publisher != record.displayName {
                        Text(publisher)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Button {
                    store.toggleFavorite(record)
                } label: {
                    Image(systemName: store.isFavorite(record.id) ? "star.fill" : "star")
                        .font(.caption)
                        .foregroundStyle(store.isFavorite(record.id) ? Color.yellow : Theme.textTertiary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 4) {
                Circle()
                    .fill(Theme.sourceColor(record.source))
                    .frame(width: 6, height: 6)
                Text(record.source.label)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                FormatChip(format: record.format)
                QuantChip(quant: record.quant)
            }

            HStack(spacing: 6) {
                Text(SizeFormat.string(record.totalBytes))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .monospacedDigit()
                SizeBar(
                    fraction: maxBytes > 0 ? Double(record.totalBytes) / Double(maxBytes) : 0,
                    color: Theme.sourceColor(record.source),
                    height: 4
                )
            }

            HStack {
                StatusPill(status: record.status)
                Spacer()
                if let modified = record.modifiedAt {
                    Text(modified, format: .dateTime.month().day().year())
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            store.selection.contains(record.id)
                                ? Theme.accentStart
                                : Theme.cardBorder,
                            lineWidth: store.selection.contains(record.id) ? 1.5 : 1
                        )
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}