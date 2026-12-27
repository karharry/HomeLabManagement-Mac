import Foundation

/// The six kinds of machine the app can manage, mirroring the combined Windows tool's `KINDS`.
/// Lives in Shared because the widget extension also needs it (for per-kind icon/accent).
enum MachineKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case truenas, debian, raspios, arch, bazzite, cachyos, windows, macos, opnsense, proxmox
    var id: String { rawValue }

    var label: String {
        switch self {
        case .truenas: "TrueNAS"
        case .debian: "Debian / Ubuntu"
        case .raspios: "Raspberry Pi OS"
        case .arch: "Arch Linux"
        case .bazzite: "Bazzite"
        case .cachyos: "CachyOS"
        case .windows: "Windows"
        case .macos: "macOS"
        case .opnsense: "OPNsense"
        case .proxmox: "Proxmox VE"
        }
    }
    var icon: String {
        switch self {
        case .truenas: "server.rack"
        case .debian, .arch, .cachyos: "terminal"
        case .bazzite: "gamecontroller"
        case .proxmox: "square.stack.3d.up"
        case .raspios: "cpu"
        case .windows: "pc"
        case .macos: "desktopcomputer"
        case .opnsense: "flame"
        }
    }
    /// SSH is the only transport for these; TrueNAS instead talks JSON-RPC over WebSocket by default.
    var isPosixShell: Bool { self != .truenas && self != .windows && self != .opnsense && self != .proxmox }
    /// Linux distributions driven by `LinuxSession` over SSH.
    var isLinux: Bool { [.debian, .raspios, .arch, .bazzite, .cachyos].contains(self) }
    /// The gaming desktops: CPU/GPU/Sensors pages are always shown.
    var isGaming: Bool { self == .bazzite || self == .cachyos }
    var defaultPort: Int {
        switch self {
        case .truenas, .opnsense: 443
        case .proxmox: 8006
        default: 22
        }
    }
}
