import SwiftUI
import WeightroomCore

/// Dark-first "pro tool" palette. The app forces dark appearance; these
/// colors define surfaces, accents, source identities, and status semantics.
enum Theme {

    // MARK: Surfaces

    static let background = Color(red: 0.055, green: 0.058, blue: 0.075)
    static let surface = Color(red: 0.086, green: 0.090, blue: 0.114)
    static let card = Color(red: 0.102, green: 0.106, blue: 0.137)
    static let cardBorder = Color.white.opacity(0.07)
    static let track = Color.white.opacity(0.08)

    // MARK: Text

    static let textPrimary = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.55)
    static let textTertiary = Color.white.opacity(0.35)

    // MARK: Accent (indigo → violet)

    static let accentStart = Color(red: 0.39, green: 0.40, blue: 0.95)
    static let accentEnd = Color(red: 0.58, green: 0.36, blue: 0.96)
    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accentStart, accentEnd],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    static var accentBarGradient: LinearGradient {
        LinearGradient(colors: [accentStart, accentEnd],
                       startPoint: .leading, endPoint: .trailing)
    }

    // MARK: Source identity colors

    static let ollama = Color(red: 0.18, green: 0.83, blue: 0.75)   // teal
    static let hf = Color(red: 0.96, green: 0.65, blue: 0.14)       // amber
    static let folder = Color(red: 0.66, green: 0.55, blue: 0.98)   // violet
    static let freeSpace = Color(red: 0.30, green: 0.31, blue: 0.36)

    static func sourceColor(_ source: SourceKind) -> Color {
        switch source {
        case .ollama: return ollama
        case .hfCache: return hf
        case .folder: return folder
        }
    }

    // MARK: Format identity colors

    static func formatColor(_ format: ModelFormat) -> Color {
        switch format {
        case .gguf: return Color(red: 0.98, green: 0.71, blue: 0.18)      // amber
        case .mlx: return Color(red: 0.72, green: 0.45, blue: 0.98)       // purple
        case .safetensors: return Color(red: 0.36, green: 0.62, blue: 0.98) // blue
        case .ollamaGGUF: return Color(red: 0.24, green: 0.78, blue: 0.72)
        case .ollamaSafetensors: return Color(red: 0.20, green: 0.72, blue: 0.85)
        case .unknown: return textTertiary
        }
    }

    // MARK: Status colors

    static let statusComplete = Color(red: 0.24, green: 0.83, blue: 0.60)
    static let statusPartial = Color(red: 0.98, green: 0.76, blue: 0.22)
    static let statusBroken = Color(red: 0.97, green: 0.45, blue: 0.45)
    static let statusEmpty = Color.white.opacity(0.35)

    static func statusColor(_ status: ModelStatus) -> Color {
        switch status {
        case .complete: return statusComplete
        case .partial: return statusPartial
        case .broken: return statusBroken
        case .empty: return statusEmpty
        }
    }
}

// MARK: - Card modifier

/// Elevated dark card with hairline border and a whisper of top light.
struct CardBackground: ViewModifier {
    var padding: CGFloat = 14

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.card)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Theme.cardBorder, lineWidth: 1)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.04), Color.clear],
                                    startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5)
                                )
                            )
                            .allowsHitTesting(false)
                    }
            )
    }
}

extension View {
    func card(padding: CGFloat = 14) -> some View {
        modifier(CardBackground(padding: padding))
    }
}