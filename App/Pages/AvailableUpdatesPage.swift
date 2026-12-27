import SwiftUI

/// Cross-machine view of pending updates: every session kind's update list, grouped into OS / package / software.
enum UpdateCategory: String, CaseIterable, Identifiable {
    case os = "OS updates", packages = "Package updates", software = "Software updates"
    var id: String { rawValue }
}

extension UpdateItem {
    var category: UpdateCategory {
        let src = source.trimmingCharacters(in: .whitespaces).lowercased()
        let n = name.lowercased()
        // An explicit source wins over name hints ("Windows Terminal" via winget).
        if ["flatpak", "winget", "homebrew cask", "app store", "snap", "software"].contains(src) { return .software }
        if ["os", "macos", "rpm-ostree", "windows update", "firmware", "truenas"].contains(src)
            || (src.isEmpty && ["os image", "macos ", "truenas ", "opnsense firmware", "windows ", "cumulative update", "proxmox ve "].contains { n.hasPrefix($0) })
            || n.contains("os image") { return .os }
        return .packages
    }
}

private struct UpdateOutput: Identifiable { let id = UUID(); let title: String; let text: String }

private enum UpdateRequest: Identifiable {
    case one(UUID), all
    var id: String { switch self { case .one(let i): i.uuidString; case .all: "all" } }
}

/// `machineID` nil = every machine; otherwise just that one.
struct AvailableUpdatesPage: View {
    @Environment(AppModel.self) private var model
    let machineID: UUID?
    @State private var busy: Set<UUID> = []
    @State private var request: UpdateRequest?
    @State private var restart: UUID?
    @State private var output: UpdateOutput?
    @State private var expanded: [String: Bool] = [:]

    private var sessions: [MachineSession] {
        machineID == nil ? model.orderedSessions : model.orderedSessions.filter { $0.id == machineID }
    }
    private func hosting(_ s: MachineSession) -> (any UpdateHosting)? { s as? any UpdateHosting }
    private func pending(_ s: MachineSession) -> Int { hosting(s)?.updates.count ?? 0 }
    private func installable(_ s: MachineSession) -> Int { hosting(s)?.installableUpdateCount ?? 0 }

    var body: some View {
        let total = sessions.reduce(0) { $0 + pending($1) }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(machineID != nil && sessions.count == 1 ? "Available Updates \u{2014} \(sessions[0].displayName)" : "Available Updates").font(.title2.bold())
                        Text(summary(total)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check for updates") { for s in sessions where s.isOnline { model.checkUpdates(s) } }
                        .disabled(sessions.contains { model.checkingUpdates.contains($0.id) })
                    if machineID == nil {
                        Button("Update all machines\u{2026}") { request = .all }
                            .disabled(!sessions.contains { installable($0) > 0 && !busy.contains($0.id) })
                    }
                }
                if sessions.isEmpty { Text("No machines yet.").foregroundStyle(.secondary) }
                ForEach(sessions) { card($0) }
            }.padding(20)
        }
        .navigationTitle("Available Updates")
        .task {
            // First visit: make sure every shown machine has been checked at least once.
            for s in sessions where s.isOnline && !(hosting(s)?.updatesChecked ?? true) { model.checkUpdates(s) }
        }
        .alert(request.map { requestTitle($0) } ?? "", isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }), presenting: request) { r in
            Button("Update") { run(r) }
            Button("Cancel", role: .cancel) {}
        } message: { r in Text(requestMessage(r)) }
        .alert("Restart \(restart.flatMap { model.sessions[$0]?.displayName } ?? "machine")?", isPresented: Binding(get: { restart != nil }, set: { if !$0 { restart = nil } })) {
            Button("Restart", role: .destructive) { if let id = restart { Task { await model.sessions[id]?.reboot() } } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("It will restart now. Anything running on it will be interrupted.") }
        .sheet(item: $output) { o in
            VStack(alignment: .leading) {
                Text(o.title).font(.headline)
                ScrollView { Text(o.text).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .padding(8).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                HStack { Spacer(); Button("Close") { output = nil }.keyboardShortcut(.defaultAction) }
            }.padding(16).frame(width: 720, height: 480)
        }
    }

    private func summary(_ total: Int) -> String {
        let withUpdates = sessions.filter { pending($0) > 0 }.count
        if machineID != nil { return total > 0 ? "\(total) pending update(s)" : "Nothing pending" }
        return total > 0 ? "\(total) pending update(s) on \(withUpdates) of \(sessions.count) machine(s)" : "Everything is up to date across \(sessions.count) machine(s)"
    }

    @ViewBuilder
    private func card(_ s: MachineSession) -> some View {
        let h = hosting(s)
        let n = pending(s)
        let checking = model.checkingUpdates.contains(s.id)
        Card(title: "") {
            HStack {
                Text(s.displayName).font(.headline)
                Text(s.kind.label).foregroundStyle(.secondary)
                if n > 0 { Text("\(n)").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2).background(.orange, in: Capsule()).foregroundStyle(.black) }
                Spacer()
                if h != nil {
                    Button(checking ? "Checking\u{2026}" : "Check") { model.checkUpdates(s) }.disabled(checking || !s.isOnline)
                    if installable(s) > 0 {
                        Button(busy.contains(s.id) ? "Updating\u{2026}" : "Update") { request = .one(s.id) }.disabled(busy.contains(s.id))
                    }
                }
            }
            if let h {
                if case .failed(let m) = s.state {
                    Text("Offline \u{2014} \(m)\(h.updatesChecked ? "  (showing the last known list)" : "")").font(.callout).foregroundStyle(.red)
                } else if !h.updatesChecked {
                    Text(checking ? "Checking\u{2026}" : "Not checked yet.").foregroundStyle(.secondary)
                } else if n == 0 {
                    Label("Up to date", systemImage: "checkmark.circle").foregroundStyle(.green)
                }
                if h.rebootRequired {
                    HStack {
                        Label("A restart is needed to finish the updates.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Spacer()
                        Button("Restart\u{2026}") { restart = s.id }
                    }
                }
                if let e = h.updatesError { Text(e).font(.callout).foregroundStyle(.orange) }
                ForEach(UpdateCategory.allCases) { cat in
                    let items = h.updates.filter { $0.category == cat }.sorted { ($0.isSecurity ? 0 : 1, $0.name.lowercased()) < ($1.isSecurity ? 0 : 1, $1.name.lowercased()) }
                    if !items.isEmpty { category(s, cat, items) }
                }
                if n > 0, installable(s) < n { Text(installHint(s)).font(.caption).foregroundStyle(.secondary) }
            } else {
                Text("This machine type doesn't report updates.").foregroundStyle(.secondary)
            }
        }
    }

    private func category(_ s: MachineSession, _ cat: UpdateCategory, _ items: [UpdateItem]) -> some View {
        let key = "\(s.id)|\(cat.rawValue)"
        let sec = items.filter(\.isSecurity).count
        return DisclosureGroup(isExpanded: Binding(get: { expanded[key] ?? (items.count <= 8) }, set: { expanded[key] = $0 })) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(items) { u in
                    HStack(spacing: 6) {
                        Text("\u{2022}  \(u.name)")
                        if !u.newVersion.isEmpty { Text(u.newVersion).foregroundStyle(.secondary) }
                        if u.isSecurity { Text("security").font(.caption2).foregroundStyle(.red) }
                    }.font(.callout).textSelection(.enabled)
                }
            }.padding(.leading, 6)
        } label: {
            Text("\(cat.rawValue) (\(items.count))" + (sec > 0 ? " \u{2014} \(sec) security" : "")).font(.callout.weight(.semibold)).foregroundStyle(SidebarColors.group)
        }
    }

    private func installHint(_ s: MachineSession) -> String {
        s.kind == .proxmox ? "Enable SSH for this machine (Edit) to install updates from here, or use the Proxmox web UI."
            : "Installing updates from here isn't available for this machine."
    }

    private func requestTitle(_ r: UpdateRequest) -> String {
        switch r { case .one(let id): "Update \(model.sessions[id]?.displayName ?? "machine")?"; case .all: "Update all machines?" }
    }

    private func requestMessage(_ r: UpdateRequest) -> String {
        switch r {
        case .one(let id):
            guard let s = model.sessions[id] else { return "" }
            return "Install \(installable(s)) pending update(s) on \(s.displayName) now?\n\n\(hosting(s)?.updateWarning() ?? "")"
        case .all:
            let targets = sessions.filter { installable($0) > 0 && !busy.contains($0.id) }
            let names = targets.map { "  \u{2022} \($0.displayName) (\(installable($0)))" }.joined(separator: "\n")
            let warns = targets.compactMap { s in hosting(s).map { "  \(s.displayName): \($0.updateWarning())" } }.joined(separator: "\n")
            let skipped = sessions.filter { pending($0) > installable($0) }.map(\.displayName)
            return "Install pending updates on:\n\(names)\n\nHeads-up:\n\(warns)" + (skipped.isEmpty ? "" : "\n\nNot included (nothing installable from here): \(skipped.joined(separator: ", ")).")
        }
    }

    private func run(_ r: UpdateRequest) {
        switch r {
        case .one(let id):
            guard let s = model.sessions[id] else { return }
            Task { let out = await install(s); output = UpdateOutput(title: "Update \u{2014} \(s.displayName)", text: out) }
        case .all:
            let targets = sessions.filter { installable($0) > 0 && !busy.contains($0.id) }
            Task {
                var results: [(String, String)] = []
                await withTaskGroup(of: (String, String).self) { group in
                    for s in targets { group.addTask { @MainActor in (s.displayName, await install(s)) } }
                    for await r in group { results.append(r) }
                }
                output = UpdateOutput(title: "Update results", text: results.map { "===== \($0.0) =====\n\($0.1)" }.joined(separator: "\n\n"))
            }
        }
    }

    private func install(_ s: MachineSession) async -> String {
        guard let h = hosting(s) else { return "" }
        busy.insert(s.id)
        defer { busy.remove(s.id) }
        let out = await h.upgradeAll()
        return out.isEmpty ? "Done." : out
    }
}
