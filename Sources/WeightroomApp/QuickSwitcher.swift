import SwiftUI
import WeightroomCore

/// ⌘K command palette: fuzzy-jump to any model, then star / open / remove
/// without leaving the keyboard.
struct QuickSwitcher: View {
    @Environment(LibraryStore.self) private var store
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            // Dimming backdrop; click anywhere to dismiss.
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { store.showQuickSwitcher = false }

            VStack(spacing: 0) {
                TextField("Search models…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = results.first {
                            store.jumpTo(first)
                        }
                    }

                Divider().overlay(Theme.cardBorder)

                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results) { record in
                            Button {
                                store.jumpTo(record)
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Theme.sourceColor(record.source))
                                        .frame(width: 7, height: 7)
                                    Text(record.displayName)
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                    if let publisher = record.publisher, publisher != record.displayName {
                                        Text(publisher)
                                            .font(.caption)
                                            .foregroundStyle(Theme.textTertiary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    FormatChip(format: record.format)
                                    Text(SizeFormat.string(record.totalBytes))
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                        .monospacedDigit()
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        if results.isEmpty {
                            Text("No models match “\(query)”")
                                .font(.callout)
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.vertical, 20)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 320)

                Divider().overlay(Theme.cardBorder)
                HStack {
                    Text("↵ open · esc close")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.cardBorder, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.5), radius: 30, y: 12)
            .padding(.top, 90)
            .frame(maxWidth: 560)
        }
        .onExitCommand { store.showQuickSwitcher = false }
        .onAppear { searchFocused = true }
    }

    private var results: [ModelRecord] {
        store.quickSwitcherResults(query: query)
    }
}