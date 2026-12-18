import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct ContentView: View {
    @Bindable var store: TransferStore
    @State private var choosingFile = false
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if store.transfers.isEmpty {
                ContentUnavailableView {
                    Label("Drop a torrent to begin", systemImage: "arrow.down.document")
                } description: {
                    Text("Files download to Downloads. Seeding stops automatically at a 1:1 ratio.")
                } actions: {
                    Button("Add Torrent…") { choosingFile = true }
                        .buttonStyle(AddTorrentButtonStyle())
                        .controlSize(.large)
                        .disabled(!store.isReady)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.transfers) { transfer in
                    TransferRow(transfer: transfer, store: store)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TransferFooter(count: store.transfers.count)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .padding(.top, 8)
        }
        .background(dropTargeted ? Color.accentColor.opacity(0.12) : Color.clear)
        .containerBackground(for: .window) {
            Color.clear.glassEffect(.regular, in: .rect)
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .dropDestination(for: URL.self) { urls, _ in
            guard store.isReady else { return false }
            Task { await store.add(urls) }
            return !urls.isEmpty
        } isTargeted: { dropTargeted = $0 }
        .fileImporter(isPresented: $choosingFile,
            allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data],
            allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await store.add(urls) }
                case .failure(let error): store.errorMessage = error.localizedDescription
                }
            }
        .alert("Transfer Problem", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("OK") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .toolbar {
            ToolbarSpacer(.flexible)
            ToolbarItem {
                Button("Add Torrent", systemImage: "plus") { choosingFile = true }
                    .keyboardShortcut("o")
                    .disabled(!store.isReady)
            }
        }
        .frame(minWidth: 680, minHeight: 420)
    }
}

private struct TransferFooter: View {
    let count: Int

    var body: some View {
        HStack {
            Text("\(count) transfers")
            Spacer()
            Label("Downloads", systemImage: "folder")
            Text("•")
            Text("Seed limit 1:1").accessibilityIdentifier("seedLimit")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding()
        .modifier(StatusGlassModifier())
    }
}

private struct TransferRow: View {
    let transfer: TransferSnapshot
    let store: TransferStore
    @State private var confirmingDeletion = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if transfer.recoveryHint != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Image(systemName: transfer.ratioStopped ? "checkmark.circle.fill" : "arrow.down.circle")
                        .foregroundStyle(transfer.ratioStopped ? Color.green : Color.accentColor)
                        .accessibilityHidden(true)
                }
                Text(transfer.name).font(.headline).lineLimit(2)
                Spacer()
                if transfer.status == "Stalled" {
                    Label(transfer.status, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary, .orange)
                        .fixedSize()
                        .help("No file data received for 30 seconds. The download will continue automatically when data arrives.")
                } else {
                    Text(transfer.status).foregroundStyle(.secondary)
                }
                Button(transfer.paused ? "Resume" : "Pause",
                    systemImage: transfer.paused ? "play.fill" : "pause.fill") {
                    Task { await store.toggle(transfer) }
                }
                .labelStyle(.iconOnly)
                .disabled(transfer.ratioStopped || transfer.recoveryHint != nil)

                Menu {
                    Button("Reveal in Finder", systemImage: "folder") {
                        Task {
                            if let url = await store.destination(transfer.id) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                    }

                    Button("Remove Transfer", systemImage: "minus.circle") {
                        Task { await store.remove(transfer.id) }
                    }

                    Button("Remove and Delete Files…", systemImage: "trash", role: .destructive) {
                        confirmingDeletion = true
                    }
                    .disabled(transfer.recoveryHint != nil)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Transfer actions")
            }

            if let hint = transfer.recoveryHint {
                Text(hint)
            } else {
                progress
            }

            if !transfer.error.isEmpty {
                Text(transfer.error).foregroundStyle(.red)
            }
        }
        .font(.caption)
        .monospacedDigit()
        .padding(.vertical, 10)
        .alert("Delete downloaded files?", isPresented: $confirmingDeletion) {
            Button("Cancel", role: .cancel) {}
            Button("Remove and Delete Files", role: .destructive) {
                Task { await store.remove(transfer.id, deleteFiles: true) }
            }
        } message: {
            Text("This removes “\(transfer.name)” from the list and permanently deletes its downloaded files. Swift Torrent also removes the download folder if it’s empty.")
        }
    }

    @ViewBuilder private var progress: some View {
        ProgressView(value: min(max(transfer.progress, 0), 1))
            .accessibilityLabel("Download progress")
        HStack {
            Text(transfer.total.formatted(.byteCount(style: .file)))
            Text(transfer.progress, format: .percent.precision(.fractionLength(1)))
            Spacer()
            Label("\(transfer.downloadRate.formatted(.byteCount(style: .file)))/s", systemImage: "arrow.down")
            Label("\(transfer.uploadRate.formatted(.byteCount(style: .file)))/s", systemImage: "arrow.up")
        }
        HStack {
            Text("Downloaded \(transfer.downloaded.formatted(.byteCount(style: .file)))")
            Text("Uploaded \(transfer.uploaded.formatted(.byteCount(style: .file)))")
            Spacer()
            Text("Ratio \(transfer.downloaded > 0 ? Double(transfer.uploaded) / Double(transfer.downloaded) : 0, format: .number.precision(.fractionLength(2))) / 1.00")
        }

        if transfer.unavailablePieces > 0 {
            Label {
                Text("^[\(transfer.unavailablePieces) piece](inflect: true) missing. This download is unlikely to finish with the current peers.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .help("Swift Torrent will keep looking for peers that have the missing pieces.")
        }
    }
}

private struct AddTorrentButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        if #available(macOS 26.0, *) {
            Button(configuration)
                .buttonStyle(.glassProminent)
        } else {
            Button(configuration)
                .buttonStyle(.borderedProminent)
        }
    }
}

private struct StatusGlassModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
        } else {
            content
                .background(.bar, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}
