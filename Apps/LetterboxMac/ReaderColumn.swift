import AppKit
import LetterboxCore
import SwiftUI

struct ReaderColumn: View {
    @Environment(\.theme) private var theme
    @Environment(ConfigStore.self) private var configStore
    @State private var search = ""
    let reader: ReaderStore?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(background: theme.color(.toolbar), leading: 10, trailing: 10) {
                HStack(spacing: 2) {
                    IconButton(systemImage: "square.and.pencil", label: "New Message")
                    Color.clear.frame(width: 10)
                    IconButton(systemImage: "arrowshape.turn.up.left", label: "Reply")
                    IconButton(systemImage: "arrowshape.turn.up.left.2", label: "Reply All")
                    IconButton(systemImage: "arrowshape.turn.up.right", label: "Forward")
                    Color.clear.frame(width: 10)
                    IconButton(systemImage: "archivebox", label: "Archive (⇧⌘A)")
                    IconButton(systemImage: "trash", label: "Delete")
                    IconButton(systemImage: "flag", label: "Flag")
                        .foregroundStyle(Metrics.flag)
                }
                .foregroundStyle(theme.color(.secondaryText))
                Spacer(minLength: 12)
                searchField
            }

            if let error = configStore.error {
                ConfigErrorBanner(error: error, folder: configStore.folder.root)
                    .padding(EdgeInsets(top: 16, leading: 28, bottom: 0, trailing: 28))
            }
            if let reader, reader.conversation != nil {
                ConversationView(reader: reader)
            } else {
                EmptyState(title: "No Message Selected", detail: "")
            }
        }
        .background(theme.color(.reader))
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.color(.secondaryText))
            TextField("Search mail", text: $search)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
        }
        .padding(.horizontal, 12)
        .frame(minWidth: 240, maxWidth: 400)
        .frame(height: 32)
        .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ConfigErrorBanner: View {
    @Environment(\.theme) private var theme
    let error: ConfigError
    let folder: URL

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Metrics.flag)
            VStack(alignment: .leading, spacing: 3) {
                Text("There's a problem in \(error.file)\(error.line.map { ", line \($0)" } ?? "")")
                    .fontWeight(.semibold)
                Text(error.problem)
                    .textSelection(.enabled)
                Text("Letterbox is using the last settings that worked.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.secondaryText))
            }
            Spacer(minLength: 0)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([folder.appending(path: error.file)])
            }
        }
        .padding(12)
        .background(Metrics.flag.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Metrics.flag.opacity(0.45)))
        .accessibilityElement(children: .combine)
    }
}
