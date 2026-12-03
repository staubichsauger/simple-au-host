import SwiftUI

struct RackPluginSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let emptyTitle: String
    let currentPluginID: String?
    let plugins: [AudioUnitPluginInfo]
    let onSelect: (String?) -> Void

    @State private var searchText = ""

    private var filteredPlugins: [AudioUnitPluginInfo] {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return plugins }

        return plugins.filter { plugin in
            plugin.name.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(StudioTheme.mutedText)
                TextField("Search \(plugins.count) plugins", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .onSubmit {
                        if let first = filteredPlugins.first {
                            onSelect(first.id)
                            dismiss()
                        }
                    }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)

            Hairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    pluginChoiceRow(title: emptyTitle, isSelected: currentPluginID == nil, isPlaceholder: true) {
                        onSelect(nil)
                        dismiss()
                    }

                    ForEach(filteredPlugins) { plugin in
                        pluginChoiceRow(title: plugin.name, isSelected: currentPluginID == plugin.id) {
                            onSelect(plugin.id)
                            dismiss()
                        }
                    }

                    if filteredPlugins.isEmpty {
                        Text("No matches")
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.mutedText)
                            .padding(10)
                    }
                }
                .padding(6)
            }

            Hairline()

            HStack {
                Text(filteredPlugins.count == 1 ? "1 plugin" : "\(filteredPlugins.count) plugins")
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.mutedText)
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(StudioSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
        }
        .frame(minWidth: 460, minHeight: 480)
        .background(StudioTheme.surface)
    }

    private func pluginChoiceRow(
        title: String,
        isSelected: Bool,
        isPlaceholder: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isPlaceholder ? StudioTheme.mutedText : StudioTheme.strongText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioTheme.accent)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
        }
        .buttonStyle(StudioRowButtonStyle(isSelected: isSelected))
    }
}
