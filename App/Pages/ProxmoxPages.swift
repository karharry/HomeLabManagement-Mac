import SwiftUI

private func pveRow(_ title: String, _ detail: String, trailing: String = "") -> some View {
    HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.body)
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        Spacer()
        if !trailing.isEmpty { Text(trailing).font(.caption).foregroundStyle(.secondary) }
    }
}

private struct TextSheet: View {
    let title: String, text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            ScrollView { Text(text.isEmpty ? "(empty)" : text).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .padding(8).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(16).frame(width: 720, height: 460)
    }
}

// MARK: - Guests (VMs and containers)

struct ProxmoxGuestsPage: View {
    @Environment(MachineSession.self) private var session
    @State private var config: (String, String)?
    @State private var snapshotFor: PVEGuest?
    @State private var cloneFor: PVEGuest?
    @State private var migrateFor: PVEGuest?
    @State private var backupFor: PVEGuest?
    @State private var destroyFor: PVEGuest?
    @State private var message: String?

    var body: some View {
        if let p = session as? ProxmoxSession {
            Group {
                if p.guests.isEmpty {
                    ContentUnavailableView("No guests", systemImage: "display", description: Text("This cluster has no virtual machines or containers."))
                } else {
                    List(p.guests) { g in
                        HStack {
                            Circle().fill(g.isRunning ? .green : (g.status == "paused" ? .yellow : .gray)).frame(width: 9, height: 9)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(g.vmid)  \(g.name)").font(.body)
                                Text("\(g.kindLabel) on \(g.node) · \(g.summary)\(g.lock.isEmpty ? "" : " · locked: \(g.lock)")").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu {
                                if g.isRunning {
                                    Button("Shut down") { Task { await p.guestAction(g, "shutdown") } }
                                    Button("Reboot") { Task { await p.guestAction(g, "reboot") } }
                                    if g.type == "qemu" { Button("Reset") { Task { await p.guestAction(g, "reset") } } }
                                    if g.type == "qemu" { Button("Suspend") { Task { await p.guestAction(g, "suspend") } } }
                                    Button("Stop (force)", role: .destructive) { Task { await p.guestAction(g, "stop") } }
                                } else {
                                    Button("Start") { Task { await p.guestAction(g, "start") } }
                                    if g.status == "paused" { Button("Resume") { Task { await p.guestAction(g, "resume") } } }
                                }
                                Divider()
                                Button("Snapshots\u{2026}") { snapshotFor = g }
                                Button("Clone\u{2026}") { cloneFor = g }
                                if p.nodes.count > 1 { Button("Migrate\u{2026}") { migrateFor = g } }
                                Button("Back up\u{2026}") { backupFor = g }
                                Button("View config") { Task { config = (g.name, await p.guestConfig(g)) } }
                                if let url = p.consoleURL(for: g) { Button("Open console in browser") { NSWorkspace.shared.open(url) } }
                                Divider()
                                Button("Destroy\u{2026}", role: .destructive) { destroyFor = g }
                            } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).fixedSize()
                        }
                    }
                }
            }
            .navigationTitle("Guests")
            .toolbar { ToolbarItem { Button { Task { _ = await p.poll() } } label: { Label("Refresh", systemImage: "arrow.clockwise") } } }
            .sheet(item: Binding(get: { config.map { SheetText(title: $0.0, text: $0.1) } }, set: { if $0 == nil { config = nil } })) { TextSheet(title: "Config \u{2014} \($0.title)", text: $0.text) }
            .sheet(item: $snapshotFor) { SnapshotsSheet(p: p, g: $0) }
            .sheet(item: $cloneFor) { g in PromptSheet(title: "Clone \(g.name)", field: "New name", initial: "\(g.name)-clone", toggle: "Full clone", action: "Clone") { name, full in
                message = await p.cloneGuest(g, name: name, full: full) ?? "Clone started \u{2014} see Tasks." } }
            .sheet(item: $migrateFor) { g in PromptSheet(title: "Migrate \(g.name)", field: "Target node", initial: p.nodes.map { $0.pvStr("node") }.first { $0 != g.node } ?? "", toggle: g.type == "qemu" ? "Live migration" : "Restart migration", action: "Migrate") { target, online in
                message = await p.migrateGuest(g, target: target, online: online) ?? "Migration started \u{2014} see Tasks." } }
            .sheet(item: $backupFor) { g in BackupSheet(p: p, g: g) { message = $0 } }
            .sheet(item: $destroyFor) { g in PromptSheet(title: "Destroy \(g.name)?", field: "Type \(g.vmid) to confirm", initial: "", toggle: nil, action: "Destroy", requires: "\(g.vmid)") { _, _ in
                message = await p.destroyGuest(g) ?? "Destroyed \(g.name)." } }
            .alert("Proxmox", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("OK") {} } message: { Text(message ?? "") }
        } else { ProgressView() }
    }
}

private struct SheetText: Identifiable { let title: String; let text: String; var id: String { title } }

private struct PromptSheet: View {
    let title: String, field: String, initial: String, toggle: String?, action: String
    var requires: String?
    let run: (String, Bool) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var flag = true
    @State private var busy = false
    var body: some View {
        Form {
            Text(title).font(.headline)
            TextField(field, text: $text)
            if let toggle { Toggle(toggle, isOn: $flag) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(action) { busy = true; Task { await run(text, flag); dismiss() } }
                    .disabled(busy || text.isEmpty || (requires != nil && text != requires))
                    .keyboardShortcut(.defaultAction)
            }
        }.formStyle(.grouped).frame(width: 420).onAppear { text = initial }
    }
}

private struct BackupSheet: View {
    let p: ProxmoxSession, g: PVEGuest, done: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var storage = ""
    @State private var mode = "snapshot"
    @State private var compress = "zstd"
    var body: some View {
        Form {
            Text("Back up \(g.name)").font(.headline)
            Picker("Storage", selection: $storage) {
                ForEach(p.storageRows.filter { $0.pvStr("content").contains("backup") }.map { $0.pvStr("storage") }, id: \.self) { Text($0).tag($0) }
            }
            Picker("Mode", selection: $mode) { ForEach(["snapshot", "suspend", "stop"], id: \.self) { Text($0).tag($0) } }
            Picker("Compression", selection: $compress) { ForEach(["zstd", "lzo", "gzip", "0"], id: \.self) { Text($0 == "0" ? "none" : $0).tag($0) } }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Back up") { Task { done(await p.backupGuest(g, storage: storage, mode: mode, compress: compress) ?? "Backup started \u{2014} see Tasks."); dismiss() } }
                    .disabled(storage.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.formStyle(.grouped).frame(width: 420)
        .onAppear { storage = p.storageRows.first { $0.pvStr("content").contains("backup") }?.pvStr("storage") ?? "" }
    }
}

private struct SnapshotsSheet: View {
    let p: ProxmoxSession, g: PVEGuest
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [PVERow] = []
    @State private var error: String?
    @State private var name = ""
    @State private var vmstate = false
    @State private var busy = false

    private func reload() async { let r = await p.snapshots(g); rows = r.0.filter { $0.pvStr("name") != "current" }; error = r.1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Snapshots \u{2014} \(g.name)").font(.headline)
            if let error { Text(error).foregroundStyle(.red) }
            List(rows.indices, id: \.self) { i in
                let r = rows[i]
                HStack {
                    pveRow(r.pvStr("name"), r.pvStr("description"), trailing: r.pvNum("snaptime") > 0 ? Date(timeIntervalSince1970: r.pvNum("snaptime")).formatted(date: .abbreviated, time: .shortened) : "")
                    Button("Roll back") { act("rollback", r.pvStr("name")) }.disabled(busy)
                    Button("Delete", role: .destructive) { act("delete", r.pvStr("name")) }.disabled(busy)
                }
            }.frame(minHeight: 160)
            HStack {
                TextField("New snapshot name", text: $name)
                if g.type == "qemu" { Toggle("Include RAM", isOn: $vmstate) }
                Button("Create") { act("create", name) }.disabled(busy || name.isEmpty)
            }
            HStack { if busy { ProgressView().controlSize(.small) }; Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(16).frame(width: 640, height: 420).task { await reload() }
    }

    private func act(_ action: String, _ n: String) {
        busy = true
        Task {
            error = await p.snapshotAction(g, action, name: n, vmstate: vmstate)
            if action == "create" { name = "" }
            await reload(); busy = false
        }
    }
}

// MARK: - Everything else (hardware, tasks, backups, cluster, firewall, network, users)

struct ProxmoxPage: View {
    let item: NavItem
    @Environment(MachineSession.self) private var session
    @State private var sheet: SheetText?
    @State private var message: String?

    var body: some View {
        if let p = session as? ProxmoxSession {
            content(p)
                .navigationTitle(item.rawValue)
                .sheet(item: $sheet) { TextSheet(title: $0.title, text: $0.text) }
                .alert("Proxmox", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("OK") {} } message: { Text(message ?? "") }
        } else { ProgressView() }
    }

    @ViewBuilder
    private func content(_ p: ProxmoxSession) -> some View {
        switch item {
        case .hardwareInfo:
            List {
                Section("Disks") {
                    if p.disks.isEmpty { Text("No disks reported (needs Sys.Audit on the node).").foregroundStyle(.secondary) }
                    ForEach(p.disks) { d in
                        HStack {
                            pveRow("\(d.dev)  \(d.model)", "\(d.type.uppercased()) · \(Fmt.bytes(d.size)) · serial \(d.serial)",
                                   trailing: d.health + (d.wearout.map { " · \(Int($0))% life left" } ?? ""))
                            Button("SMART") { Task { sheet = SheetText(title: "SMART \u{2014} \(d.dev)", text: await p.diskSMART(d.dev)) } }
                        }
                    }
                }
                Section("PCI devices") { ForEach(Array(p.pci.enumerated()), id: \.offset) { _, r in pveRow(r.pvStr("device_name"), "\(r.pvStr("id")) · \(r.pvStr("vendor_name"))") } }
                Section("USB devices") { ForEach(Array(p.usb.enumerated()), id: \.offset) { _, r in pveRow(r.pvStr("product"), "\(r.pvStr("busnum")):\(r.pvStr("devnum")) · \(r.pvStr("manufacturer"))") } }
            }.task { await p.refreshHardware() }
        case .tasks:
            List(p.tasks) { t in
                HStack {
                    Image(systemName: t.running ? "arrow.triangle.2.circlepath" : (t.ok ? "checkmark.circle" : "xmark.octagon")).foregroundStyle(t.running ? .blue : (t.ok ? .green : .red))
                    pveRow("\(t.type) \(t.taskID)", "\(t.user) · \(Date(timeIntervalSince1970: Double(t.start)).formatted(date: .abbreviated, time: .standard))", trailing: t.running ? "running" : t.status)
                    Button("Log") { Task { sheet = SheetText(title: "Task \(t.type) \(t.taskID)", text: await p.taskLog(t.upid)) } }
                    if t.running { Button("Stop", role: .destructive) { Task { await p.stopTask(t.upid) } } }
                }
            }.task { await every(5) { await p.refreshTasks() } }
        case .backups:
            List {
                Section("Backup jobs") {
                    if p.backupJobs.isEmpty { Text("No scheduled backup jobs.").foregroundStyle(.secondary) }
                    ForEach(Array(p.backupJobs.enumerated()), id: \.offset) { _, j in
                        pveRow(j.pvStr("id"), "\(j.pvStr("schedule")) · storage \(j.pvStr("storage")) · \(j.pvStr("all") == "1" ? "all guests" : "vmid \(j.pvStr("vmid"))")", trailing: j.pvNum("enabled") == 0 && j["enabled"] != nil ? "disabled" : "enabled")
                    }
                }
                Section("Stored content") {
                    if let e = p.contentError { Text(e).foregroundStyle(.red) }
                    ForEach(Array(p.content.enumerated()), id: \.offset) { _, v in
                        HStack {
                            pveRow(v.pvStr("volid"), "\(v.pvStr("content")) · \(Fmt.bytes(v.pvNum("size")))", trailing: v.pvNum("ctime") > 0 ? Date(timeIntervalSince1970: v.pvNum("ctime")).formatted(date: .abbreviated, time: .shortened) : "")
                            if v.pvStr("content") == "backup", v.pvNum("vmid") > 0 {
                                Button("Restore") { Task { message = await p.restoreBackup(volid: v.pvStr("volid"), vmid: Int(v.pvNum("vmid")), type: v.pvStr("volid").contains("lxc") ? "lxc" : "qemu", storage: "") ?? "Restore started \u{2014} see Tasks." } }
                            }
                            Button("Delete", role: .destructive) { Task { message = await p.deleteVolume(v.pvStr("volid"), storage: v.pvStr("storage")); await p.refreshContent() } }
                        }
                    }
                }
            }.task { await p.refreshContent() }
        case .cluster:
            List {
                Section("Cluster") {
                    ForEach(Array(p.clusterStatus.enumerated()), id: \.offset) { _, r in
                        pveRow(r.pvStr("name"), "\(r.pvStr("type")) · \(r.pvStr("ip"))", trailing: r.pvStr("type") == "cluster" ? (r.pvNum("quorate") != 0 ? "quorate" : "NO QUORUM") : (r.pvNum("online") != 0 ? "online" : "offline"))
                    }
                }
                Section("Nodes") {
                    ForEach(Array(p.nodes.enumerated()), id: \.offset) { _, n in
                        pveRow(n.pvStr("node"), "CPU \(Int(n.pvNum("cpu") * 100))% · RAM \(Fmt.bytes(n.pvNum("mem"))) / \(Fmt.bytes(n.pvNum("maxmem")))", trailing: n.pvStr("status"))
                    }
                }
                if !p.haResources.isEmpty { Section("High availability") { ForEach(Array(p.haResources.enumerated()), id: \.offset) { _, r in pveRow(r.pvStr("sid"), "group \(r.pvStr("group"))", trailing: r.pvStr("state")) } } }
                if !p.pools.isEmpty { Section("Pools") { ForEach(Array(p.pools.enumerated()), id: \.offset) { _, r in pveRow(r.pvStr("pool"), "") } } }
                if let c = p.cephStatus { Section("Ceph") { Text("\(c)").font(.caption.monospaced()).textSelection(.enabled) } }
            }.task { await p.refreshCluster() }
        case .firewall:
            List {
                Section("Datacenter options") {
                    if p.fwOptions.isEmpty { Text("Firewall options not available.").foregroundStyle(.secondary) }
                    ForEach(p.fwOptions.keys.sorted(), id: \.self) { StatRow(label: $0, value: p.fwOptions.pvStr($0)) }
                }
                Section("Rules") {
                    if p.fwRules.isEmpty { Text("No firewall rules.").foregroundStyle(.secondary) }
                    ForEach(Array(p.fwRules.enumerated()), id: \.offset) { _, r in
                        pveRow("\(r.pvStr("type").uppercased()) \(r.pvStr("action")) \(r.pvStr("proto")) \(r.pvStr("source")) \u{2192} \(r.pvStr("dest")) \(r.pvStr("dport"))",
                               r.pvStr("comment"), trailing: r.pvStr("scope") + (r.pvNum("enable") == 0 ? " · disabled" : ""))
                    }
                }
            }.task { await p.refreshFirewall() }
        case .network:
            List(Array(p.networks.enumerated()), id: \.offset) { _, r in
                pveRow(r.pvStr("iface"), [r.pvStr("type"), r.pvStr("cidr").isEmpty ? r.pvStr("address") : r.pvStr("cidr"), r.pvStr("gateway").isEmpty ? "" : "gw \(r.pvStr("gateway"))", r.pvStr("bridge_ports").isEmpty ? "" : "ports \(r.pvStr("bridge_ports"))"].filter { !$0.isEmpty }.joined(separator: " · "),
                       trailing: r.pvNum("active") != 0 ? "active" : "inactive")
            }.task { await p.refreshNetwork() }
        case .users:
            List {
                Section("Users") { ForEach(Array(p.pveUsers.enumerated()), id: \.offset) { _, u in pveRow(u.pvStr("userid"), "\(u.pvStr("firstname")) \(u.pvStr("lastname")) \(u.pvStr("email"))".trimmingCharacters(in: .whitespaces), trailing: u.pvNum("enable") == 0 && u["enable"] != nil ? "disabled" : "") } }
                Section("Groups") { ForEach(Array(p.pveGroups.enumerated()), id: \.offset) { _, g in pveRow(g.pvStr("groupid"), g.pvStr("comment")) } }
                Section("Roles") { ForEach(Array(p.pveRoles.enumerated()), id: \.offset) { _, r in pveRow(r.pvStr("roleid"), r.pvStr("privs")) } }
            }.task { await p.refreshAccess() }
        default:
            ContentUnavailableView("Not available", systemImage: "questionmark.circle")
        }
    }
}
