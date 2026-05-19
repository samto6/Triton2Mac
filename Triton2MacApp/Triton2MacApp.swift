import SwiftUI
import AppKit

@main
struct Triton2MacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var daemonBridge = DaemonBridge.shared
    
    var body: some Scene {
        // Main window
        WindowGroup {
            MainWindow()
                .environmentObject(daemonBridge)
                .frame(minWidth: 800, minHeight: 600)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
        
        // Settings window
        Settings {
            SettingsView()
                .environmentObject(daemonBridge)
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var daemonBridge: DaemonBridge? = DaemonBridge.shared
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Create menu bar icon
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "Triton2Mac")
            button.action = #selector(togglePopover)
            button.target = self
        }
        
        // Setup menu
        setupMenu()
        
        daemonBridge = DaemonBridge.shared
    }

    func applicationWillTerminate(_ notification: Notification) {
        daemonBridge?.shutdownForApplicationTermination()
    }
    
    @objc func togglePopover() {
        // Show main window
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first?.makeKeyAndOrderFront(nil)
    }
    
    func setupMenu() {
        let menu = NSMenu()

        menu.addItem(NSMenuItem(title: "Show Window", action: #selector(togglePopover), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem?.menu = menu
    }
}
