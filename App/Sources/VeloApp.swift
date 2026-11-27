import AppKit
import SwiftUI
#if canImport(VeloAppUI)
import VeloAppUI
import VeloDomain
#endif

@MainActor
public final class VeloAppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()
    private var isInitialLaunchSettled = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Start quietly in the background without popping open any window or recorder panel on launch.
        Task { @MainActor in
            await coordinator.bootstrap()
            try? await Task.sleep(nanoseconds: 750_000_000)
            self.isInitialLaunchSettled = true
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Only show the sleek recorder popup when the user explicitly clicks the running app icon.
        guard isInitialLaunchSettled else { return false }
        if !flag {
            Task { await coordinator.handleRunningAppActivation() }
        }
        return flag
    }

    public func applicationWillTerminate(_ notification: Notification) {
        Task { await coordinator.shutdown() }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep Velo active in the macOS Menu Bar even when the main library window is closed (Section 7.1)
        return false
    }
}

@main
public struct VeloApp: App {
    @NSApplicationDelegateAdaptor(VeloAppDelegate.self) private var appDelegate
    private var coordinator: AppCoordinator { appDelegate.coordinator }

    public init() {}

    public var body: some Scene {
        @Bindable var coordinator = self.coordinator

        Window("Velo Library", id: "main-workspace") {
            MainWorkspaceView(coordinator: coordinator)
                .preferredColorScheme(resolvedColorScheme)
        }
        .defaultSize(width: 1120, height: 740)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(
            coordinator.identity.productName,
            systemImage: coordinator.recordingStateMachine.state.isActiveSession ? "record.circle.fill" : "record.circle",
            isInserted: $coordinator.preferences.showMenuBarIcon
        ) {
            MenuBarPopoverView(coordinator: coordinator)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(coordinator: coordinator)
                .preferredColorScheme(resolvedColorScheme)
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        switch coordinator.preferences.appearanceMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}
