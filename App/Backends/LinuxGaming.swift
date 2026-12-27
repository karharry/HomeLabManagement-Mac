import Foundation

/// Bazzite / CachyOS extras for `LinuxSession`: frequency scaling, hwmon sensors and AMD/Intel GPUs, all read from sysfs.
extension LinuxSession {
    func sampleHardware() async {
        guard let text = try? await runner.sh(GamingScripts.hardware, ssh) else { return }
        let sec = LinuxParse.sections(text)

        let readings = GamingParse.hwmon(sec["HWMON"] ?? [])
        sensors = readings.compactMap(GamingParse.sensor).sorted { $0.name < $1.name }
        if let t = GamingParse.cpuTemperature(readings) { cpuTemperature = t }

        var policy: [String: String] = [:]
        for line in sec["CPUPOL"] ?? [] {
            let kv = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if kv.count == 2 { policy[kv[0]] = kv[1].trimmingCharacters(in: .whitespaces) }
        }
        let lscpu = GamingParse.keyValues(sec["CPUCAP"] ?? [])
        func cache(_ k: String) -> Double { GamingParse.cacheKB(lscpu[k] ?? "") }
        cpuInfo.l2KB = cache("L2 cache"); cpuInfo.l3KB = cache("L3 cache")
        if let n = lscpu["Model name"], !n.isEmpty { cpuInfo.name = n }
        if let mhz = Double(lscpu["CPU max MHz"] ?? "") ?? (Double(policy["max"] ?? "").map { $0 / 1000 }) { cpuInfo.maxMHz = mhz }
        cpuInfo.virtualization = lscpu["Virtualization"] != nil ? true : cpuInfo.virtualization
        var details: [(String, String)] = []
        if let g = policy["governor"], !g.isEmpty { details.append(("Governor", g)) }
        if let d = policy["driver"], !d.isEmpty { details.append(("Scaling driver", d)) }
        if let e = policy["epp"], !e.isEmpty { details.append(("Energy preference", e)) }
        if let b = policy["boost"], b == "0" || b == "1" { details.append(("Boost", b == "1" ? "On" : "Off")) }
        else if let n = policy["no_turbo"], n == "0" || n == "1" { details.append(("Turbo", n == "0" ? "On" : "Off")) }
        if let s = policy["smt"], !s.isEmpty { details.append(("SMT", s)) }
        if let m = lscpu["microcode"], !m.isEmpty { details.append(("Microcode", m)) }
        if let t = cpuTemperature { details.append(("Package temperature", String(format: "%.0f°C", t))) }
        cpuInfo.details = details

        var freqs: [String: Double] = [:]
        for line in sec["CPUFREQ"] ?? [] {
            let f = line.split(separator: " ").map(String.init)
            if f.count == 2, let khz = Double(f[1]) { freqs[f[0]] = khz / 1000 }
        }
        if !freqs.isEmpty {
            cores = cores.map { var c = $0; if let f = freqs["cpu\($0.name.dropFirst(3))"] { c.freqMHz = f }; return c }
        }

        drmGPUs = GamingParse.gpus(sec["GPU"] ?? [])
    }
}

enum GamingScripts {
    static let hardware = """
    echo '##CPUCAP'
    lscpu 2>/dev/null
    awk -F': ' '/^microcode/{print "microcode: "$2; exit}' /proc/cpuinfo
    echo '##CPUFREQ'
    for c in /sys/devices/system/cpu/cpu[0-9]*; do
      echo "${c##*/} $(cat $c/cpufreq/scaling_cur_freq 2>/dev/null)"
    done
    echo '##CPUPOL'
    p=/sys/devices/system/cpu/cpu0/cpufreq
    echo "governor=$(cat $p/scaling_governor 2>/dev/null)"
    echo "driver=$(cat $p/scaling_driver 2>/dev/null)"
    echo "epp=$(cat $p/energy_performance_preference 2>/dev/null)"
    echo "max=$(cat $p/cpuinfo_max_freq 2>/dev/null)"
    echo "boost=$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"
    echo "no_turbo=$(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null)"
    echo "smt=$(cat /sys/devices/system/cpu/smt/control 2>/dev/null)"
    echo '##HWMON'
    for h in /sys/class/hwmon/hwmon*; do
      name=$(cat $h/name 2>/dev/null)
      dev=$(basename "$(readlink -f $h/device 2>/dev/null)")
      for f in $h/temp*_input $h/fan*_input $h/power*_average $h/power*_input $h/in*_input $h/freq*_input; do
        [ -r "$f" ] || continue
        b=${f##*/}; pre=${b%_*}
        lbl=$(cat $h/${pre}_label 2>/dev/null)
        v=$(cat $f 2>/dev/null) || continue
        echo "$name|$dev|$b|$lbl|$v"
      done
    done
    echo '##GPU'
    for c in /sys/class/drm/card[0-9]*; do
      case "${c##*/}" in *-*) continue;; esac
      d=$c/device
      [ -r $d/vendor ] || continue
      slot=$(basename "$(readlink -f $d)")
      echo "CARD|${c##*/}|$slot|$(cat $d/vendor)|$(cat $d/device)|$(basename "$(readlink -f $d/driver 2>/dev/null)")"
      for k in gpu_busy_percent mem_info_vram_used mem_info_vram_total mem_info_gtt_used mem_info_gtt_total; do
        [ -r $d/$k ] && echo "ATTR|$k|$(cat $d/$k 2>/dev/null)"
      done
      for k in gt_cur_freq_mhz gt_act_freq_mhz gt_max_freq_mhz; do
        [ -r $c/$k ] && echo "ATTR|$k|$(cat $c/$k 2>/dev/null)"
      done
      for hw in $d/hwmon/hwmon*; do
        [ -d "$hw" ] || continue
        for f in $hw/temp*_input $hw/power*_average $hw/power*_input $hw/fan*_input; do
          [ -r "$f" ] || continue
          b=${f##*/}; pre=${b%_*}
          echo "HW|$b|$(cat $hw/${pre}_label 2>/dev/null)|$(cat $f 2>/dev/null)"
        done
      done
      echo "NAME|$(lspci -s "$slot" -vmm 2>/dev/null | awk -F'\\t' '/^Device:/{print $2; exit}')"
      echo "END"
    done
    """
}

struct HwmonReading {
    var chip: String, dev: String, kind: String, label: String, value: Double, file: String
}

enum GamingParse {
    static func keyValues(_ lines: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for line in lines {
            guard let i = line.firstIndex(of: ":") else { continue }
            let k = line[..<i].trimmingCharacters(in: .whitespaces)
            if out[k] == nil { out[k] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        }
        return out
    }

    /// lscpu cache lines: "8 MiB (8 instances)" is the total across instances; returns KiB for one instance.
    static func cacheKB(_ s: String) -> Double {
        let parts = s.split(separator: " ").map(String.init)
        guard parts.count >= 2, let n = Double(parts[0]) else { return 0 }
        let units: [String: Double] = ["B": 1, "KIB": 1024, "MIB": 1_048_576, "GIB": 1_073_741_824, "KB": 1000, "MB": 1_000_000]
        let unit = units[parts[1].uppercased()] ?? 1
        var instances = 1.0
        if let r = s.range(of: #"\((\d+) instance"#, options: .regularExpression) {
            instances = Double(s[r].filter(\.isNumber)) ?? 1
        }
        return n * unit / max(instances, 1) / 1024
    }

    static func hwmon(_ lines: [String]) -> [HwmonReading] {
        lines.compactMap { line in
            let f = line.components(separatedBy: "|")
            guard f.count >= 5, let v = Double(f[4...].joined(separator: "|").trimmingCharacters(in: .whitespaces)) else { return nil }
            let kind = String(f[2].prefix { $0.isLetter })
            return HwmonReading(chip: f[0], dev: f[1], kind: kind, label: f[3], value: v, file: f[2])
        }
    }

    static func sensor(_ r: HwmonReading) -> HWSensor? {
        let chip = r.chip.isEmpty ? "hwmon" : r.chip
        let base = r.file.split(separator: "_").first.map(String.init) ?? r.file
        let name = r.label.isEmpty ? "\(chip) \(base)" : "\(chip) \(r.label)"
        let ident = "/\(chip)/\(r.dev)/\(r.file)"
        switch r.kind {
        case "temp": return (r.value <= -50000 || r.value > 250000) ? nil : HWSensor(name: name, type: "Temperature", value: r.value / 1000, identifier: ident)
        case "fan": return HWSensor(name: name, type: "Fan", value: r.value, identifier: ident)
        case "power": return HWSensor(name: name, type: "Power", value: r.value / 1_000_000, identifier: ident)
        case "in": return HWSensor(name: name, type: "Voltage", value: r.value / 1000, identifier: ident)
        case "freq": return HWSensor(name: name, type: "Clock", value: r.value / 1_000_000, identifier: ident)
        default: return nil
        }
    }

    /// k10temp Tctl/Tdie (AMD), coretemp Package id 0 (Intel); else the hottest of the CPU-ish zones.
    static func cpuTemperature(_ rs: [HwmonReading]) -> Double? {
        var best: Double?
        for r in rs where r.kind == "temp" {
            if r.chip == "k10temp", r.label == "Tctl" || r.label == "Tdie" { return r.value / 1000 }
            if r.chip == "coretemp", r.label.hasPrefix("Package") { return r.value / 1000 }
            if ["k10temp", "coretemp", "zenpower", "cpu_thermal", "acpitz"].contains(r.chip) { best = max(best ?? -.infinity, r.value / 1000) }
        }
        return best
    }

    static func gpus(_ lines: [String]) -> [GPUAdapter] {
        let vendors = ["0x10de": "NVIDIA", "0x1002": "AMD", "0x8086": "Intel"]
        var out: [GPUAdapter] = []
        var cur: (card: String, slot: String, vendor: String, driver: String)?
        var attrs: [String: String] = [:]
        var hw: [HWSensor] = []
        var name = ""
        func finish() {
            guard let c = cur else { return }
            defer { cur = nil; attrs = [:]; hw = []; name = "" }
            if c.vendor == "NVIDIA" { return }   // covered by nvidia-smi
            var g = GPUAdapter(id: "\(c.card)|\(c.slot)", name: name.isEmpty ? "\(c.vendor) GPU (\(c.card))" : "\(c.vendor) \(name)")
            g.driver = c.driver
            g.vramTotal = attrs["mem_info_vram_total"].flatMap(Double.init)
            g.vramUsed = attrs["mem_info_vram_used"].flatMap(Double.init)
            if let b = attrs["gpu_busy_percent"].flatMap(Double.init) { g.engines["GPU"] = b }
            else if let cur = (attrs["gt_act_freq_mhz"] ?? attrs["gt_cur_freq_mhz"]).flatMap(Double.init),
                    let mx = attrs["gt_max_freq_mhz"].flatMap(Double.init), mx > 0 { g.engines["GPU clock"] = min(100, cur / mx * 100) }
            g.sensors = hw
            out.append(g)
        }
        for line in lines {
            let f = line.components(separatedBy: "|")
            switch f[0] {
            case "CARD" where f.count >= 6:
                finish()
                cur = (f[1], f[2], vendors[f[3].trimmingCharacters(in: .whitespaces).lowercased()] ?? f[3], f[5].trimmingCharacters(in: .whitespaces))
            case "ATTR" where f.count >= 3: attrs[f[1]] = f[2...].joined(separator: "|").trimmingCharacters(in: .whitespaces)
            case "HW" where f.count >= 4:
                if let r = hwmon(["\(cur?.driver ?? "gpu")|\(cur?.slot ?? "")|\(f[1])|\(f[2])|\(f[3])"]).first, let s = sensor(r) { hw.append(s) }
            case "NAME": name = f.count > 1 ? f[1].trimmingCharacters(in: .whitespaces) : ""
            case "END": finish()
            default: break
            }
        }
        finish()
        return out
    }
}
