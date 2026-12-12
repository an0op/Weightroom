import SwiftUI
import AppKit

/// App identity helpers: version strings read from the bundle.
enum AppInfo {
    static var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    static var version: String {
        "Version \(shortVersion) (build \(build))"
    }
}

/// Custom About panel: identity, version, links, license line.
struct AboutView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 88, height: 88)
            Text("Weightroom")
                .font(.title2.bold())
            Text(AppInfo.version)
                .font(.callout)
                .foregroundStyle(Theme.textSecondary)
            Text("AI model weight housekeeping for macOS — scan, organize, and reclaim storage across Ollama, Hugging Face, and your own model folders.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: 18) {
                Link("GitHub", destination: URL(string: "https://github.com/an0op/Weightroom")!)
                Link("Report an Issue", destination: URL(string: "https://github.com/an0op/Weightroom/issues")!)
            }
            .font(.callout)
            Divider()
                .padding(.top, 4)
            Text("Copyright (c) 2026 Anoop Kumar Latha — MIT License")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(28)
        .frame(width: 400)
    }
}

/// AppKit-managed About window. Kept outside SwiftUI scenes so the menu
/// command can open it regardless of which windows are currently open
/// (the app also lives on as a menu-bar extra).
@MainActor
enum AboutWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: AboutView())
            let w = NSWindow(contentViewController: hosting)
            w.styleMask = [.titled, .closable]
            w.title = "About Weightroom"
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}