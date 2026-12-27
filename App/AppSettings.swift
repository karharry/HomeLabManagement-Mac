import AppKit
import ServiceManagement

/// Minimizes the main window right after launch when "Open Minimized" is on, and hosts the menu bar item
/// (see MenuBar.swift) that keeps the app running after the window is closed.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBar: MenuBar?

    // Closing the window leaves the app running in the menu bar; Quit lives in that item's menu.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBar = MenuBar(model: .shared)
        Appearance.stored.apply()
        Notifier.requestAuthorization()
        Task { try? await Task.sleep(for: .seconds(5)); await UpdateCheck.presentResult(verbose: false) }
        let d = UserDefaults.standard
        guard d.bool(forKey: "openMinimized") || d.bool(forKey: "openInMenuBar") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            // Closing (not minimizing) is what drops the Dock icon and leaves only the menu bar item.
            NSApp.windows.filter(\.canBecomeMain).forEach { d.bool(forKey: "openInMenuBar") ? $0.close() : $0.miniaturize(nil) }
        }
    }
}

/// Manual System / Light / Dark switch (`appearance` default), applied app-wide so menus and sheets follow it too.
enum Appearance: String, CaseIterable, Identifiable {
    case system = "System", light = "Light", dark = "Dark"
    var id: String { rawValue }

    static var stored: Appearance { Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system }

    @MainActor func apply() {
        NSApp.appearance = switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return true
        } catch {
            return false
        }
    }
}
