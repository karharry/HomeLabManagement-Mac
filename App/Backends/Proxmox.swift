import Foundation

typealias PVERow = [String: Any]

struct ProxmoxError: LocalizedError {
    var errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

private func pveNum(_ v: Any?) -> Double {
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s) ?? 0 }
    return 0
}

extension Dictionary where Key == String, Value == Any {
    func pvStr(_ k: String) -> String {
        if let s = self[k] as? String { return s }
        if let n = self[k] as? NSNumber { return n.stringValue }
        return ""
    }
    func pvNum(_ k: String) -> Double { pveNum(self[k]) }
}

/// REST client for the Proxmox VE API (https://host:8006/api2/json).
/// Two auth modes, picked from the user field: an API token (`root@pam!mytoken` + the token's secret, sent as
/// `Authorization: PVEAPIToken=…`) or user@realm + password (ticket cookie + CSRF token on writes; tickets last
/// 2 hours, so a 401 triggers one transparent re-login). Self-signed certificates are pinned on first use.
actor ProxmoxClient {
    private let base: String
    private let host: String, port: Int, pinned: Bool
    private let user: String, secret: String
    private let isToken: Bool
    private let session: URLSession
    private var ticket: String?, csrf: String?, ticketTime = Date.distantPast

    init(host: String, port: Int, user: String, secret: String, useTLS: Bool, allowSelfSigned: Bool) {
        self.host = host; self.port = port; pinned = useTLS && allowSelfSigned
        base = "\(useTLS ? "https" : "http")://\(host):\(port)/api2/json"
        self.user = user.trimmingCharacters(in: .whitespaces); self.secret = secret
        isToken = user.contains("!")
        session = URLSession(configuration: .ephemeral, delegate: TrustDelegate(allowSelfSigned: allowSelfSigned), delegateQueue: nil)
    }

    private static func form(_ p: [String: Any]) -> Data {
        var cs = CharacterSet.urlQueryAllowed; cs.remove(charactersIn: "&+=;")
        return Data(p.compactMap { k, v in
            "\(k)=\("\(v)".addingPercentEncoding(withAllowedCharacters: cs) ?? "")"
        }.joined(separator: "&").utf8)
    }

    private func login() async throws {
        guard let url = URL(string: "\(base)/access/ticket") else { throw ProxmoxError("Bad Proxmox address.") }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.form(["username": user, "password": secret])
        let (data, resp) = try await fetch(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw ProxmoxError("Authentication failed: check the user, realm (e.g. root@pam) and password.") }
        if code >= 400 { throw ProxmoxError("Login returned HTTP \(code).") }
        let d = ((try? JSONSerialization.jsonObject(with: data)) as? PVERow)?["data"] as? PVERow ?? [:]
        guard let t = d["ticket"] as? String, !t.isEmpty else {
            throw ProxmoxError("Login succeeded but Proxmox returned no ticket (two-factor auth isn't supported here — use an API token instead).")
        }
        ticket = t; csrf = d["CSRFPreventionToken"] as? String; ticketTime = .now
    }

    private func fetch(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await session.data(for: req) }
        catch {
            if pinned, let m = TLSPin.mismatchMessage(host: host, port: port) { throw ProxmoxError(m) }
            throw ProxmoxError("Couldn't reach \(host):\(port): \(error.localizedDescription)")
        }
    }

    /// Returns the `data` member of the response.
    func request(_ method: String, _ path: String, _ params: [String: Any] = [:]) async throws -> Any? {
        let write = method != "GET"
        for attempt in 0..<2 {
            var comps = URLComponents(string: "\(base)/\(path)")
            if !write, !params.isEmpty { comps?.queryItems = params.map { URLQueryItem(name: $0.key, value: "\($0.value)") } }
            guard let url = comps?.url else { throw ProxmoxError("Bad Proxmox address.") }
            var req = URLRequest(url: url, timeoutInterval: 25)
            req.httpMethod = method
            if isToken {
                req.setValue("PVEAPIToken=\(user)=\(secret)", forHTTPHeaderField: "Authorization")
            } else {
                if ticket == nil || Date().timeIntervalSince(ticketTime) > 100 * 60 { try await login() }
                req.setValue("PVEAuthCookie=\(ticket!.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")", forHTTPHeaderField: "Cookie")
                if write, let csrf { req.setValue(csrf, forHTTPHeaderField: "CSRFPreventionToken") }
            }
            if write {
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.httpBody = Self.form(params)
            }
            let (data, resp) = try await fetch(req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401, !isToken, attempt == 0 { ticket = nil; continue }
            if code == 401 { throw ProxmoxError("Authentication failed: check the API token or password.") }
            if code == 403 {
                throw ProxmoxError("Permission denied for \(method) \(path) — give the user/token a role with the needed privileges (e.g. PVEAdmin) on / and uncheck “Privilege Separation” on the token.")
            }
            if code >= 400 {
                let j = (try? JSONSerialization.jsonObject(with: data)) as? PVERow
                let detail = (j?["errors"]).map { " — \($0)" } ?? (j?["message"] as? String).map { " — \($0)" } ?? ""
                throw ProxmoxError("Proxmox returned HTTP \(code) for \(path)\(detail)")
            }
            return ((try? JSONSerialization.jsonObject(with: data)) as? PVERow)?["data"]
        }
        throw ProxmoxError("Authentication failed.")
    }

    func get(_ path: String, _ params: [String: Any] = [:]) async throws -> Any? { try await request("GET", path, params) }
    func post(_ path: String, _ params: [String: Any] = [:]) async throws -> Any? { try await request("POST", path, params) }
    func delete(_ path: String, _ params: [String: Any] = [:]) async throws -> Any? { try await request("DELETE", path, params) }

    /// Polls a UPID until it stops. Returns (ok, exitstatus).
    func waitTask(node: String, upid: String, timeout: Double = 60) async throws -> (Bool, String) {
        let end = Date().addingTimeInterval(timeout)
        let enc = upid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? upid
        while Date() < end {
            let st = (try await get("nodes/\(node)/tasks/\(enc)/status")) as? PVERow ?? [:]
            if st.pvStr("status") == "stopped" {
                let ex = st.pvStr("exitstatus")
                return (ex.uppercased().hasPrefix("OK"), ex)
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
        return (true, "still running")
    }
}

struct PVEGuest: Identifiable, Hashable {
    var vmid: Int, name: String, type: String, node: String, status: String
    var cpu = 0.0, maxcpu = 0, mem = 0.0, maxmem = 0.0, disk = 0.0, maxdisk = 0.0, netin = 0.0, netout = 0.0, uptime = 0
    var template = false, tags = "", pool = "", lock = ""
    var id: String { "\(type)/\(vmid)" }
    var isRunning: Bool { status == "running" }
    var kindLabel: String { type == "qemu" ? "VM" : "CT" }

    var summary: String {
        var bits = [status, "\(maxcpu) vCPU", "CPU \(isRunning ? "\(Int(cpu * 100))%" : "–")",
                    "RAM \(isRunning ? "\(Fmt.bytes(mem)) / " : "")\(Fmt.bytes(maxmem))"]
        if maxdisk > 0 { bits.append("disk \(Fmt.bytes(maxdisk))") }
        if isRunning, uptime > 0 { bits.append("up \(Fmt.uptime(Double(uptime)))") }
        if !tags.isEmpty { bits.append("tags: \(tags)") }
        return bits.joined(separator: " · ")
    }
}

struct PVETask: Identifiable, Hashable {
    var upid: String, type: String, taskID: String, user: String, node: String
    var start: Int, end: Int, status: String
    var id: String { upid }
    var running: Bool { end == 0 }
    var ok: Bool { status.uppercased().hasPrefix("OK") || status.isEmpty }
}

struct PVEDisk: Identifiable, Hashable {
    var dev: String, model: String, serial: String, size: Double, type: String, health: String, wearout: Double?
    var id: String { dev }
}

enum ProxmoxParse {
    static func resources(_ rows: [PVERow]) -> (guests: [PVEGuest], pools: [PVERow]) {
        var guests: [PVEGuest] = [], pools: [PVERow] = []
        for r in rows {
            switch r.pvStr("type") {
            case "qemu", "lxc":
                let t = r.pvStr("type"), vmid = Int(r.pvNum("vmid"))
                guests.append(PVEGuest(vmid: vmid, name: r.pvStr("name").isEmpty ? "\(t)-\(vmid)" : r.pvStr("name"), type: t, node: r.pvStr("node"),
                                       status: r.pvStr("status").isEmpty ? "unknown" : r.pvStr("status"), cpu: r.pvNum("cpu"), maxcpu: Int(r.pvNum("maxcpu")),
                                       mem: r.pvNum("mem"), maxmem: r.pvNum("maxmem"), disk: r.pvNum("disk"), maxdisk: r.pvNum("maxdisk"),
                                       netin: r.pvNum("netin"), netout: r.pvNum("netout"), uptime: Int(r.pvNum("uptime")),
                                       template: r.pvNum("template") != 0, tags: r.pvStr("tags"), pool: r.pvStr("pool"), lock: r.pvStr("lock")))
            case "pool": pools.append(r)
            default: break
            }
        }
        return (guests.sorted { $0.vmid < $1.vmid }, pools)
    }

    static func storageItems(_ rows: [PVERow]) -> [StorageItem] {
        rows.map { r in
            let name = r.pvStr("storage")
            let active = r["active"] == nil ? true : r.pvNum("active") != 0
            let sub = [r.pvStr("type"), r.pvStr("content"), r.pvNum("shared") != 0 ? "shared" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
            return StorageItem(id: "pve-\(name)", title: name, subtitle: sub, size: Int64(r.pvNum("total")), used: Int64(r.pvNum("used")),
                               healthy: active && (r["enabled"] == nil || r.pvNum("enabled") != 0), statusText: active ? "ok" : "inactive")
        }
    }

    static func tasks(_ rows: [PVERow]) -> [PVETask] {
        rows.map { r in
            PVETask(upid: r.pvStr("upid"), type: r.pvStr("type"), taskID: r.pvStr("id"), user: r.pvStr("user"), node: r.pvStr("node"),
                    start: Int(r.pvNum("starttime")), end: Int(r.pvNum("endtime")), status: r.pvStr("status"))
        }.sorted { $0.start > $1.start }
    }

    /// Interactive console sessions log a "failed" task whenever a console tab is closed, which says nothing about health.
    static let consoleTasks: Set<String> = ["vncproxy", "vncshell", "termproxy", "spiceproxy", "spiceshell"]

    /// Failed tasks since `cutoff` whose type (per guest id) hasn't succeeded since: a later successful run clears it.
    static func failingTasks(_ tasks: [PVETask], cutoff: Date) -> [PVETask] {
        var latest: [String: PVETask] = [:]
        for t in tasks.sorted(by: { $0.start < $1.start }) where !t.running && !consoleTasks.contains(t.type) { latest["\(t.type)|\(t.taskID)"] = t }
        return latest.values.filter { !$0.ok && Double($0.end) > cutoff.timeIntervalSince1970 }
    }

    /// Latest rrddata point that has a value for the key (the series ends with empty future slots).
    static func lastRRD(_ pts: [PVERow], _ key: String) -> Double? {
        for p in pts.reversed() { if let v = p[key], !(v is NSNull) { return pveNum(v) } }
        return nil
    }

    static func disks(_ rows: [PVERow]) -> [PVEDisk] {
        rows.map { d in
            PVEDisk(dev: d.pvStr("devpath"), model: d.pvStr("model"), serial: d.pvStr("serial"), size: d.pvNum("size"), type: d.pvStr("type"),
                    health: d.pvStr("health").isEmpty ? "UNKNOWN" : d.pvStr("health"), wearout: d["wearout"] is NSNumber ? d.pvNum("wearout") : nil)
        }.sorted { $0.dev < $1.dev }
    }

    static func smart(_ d: PVERow) -> String {
        var lines = ["Health: \(d.pvStr("health").isEmpty ? "UNKNOWN" : d.pvStr("health"))"]
        if d.pvStr("type") == "text" { lines.append(d.pvStr("text")) }
        for a in (d["attributes"] as? [PVERow]) ?? [] {
            lines.append("\(a.pvStr("id").padding(toLength: 4, withPad: " ", startingAt: 0))  \(a.pvStr("name").padding(toLength: 32, withPad: " ", startingAt: 0)) value=\(a.pvStr("value")) worst=\(a.pvStr("worst")) thresh=\(a.pvStr("threshold")) raw=\(a.pvStr("raw"))")
        }
        return lines.joined(separator: "\n")
    }

    static func apt(_ rows: [PVERow]) -> [UpdateItem] {
        rows.map { r in
            let origin = r.pvStr("Origin")
            return UpdateItem(id: r.pvStr("Package"), name: r.pvStr("Package"), newVersion: r.pvStr("Version"),
                              isSecurity: origin.localizedCaseInsensitiveContains("security") || r.pvStr("Section").localizedCaseInsensitiveContains("security"),
                              source: origin.isEmpty ? "Proxmox/Debian" : origin)
        }
    }
}

/// Manages a Proxmox VE node (or a whole cluster through any one node) over its REST API. Optional SSH (the same
/// fields TrueNAS uses) adds what the API can't: the console, `apt dist-upgrade`, and hwmon sensors.
@MainActor @Observable
final class ProxmoxSession: MachineSession, ConsoleHosting, LogHosting, UpdateHosting, SensorHosting {
    private var cachedClient: ProxmoxClient?
    private let runner = SSHRunner()
    private var pollCount = 0
    private var lastSlow = Date.distantPast

    var node = ""
    var pveVersion = ""
    var nodes: [PVERow] = []
    var pools: [PVERow] = []
    var storageRows: [PVERow] = []
    var nodeStatus: PVERow = [:]
    var clusterStatus: [PVERow] = []
    var guests: [PVEGuest] = []
    var quorate: Bool?
    var tasks: [PVETask] = []
    var disks: [PVEDisk] = []
    var pci: [PVERow] = []
    var usb: [PVERow] = []
    var networks: [PVERow] = []
    var content: [PVERow] = []
    var backupJobs: [PVERow] = []
    var haResources: [PVERow] = []
    var contentError: String?
    var cephStatus: PVERow?
    var fwOptions: PVERow = [:]
    var fwRules: [PVERow] = []
    var pveUsers: [PVERow] = []
    var pveGroups: [PVERow] = []
    var pveRoles: [PVERow] = []
    var updates: [UpdateItem] = []
    var updatesChecked = false
    var updatesError: String?
    var rebootRequired = false
    var logLines: [String] = []
    var sensors: [HWSensor] = []
    var hwError: String?

    var installableUpdateCount: Int { machine.sshEnabled ? updates.count : 0 }
    var consoleIsAvailable: Bool { machine.sshEnabled }
    var consoleUnavailableReason: String { "The console runs commands over SSH. Enable SSH for this machine in its Edit sheet (or use the Proxmox web console via Open Web UI)." }

    func updateWarning() -> String {
        "Running guests keep running, but a new kernel/QEMU needs the node rebooted to take effect (plan around your VMs)."
    }

    override var navItems: [NavItem] {
        var items = Set(machine.kind.navItems)
        if machine.sshEnabled { items.formUnion([.sensors, .console]) }
        return sortNavItems(items)
    }

    private var client: ProxmoxClient {
        if let c = cachedClient { return c }
        let c = ProxmoxClient(host: machine.host, port: machine.port, user: machine.user, secret: MachineStore.secret(for: machine.id),
                              useTLS: machine.useTLS, allowSelfSigned: machine.allowSelfSigned)
        cachedClient = c
        return c
    }

    private var ssh: SSHSettings {
        SSHSettings(host: machine.host, port: machine.sshPort, user: machine.sshUser.isEmpty ? "root" : machine.sshUser,
                    password: MachineStore.sshPassword(for: machine.id), useSudo: machine.sshSudo)
    }

    override func closeBackend() async { cachedClient = nil; await runner.close() }

    /// GET that may legitimately fail (feature not installed / no privilege): returns the default.
    private func optional<T>(_ path: String, _ params: [String: Any] = [:], as _: T.Type = T.self, default def: T) async -> T {
        ((try? await client.get(path, params)) as? T) ?? def
    }

    private func n(_ suffix: String) -> String { "nodes/\(node)/\(suffix)" }

    // MARK: Polling

    override func poll() async -> Bool {
        if state != .connected { state = .connecting }
        let c = client
        let nodesAny: [PVERow]
        do {
            let v = try await c.get("version") as? PVERow ?? [:]
            pveVersion = v.pvStr("version")
            nodesAny = try await c.get("nodes") as? [PVERow] ?? []
        } catch { cachedClient = nil; state = .failed(error.localizedDescription); return false }
        nodes = nodesAny
        clusterStatus = await optional("cluster/status", default: [PVERow]())
        quorate = clusterStatus.first { $0.pvStr("type") == "cluster" }.map { $0.pvNum("quorate") != 0 }
        let names = nodes.map { $0.pvStr("node") }
        if node.isEmpty || !names.contains(node) {
            let wanted = machine.pveNode.trimmingCharacters(in: .whitespaces)
            let local = clusterStatus.first { $0.pvStr("type") == "node" && $0.pvNum("local") != 0 }?.pvStr("name") ?? ""
            node = names.contains(wanted) ? wanted : (names.contains(local) ? local : (names.first ?? ""))
        }
        if node.isEmpty { state = .failed("Proxmox reported no nodes."); return false }
        let st: PVERow
        do { st = try await c.get(n("status")) as? PVERow ?? [:] } catch { state = .failed(error.localizedDescription); return false }
        nodeStatus = st
        hostName = node
        let kernel = ((st["current-kernel"] as? PVERow)?.pvStr("release")) ?? ""
        hostOS = "Proxmox VE \(pveVersion)" + (kernel.isEmpty ? "" : " · kernel \(kernel)")
        hostUptime = st.pvNum("uptime")
        cpuPercent = min(100, max(0, st.pvNum("cpu") * 100))
        push(&cpuHistory, cpuPercent)
        let mem = st["memory"] as? PVERow ?? [:]
        memTotal = mem.pvNum("total"); memUsed = mem.pvNum("used")
        push(&memHistory, memTotal > 0 ? memUsed / memTotal * 100 : nil)

        let res = ProxmoxParse.resources(await optional("cluster/resources", default: [PVERow]()))
        guests = res.guests; pools = res.pools
        storageRows = await optional(n("storage"), default: [PVERow]())
        var items = ProxmoxParse.storageItems(storageRows)
        if let root = st["rootfs"] as? PVERow, root.pvNum("total") > 0 {
            items.insert(StorageItem(id: "pve-rootfs", title: "Root filesystem", subtitle: "/ (node system disk)", size: Int64(root.pvNum("total")), used: Int64(root.pvNum("used"))), at: 0)
        }
        storage = items

        let pts = await optional(n("rrddata"), ["timeframe": "hour"], default: [PVERow]())
        netRxRate = ProxmoxParse.lastRRD(pts, "netin"); netTxRate = ProxmoxParse.lastRRD(pts, "netout")

        services = (await optional(n("services"), default: [PVERow]())).map { s in
            let name = s.pvStr("service")
            return ServiceRow(id: name, name: name, displayName: "\(s.pvStr("name").isEmpty ? name : s.pvStr("name")) — \(s.pvStr("desc"))".trimmingCharacters(in: CharacterSet(charactersIn: " —")),
                              state: s.pvStr("state"), startMode: s.pvStr("active-state"), isRunning: s.pvStr("state") == "running")
        }.sorted { $0.name < $1.name }
        servicesLoaded = true

        if Date().timeIntervalSince(lastSlow) > 60 {
            lastSlow = .now
            disks = ProxmoxParse.disks(await optional(n("disks/list"), default: [PVERow]()))
            tasks = ProxmoxParse.tasks(await optional(n("tasks"), ["limit": 60], default: [PVERow]()))
        }
        if machine.sshEnabled, pollCount % 3 == 0 { await collectHardware() }
        pollCount += 1
        buildAlerts()
        state = .connected
        lastRefresh = .now
        return true
    }

    private func buildAlerts() {
        var a: [AlertItem] = []
        for nd in nodes where nd.pvStr("status") == "offline" {
            a.append(.init(id: "node-\(nd.pvStr("node"))", level: .critical, title: "Node offline: \(nd.pvStr("node"))", detail: ""))
        }
        if quorate == false { a.append(.init(id: "quorum", level: .critical, title: "Cluster has lost quorum", detail: "VM management is blocked until quorum returns.")) }
        for s in services where ["pveproxy", "pvedaemon", "pve-cluster", "pvestatd"].contains(s.name) && !s.isRunning {
            a.append(.init(id: "svc-\(s.name)", level: .critical, title: "Service not running: \(s.name)", detail: ""))
        }
        for d in disks {
            if !["PASSED", "OK", "UNKNOWN"].contains(d.health.uppercased()) {
                a.append(.init(id: "disk-\(d.dev)", level: .critical, title: "Disk \(d.dev) health: \(d.health)", detail: d.model))
            }
            if let w = d.wearout, w <= 10 { a.append(.init(id: "wear-\(d.dev)", level: .warning, title: "Disk \(d.dev) has \(Int(w))% life left", detail: d.model)) }
        }
        let failed = ProxmoxParse.failingTasks(tasks, cutoff: Date().addingTimeInterval(-24 * 3600))
        if !failed.isEmpty {
            a.append(.init(id: "tasks-failed", level: .warning, title: "\(failed.count) failed task(s) in the last 24 h", detail: Set(failed.map(\.type)).sorted().joined(separator: ", ")))
        }
        let sec = updates.filter(\.isSecurity).count
        if sec > 0 { a.append(.init(id: "updates-sec", level: .info, title: "\(sec) security update(s) available", detail: "")) }
        extraAlerts = a
    }

    /// hwmon temps/fans/CPU frequencies over SSH, reusing the Bazzite collector.
    private func collectHardware() async {
        guard let text = try? await runner.sh(GamingScripts.hardware, ssh) else { hwError = "SSH sensor read failed."; return }
        let sec = LinuxParse.sections(text)
        guard sec["CPUCAP"] != nil else { hwError = "Unexpected reply to the sensor script over SSH."; return }
        let readings = GamingParse.hwmon(sec["HWMON"] ?? [])
        var list = readings.compactMap(GamingParse.sensor)
        if let t = GamingParse.cpuTemperature(readings) { list.insert(HWSensor(name: "CPU package", type: "Temperature", value: t, identifier: "/cpu/package"), at: 0) }
        sensors = list
        hwError = nil
    }

    // MARK: Guests

    private func refreshGuests() async {
        guests = ProxmoxParse.resources(await optional("cluster/resources", default: [PVERow]())).guests
    }

    private func runTask(_ upid: Any?, node: String, timeout: Double = 60, what: String) async throws {
        guard let u = upid as? String, u.hasPrefix("UPID:") else { return }
        let (ok, ex) = try await client.waitTask(node: node, upid: u, timeout: timeout)
        if !ok { throw ProxmoxError("\(what) failed: \(ex)") }
    }

    /// Runs a throwing action, surfacing any error through the page's "Action failed" alert.
    private func guarded(_ work: () async throws -> Void) async {
        do { try await work(); actionError = nil } catch { actionError = error.localizedDescription }
    }

    func guestAction(_ g: PVEGuest, _ action: String) async {
        guard ["start", "shutdown", "stop", "reboot", "reset", "suspend", "resume"].contains(action) else { return }
        await guarded {
            let u = try await client.post("nodes/\(g.node)/\(g.type)/\(g.vmid)/status/\(action)")
            try await runTask(u, node: g.node, timeout: 40, what: "\(action) for \(g.name)")
        }
        await refreshGuests()
    }

    func guestConfig(_ g: PVEGuest) async -> String {
        do {
            let cfg = try await client.get("nodes/\(g.node)/\(g.type)/\(g.vmid)/config") as? PVERow ?? [:]
            return cfg.keys.sorted().map { "\($0): \(cfg[$0] ?? "")" }.joined(separator: "\n")
        } catch { return "Couldn't read config: \(error.localizedDescription)" }
    }

    func snapshots(_ g: PVEGuest) async -> ([PVERow], String?) {
        do { return (try await client.get("nodes/\(g.node)/\(g.type)/\(g.vmid)/snapshot") as? [PVERow] ?? [], nil) }
        catch { return ([], error.localizedDescription) }
    }

    /// Returns an error message, or nil on success.
    func snapshotAction(_ g: PVEGuest, _ action: String, name: String, description: String = "", vmstate: Bool = false) async -> String? {
        let base = "nodes/\(g.node)/\(g.type)/\(g.vmid)/snapshot"
        let enc = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
        do {
            let u: Any?
            switch action {
            case "create":
                var p: [String: Any] = ["snapname": name, "description": description]
                if g.type == "qemu", vmstate { p["vmstate"] = 1 }
                u = try await client.post(base, p)
            case "rollback": u = try await client.post("\(base)/\(enc)/rollback")
            default: u = try await client.delete("\(base)/\(enc)")
            }
            try await runTask(u, node: g.node, timeout: 120, what: "Snapshot \(action)")
            return nil
        } catch { return error.localizedDescription }
    }

    func cloneGuest(_ g: PVEGuest, name: String, full: Bool) async -> String? {
        do {
            let newid = "\(try await client.get("cluster/nextid") ?? "")"
            _ = try await client.post("nodes/\(g.node)/\(g.type)/\(g.vmid)/clone", ["newid": newid, "full": full ? 1 : 0, g.type == "qemu" ? "name" : "hostname": name])
            await refreshGuests()
            return nil
        } catch { return error.localizedDescription }
    }

    func migrateGuest(_ g: PVEGuest, target: String, online: Bool) async -> String? {
        do {
            _ = try await client.post("nodes/\(g.node)/\(g.type)/\(g.vmid)/migrate", ["target": target, g.type == "qemu" ? "online" : "restart": online ? 1 : 0])
            return nil
        } catch { return error.localizedDescription }
    }

    func destroyGuest(_ g: PVEGuest) async -> String? {
        do {
            let u = try await client.delete("nodes/\(g.node)/\(g.type)/\(g.vmid)", ["purge": 1, "destroy-unreferenced-disks": 1])
            try await runTask(u, node: g.node, timeout: 120, what: "Destroy")
            await refreshGuests()
            return nil
        } catch { return error.localizedDescription }
    }

    func backupGuest(_ g: PVEGuest, storage: String, mode: String, compress: String) async -> String? {
        do { _ = try await client.post("nodes/\(g.node)/vzdump", ["vmid": g.vmid, "storage": storage, "mode": mode, "compress": compress]); return nil }
        catch { return error.localizedDescription }
    }

    func consoleURL(for g: PVEGuest?) -> URL? {
        let base = "\(machine.useTLS ? "https" : "http")://\(machine.host):\(machine.port)/"
        guard let g else { return URL(string: base + "?console=shell&xtermjs=1&node=\(node)") }
        return URL(string: base + "?console=\(g.type == "qemu" ? "kvm" : "lxc")&novnc=1&vmid=\(g.vmid)&node=\(g.node)")
    }

    // MARK: Node power / services

    override func reboot() async { await guarded { _ = try await client.post(n("status"), ["command": "reboot"]) } }
    override func shutdown() async { await guarded { _ = try await client.post(n("status"), ["command": "shutdown"]) } }

    override func refreshServices() async { _ = await poll() }
    override func serviceAction(_ s: ServiceRow, verb: String) async {
        await guarded { _ = try await client.post(n("services/\(s.name)/\(verb)")) }
        try? await Task.sleep(for: .seconds(1))
        _ = await poll()
    }

    // MARK: Storage content / backups

    func refreshContent(_ kind: String = "") async {
        contentError = nil
        let params: [String: Any] = kind.isEmpty ? [:] : ["content": kind]
        let stos: [PVERow]
        do { stos = try await client.get(n("storage"), params) as? [PVERow] ?? [] } catch { contentError = error.localizedDescription; content = []; return }
        var rows: [PVERow] = []
        for s in stos where s["active"] == nil || s.pvNum("active") != 0 {
            guard let vols = try? await client.get(n("storage/\(s.pvStr("storage"))/content"), params) as? [PVERow] else { continue }
            rows += vols.map { var v = $0; v["storage"] = s.pvStr("storage"); return v }
        }
        content = rows.sorted { ($0.pvNum("ctime"), $1.pvStr("volid")) > ($1.pvNum("ctime"), $0.pvStr("volid")) }
        backupJobs = await optional("cluster/backup", default: [PVERow]())
    }

    func deleteVolume(_ volid: String, storage: String) async -> String? {
        do {
            _ = try await client.delete(n("storage/\(storage)/content/\(volid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? volid)"))
            return nil
        } catch { return error.localizedDescription }
    }

    func restoreBackup(volid: String, vmid: Int, type: String, storage: String) async -> String? {
        var p: [String: Any] = ["vmid": vmid, "archive": volid]
        if !storage.isEmpty { p["storage"] = storage }
        if type == "lxc" { p["restore"] = 1 }
        do { _ = try await client.post(n(type == "lxc" ? "lxc" : "qemu"), p); return nil } catch { return error.localizedDescription }
    }

    // MARK: Tasks

    func refreshTasks() async { tasks = ProxmoxParse.tasks(await optional(n("tasks"), ["limit": 100], default: [PVERow]())) }

    func taskLog(_ upid: String) async -> String {
        do {
            let rows = try await client.get(n("tasks/\(upid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? upid)/log"), ["limit": 1000]) as? [PVERow] ?? []
            return rows.map { $0.pvStr("t") }.joined(separator: "\n")
        } catch { return "Couldn't read the task log: \(error.localizedDescription)" }
    }

    func stopTask(_ upid: String) async {
        await guarded { _ = try await client.delete(n("tasks/\(upid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? upid)")) }
        await refreshTasks()
    }

    // MARK: Hardware / network / cluster / firewall / access

    func refreshHardware() async {
        disks = ProxmoxParse.disks(await optional(n("disks/list"), default: [PVERow]()))
        pci = await optional(n("hardware/pci"), ["pci-class-blacklist": ""], default: [PVERow]())
        usb = await optional(n("hardware/usb"), default: [PVERow]())
        if machine.sshEnabled { await collectHardware() }
    }

    func diskSMART(_ dev: String) async -> String {
        do { return ProxmoxParse.smart(try await client.get(n("disks/smart"), ["disk": dev]) as? PVERow ?? [:]) }
        catch { return "Couldn't read SMART data: \(error.localizedDescription)" }
    }

    func refreshNetwork() async { networks = await optional(n("network"), default: [PVERow]()) }

    func refreshCluster() async {
        clusterStatus = await optional("cluster/status", default: [PVERow]())
        nodes = await optional("nodes", default: nodes)
        haResources = await optional("cluster/ha/resources", default: [PVERow]())
        cephStatus = await optional("cluster/ceph/status", default: PVERow?.none)
        backupJobs = await optional("cluster/backup", default: [PVERow]())
        pools = ProxmoxParse.resources(await optional("cluster/resources", default: [PVERow]())).pools
    }

    func refreshFirewall() async {
        fwOptions = await optional("cluster/firewall/options", default: PVERow())
        let dc: [PVERow] = await optional("cluster/firewall/rules", default: [PVERow]())
        let nd: [PVERow] = await optional(n("firewall/rules"), default: [PVERow]())
        fwRules = dc.map { var r = $0; r["scope"] = "datacenter"; return r } + nd.map { var r = $0; r["scope"] = "node \(node)"; return r }
    }

    func refreshAccess() async {
        pveUsers = await optional("access/users", ["full": 1], default: [PVERow]())
        pveGroups = await optional("access/groups", default: [PVERow]())
        pveRoles = await optional("access/roles", default: [PVERow]())
    }

    // MARK: Logs / updates / console

    func refreshLogs(filter: String) async {
        var lines: [String]
        do { lines = (try await client.get(n("syslog"), ["limit": 800]) as? [PVERow] ?? []).map { $0.pvStr("t") } }
        catch { lines = ["Couldn't load syslog: \(error.localizedDescription)"] }
        let f = filter.trimmingCharacters(in: .whitespaces)
        if !f.isEmpty { lines = lines.filter { $0.localizedCaseInsensitiveContains(f) } }
        logLines = lines
    }

    /// Runs `apt update` on the node first (the API's list is only as fresh as the last index refresh, which Proxmox
    /// does once a day), then reads the upgradable packages.
    func refreshUpdates() async {
        updatesError = nil
        do {
            let u = try await client.post(n("apt/update"))
            if let id = u as? String, id.hasPrefix("UPID:") {
                let (ok, ex) = try await client.waitTask(node: node, upid: id, timeout: 180)
                if !ok { updatesError = "apt update on the node failed: \(ex) (check the repositories, e.g. the enterprise repo without a subscription)" }
            }
        } catch { updatesError = "Couldn't refresh the package lists: \(error.localizedDescription)" }
        do {
            updates = ProxmoxParse.apt(try await client.get(n("apt/update")) as? [PVERow] ?? [])
            updatesChecked = true
        } catch { updatesError = "Couldn't read the update list: \(error.localizedDescription)" }
    }

    func upgradeAll() async -> String {
        guard machine.sshEnabled else {
            return "Upgrading isn't exposed by the Proxmox API. Enable SSH for this machine (Edit) to run `apt dist-upgrade` from here, or use Node → Updates → Upgrade in the web UI."
        }
        let out = (try? await runner.sh("export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get -y -o Dpkg::Options::=--force-confold dist-upgrade; [ -e /var/run/reboot-required ] && echo '*** A reboot is required to finish this update.'", ssh, sudo: true, merge: true)) ?? "Failed to run."
        rebootRequired = out.contains("reboot is required")
        await refreshUpdates()
        return out
    }

    func runConsole(_ command: String) async -> String {
        (try? await runner.sh(command, ssh, sudo: true, merge: true)) ?? "Command failed."
    }
}
