import SwiftUI

/// Settings for letting AI tools free disk space: which tools have Hemdiff, where they may
/// delete build output, and how old it must be.
struct AIToolsSettings: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var access = AgentAccessModel()
    @State private var isChoosingFolder = false

    var body: some View {
        Form {
            Section {
                if access.helper == nil {
                    Text("This build of Hemdiff has no command line tool inside, so it cannot be added to AI tools.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(AITool.allCases) { tool in toolRow(tool) }
                }
            } header: {
                Text("Add Hemdiff to")
            } footer: {
                Text("An AI tool with Hemdiff can check the disk space, see how much build output can be deleted, and delete it by age. It does this when a build runs out of disk space. It cannot change the settings below.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Only what was last written to more than", selection: Binding(
                    get: { access.minimumAge },
                    set: { age in Task { await access.setMinimumAge(age) } }
                )) {
                    ForEach(ages, id: \.self) { Text("\(AgeText.long($0)) ago").tag($0) }
                }
                if access.folders.isEmpty {
                    Text("No folder yet. Without one, an AI tool finds nothing to delete.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(access.folders) { folder in folderRow(folder) }
                Button("Add Folder…") { isChoosingFolder = true }
            } header: {
                Text("What AI tools may delete")
            } footer: {
                Text("A build writes to its folder while it runs. With half an hour or more, an AI tool cannot delete what another one is building right now.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let error = access.errorMessage {
                Section {
                    Text(error).font(.callout).foregroundStyle(DiskSiftTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .task { await access.refresh() }
        .fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { Task { await access.addFolder(url) } }
        }
        .onAppear { access.suggestFolders = { model.agentFolders } }
    }

    /// The ages on offer, plus the one in the settings when the command line set another.
    private var ages: [TimeInterval] {
        (AgentAccessModel.ages + [access.minimumAge]).reduce(into: []) { result, age in
            if !result.contains(age) { result.append(age) }
        }.sorted()
    }

    private func toolRow(_ tool: AITool) -> some View {
        let state = access.tools[tool] ?? .notInstalled
        return Toggle(isOn: Binding(
            get: { state.isAdded },
            set: { added in Task { await access.set(tool, added: added) } }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.title)
                Text(detail(tool, state)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(state == .notInstalled || access.working.contains(tool))
    }

    private func detail(_ tool: AITool, _ state: AIToolState) -> String {
        if access.working.contains(tool) { return "Working…" }
        switch state {
        case .notInstalled: return "Not on this Mac"
        case .notAdded: return "Not added"
        case .added: return "Added. \(tool.afterAdding)"
        case .addedWithOtherPath(let path):
            return "Added, but it starts another copy: \(path). Switch it off and on to use this app."
        }
    }

    private func folderRow(_ folder: AgentRoot) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { !folder.grantedKinds.isEmpty },
                set: { mayDelete in Task { await access.set(folder, mayDelete: mayDelete) } }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(URL(fileURLWithPath: folder.path).lastPathComponent)
                    Text(folder.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Text(permission(folder)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button {
                Task { await access.removeFolder(folder) }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove this folder. AI tools no longer see it.")
        }
    }

    private func permission(_ folder: AgentRoot) -> String {
        if folder.grantedKinds.isEmpty { return "AI tools see the build output here and cannot delete it" }
        if folder.grantedKinds == AgentAccessModel.deletableKinds { return "AI tools may delete build output here" }
        return "AI tools may delete \(folder.grantedKinds.count) kinds of build output here"
    }
}
