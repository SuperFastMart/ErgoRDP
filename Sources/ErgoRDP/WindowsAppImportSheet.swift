import SwiftUI
import ErgoRDPCore

/// Lists the PCs found in Windows App and imports the ones that are ticked.
struct WindowsAppImportSheet: View {
    @EnvironmentObject private var state: AppState
    let library: WindowsAppLibrary
    /// Addresses already in ErgoRDP, lower-cased.
    let known: Set<String>

    /// Positions in `library.pcs` of the PCs to import.
    @State private var chosen: Set<Int>
    /// Where they go; `nil` for a new connection file.
    @State private var destination: UUID?

    init(library: WindowsAppLibrary, known: Set<String>) {
        self.library = library
        self.known = known
        // Start with the PCs that are not here yet.
        _chosen = State(initialValue: Set(library.pcs.indices.filter {
            !known.contains(library.pcs[$0].file.address.lowercased())
        }))
    }

    private var sections: [(title: String, indexes: [Int])] {
        var order: [String] = []
        var byGroup: [String: [Int]] = [:]
        for (index, pc) in library.pcs.enumerated() {
            let title = pc.group ?? "Not in a group"
            if byGroup[title] == nil { order.append(title) }
            byGroup[title, default: []].append(index)
        }
        return order.map { ($0, byGroup[$0] ?? []) }
    }

    private func isKnown(_ index: Int) -> Bool {
        known.contains(library.pcs[index].file.address.lowercased())
    }

    private var newIndexes: Set<Int> {
        Set(library.pcs.indices.filter { !isKnown($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from Windows App").font(.headline)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(sections, id: \.title) { section in
                        Text(section.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 6)
                        ForEach(section.indexes, id: \.self) { index in
                            row(index)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            .frame(height: 300)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))

            HStack(spacing: 12) {
                Button("Select All") { chosen = Set(library.pcs.indices) }
                Button("Select New") { chosen = newIndexes }
                    .disabled(newIndexes.count == library.pcs.count)
                    .help("Tick only the PCs whose address is not in ErgoRDP yet")
                Button("Select None") { chosen = [] }
                Spacer()
                if !library.skipped.isEmpty {
                    Label(library.skipped.count == 1 ? "1 PC cannot be imported" : "\(library.skipped.count) PCs cannot be imported",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .help(library.skipped.joined(separator: "\n"))
                }
            }
            .controlSize(.small)

            Picker("Add to", selection: $destination) {
                Text("A new connection file, with its groups").tag(UUID?.none)
                if !state.serverDestinations.isEmpty {
                    Divider()
                    ForEach(state.serverDestinations) { node in
                        Text(node.path.joined(separator: " › ")).tag(UUID?.some(node.id))
                    }
                }
            }

            Text("Passwords are not copied. ErgoRDP asks for each one the first time you connect.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Choose RDP Files Instead…") {
                    state.windowsAppImport = nil
                    // Let the sheet close before the file panel opens.
                    DispatchQueue.main.async { state.chooseRDPFilesToImport() }
                }
                Spacer()
                Button("Cancel", role: .cancel) { state.windowsAppImport = nil }
                    .keyboardShortcut(.cancelAction)
                Button(chosen.count == 1 ? "Import 1 PC" : "Import \(chosen.count) PCs", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func row(_ index: Int) -> some View {
        let pc = library.pcs[index]
        let account = pc.file.userName.map { ResolvedLogon(userName: $0, domain: pc.file.domain ?? "").account }
        let address = pc.file.address + (pc.file.port.map { ":\($0)" } ?? "")
        let details = [pc.name == nil && pc.file.port == nil ? nil : address, account].compactMap { $0 }.joined(separator: " · ")
        return Toggle(isOn: Binding(
            get: { chosen.contains(index) },
            set: { isOn in
                if isOn { chosen.insert(index) } else { chosen.remove(index) }
            }
        )) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(pc.title).lineLimit(1)
                    if !details.isEmpty {
                        Text(details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if isKnown(index) {
                    Text("Already in ErgoRDP")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.checkbox)
    }

    private func submit() {
        let pcs = chosen.sorted().map { library.pcs[$0] }
        if state.importWindowsApp(pcs, into: state.node(destination)) {
            state.windowsAppImport = nil
        }
    }
}
