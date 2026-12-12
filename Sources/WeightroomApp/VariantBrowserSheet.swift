import SwiftUI
import WeightroomCore

/// "Browse Hugging Face" — search the Hub, list every weight variant of a
/// repository (quantizations, split shards, per-quant directories), and
/// download just the selected ones. Gated repositories unlock via an HF
/// token stored in the Keychain.
struct VariantBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var store

    enum Phase: Equatable { case idle, loading, loaded, failed }

    @State private var query = ""
    @State private var results: [HFHubRepo] = []
    @State private var searchPhase: Phase = .idle
    @State private var selectedRepo: HFHubRepo?
    @State private var variants: [HFHubVariant] = []
    @State private var variantPhase: Phase = .idle
    @State private var chosen: Set<String> = []
    @State private var gatedRepo: String?
    @State private var tokenInput = ""
    @State private var hasToken = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Browse Hugging Face")
                    .font(.title3.bold())
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }

            searchBar

            if let gatedRepo {
                gatedPanel(gatedRepo)
            } else if let errorText {
                errorPanel(errorText)
            } else if selectedRepo == nil {
                searchResults
            } else {
                variantList
            }

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 640, height: 540)
        .task { hasToken = HFTokenStore.hasToken }
    }

    // MARK: - Search

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search models — e.g. Qwen3-8B GGUF", text: $query)
                .textFieldStyle(.roundedBorder)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                results = []
                searchPhase = .idle
                return
            }
            // Debounce: the .task(id:) cancellation drops superseded queries.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            await runSearch(trimmed)
        }
    }

    private func runSearch(_ query: String) async {
        searchPhase = .loading
        do {
            let api = HFHubAPI(token: HFTokenStore.read())
            let found = try await api.search(query)
            results = found
            searchPhase = .loaded
            errorText = nil
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            searchPhase = .failed
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        switch searchPhase {
        case .idle:
            emptyState("Search the Hub, pick a repository, then choose the exact variants to download.")
        case .loading:
            emptyState("Searching…")
        case .loaded:
            if results.isEmpty {
                emptyState("No repositories match “\(query.trimmingCharacters(in: .whitespaces))”.")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    List(results) { repo in
                        Button {
                            open(repo)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(repo.id)
                                        .font(.system(.callout, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("\(repo.downloads.formatted()) downloads · \(repo.likes) likes")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Variant repositories from other publishers show up here too.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        case .failed:
            emptyState("Search failed.")
        }
    }

    // MARK: - Variants

    private func open(_ repo: HFHubRepo) {
        selectedRepo = repo
        variants = []
        chosen = []
        gatedRepo = nil
        errorText = nil
        loadVariants(for: repo)
    }

    private func loadVariants(for repo: HFHubRepo) {
        variantPhase = .loading
        Task {
            do {
                let api = HFHubAPI(token: HFTokenStore.read())
                let loaded = try await api.variants(repoID: repo.id)
                variants = loaded
                variantPhase = .loaded
            } catch let error as HFHubError {
                if case .gated(let gatedID) = error {
                    gatedRepo = gatedID.isEmpty ? repo.id : gatedID
                } else {
                    errorText = error.errorDescription
                    variantPhase = .failed
                }
            } catch {
                errorText = error.localizedDescription
                variantPhase = .failed
            }
        }
    }

    @ViewBuilder
    private var variantList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    selectedRepo = nil
                    variants = []
                    chosen = []
                } label: {
                    Label("Back to search", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                Spacer()
                if let selectedRepo {
                    Text(selectedRepo.id)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            switch variantPhase {
            case .idle, .loading:
                emptyState("Listing variants…")
            case .failed:
                emptyState("Could not list variants.")
            case .loaded:
                if variants.isEmpty {
                    emptyState("No weight variant files in this repository.")
                } else {
                    List {
                        ForEach(variants) { variant in
                            VariantRow(
                                variant: variant,
                                isChosen: chosen.contains(variant.path)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if chosen.contains(variant.path) {
                                    chosen.remove(variant.path)
                                } else {
                                    chosen.insert(variant.path)
                                }
                            }
                        }
                    }
                    if variants.count == HFHubAPI.maxVariants {
                        Text("Showing the first \(HFHubAPI.maxVariants) variants.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Gated + errors

    private func gatedPanel(_ repo: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Gated repository", systemImage: "lock.fill")
                .font(.headline)
            Text("\(repo) requires license acceptance and an access token. Accept the license on huggingface.co, paste a token below (stored only in your Keychain), and Weightroom will retry.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                SecureField("hf_…", text: $tokenInput)
                    .textFieldStyle(.roundedBorder)
                Button("Save & Retry") {
                    HFTokenStore.save(tokenInput)
                    tokenInput = ""
                    hasToken = HFTokenStore.hasToken
                    if let repo = selectedRepo {
                        gatedRepo = nil
                        loadVariants(for: repo)
                    }
                }
                .disabled(tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Button("Choose a different repository") {
                gatedRepo = nil
                selectedRepo = nil
                variants = []
            }
            .font(.caption)
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func errorPanel(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Something went wrong", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Retry") {
                errorText = nil
                if let selectedRepo {
                    loadVariants(for: selectedRepo)
                } else {
                    let trimmed = query.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else {
                        searchPhase = .idle
                        return
                    }
                    Task { await runSearch(trimmed) }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func emptyState(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if hasToken {
                    Label("HF token saved", systemImage: "checkmark.seal.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if selectedRepo != nil, !chosen.isEmpty {
                    let totalBytes = variants
                        .filter { chosen.contains($0.path) }
                        .map(\.sizeBytes)
                        .reduce(0, +)
                    Text("\(chosen.count) variant\(chosen.count == 1 ? "" : "s") · \(SizeFormat.string(totalBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                guard let selectedRepo, !chosen.isEmpty else { return }
                let files = Array(chosen).sorted()
                Task {
                    await store.addHFModel(repo: selectedRepo.id, files: files)
                    dismiss()
                }
            } label: {
                Label(
                    chosen.isEmpty ? "Download Selected" : "Download \(chosen.count) Selected",
                    systemImage: "arrow.down.circle.fill"
                )
            }
            .disabled(selectedRepo == nil || chosen.isEmpty)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }
}

// MARK: - Variant row

private struct VariantRow: View {
    let variant: HFHubVariant
    let isChosen: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isChosen ? Color.accentColor : .secondary)
            if let quant = variant.quantLabel {
                Text(quant)
                    .font(.system(.caption, design: .monospaced).bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(variant.displayName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if variant.isGroup {
                    Text("grouped files")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(SizeFormat.string(variant.sizeBytes))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}