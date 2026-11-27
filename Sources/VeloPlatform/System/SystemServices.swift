import AppKit
import Carbon
import Foundation
@preconcurrency import UserNotifications
#if canImport(VeloDomain)
import VeloDomain
#endif

public enum GlobalShortcutAction: UInt32, Sendable, CaseIterable {
    case toggleRecording = 1
    case pauseResume = 2
    case toggleControlsHUD = 3
    case copyLatestLink = 4
}

/// Registers system-wide macOS keyboard shortcuts using Carbon `RegisterEventHotKey`
/// (requires zero Accessibility / Input Monitoring permissions!).
@MainActor
public final class GlobalShortcutManager {
    public static let shared = GlobalShortcutManager()
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var eventHandlerRef: EventHandlerRef?
    public var onActionTriggered: ((GlobalShortcutAction) -> Void)?

    private init() {}

    public func registerDefaultShortcuts() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                if err == noErr, let action = GlobalShortcutAction(rawValue: hotKeyID.id) {
                    Task { @MainActor in
                        GlobalShortcutManager.shared.onActionTriggered?(action)
                    }
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        let modifiers = UInt32(cmdKey | shiftKey)
        // ⌘⇧R (kVK_ANSI_R = 0x0F), ⌘⇧P (0x23), ⌘⇧K (0x28), ⌘⇧L (0x25)
        registerKey(action: .toggleRecording, keyCode: UInt32(kVK_ANSI_R), modifiers: modifiers)
        registerKey(action: .pauseResume, keyCode: UInt32(kVK_ANSI_P), modifiers: modifiers)
        registerKey(action: .toggleControlsHUD, keyCode: UInt32(kVK_ANSI_K), modifiers: modifiers)
        registerKey(action: .copyLatestLink, keyCode: UInt32(kVK_ANSI_L), modifiers: modifiers)
    }

    public func unregisterAll() {
        for ref in hotKeyRefs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRefs.removeAll()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func registerKey(action: GlobalShortcutAction, keyCode: UInt32, modifiers: UInt32) {
        let hotKeyID = EventHotKeyID(signature: OSType(0x56454C4F), id: action.rawValue) // 'VELO'
        var ref: EventHotKeyRef?
        let rc = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if rc == noErr {
            hotKeyRefs.append(ref)
        }
    }
}

/// Safe native macOS notification delivery via `UNUserNotificationCenter`.
/// Guards `Bundle.main.bundleIdentifier` so launching via CLI/tests outside an `.app` bundle never throws an NSException.
public final class NotificationService: Sendable {
    public init() {}

    public func postNotification(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier != nil else {
            return
        }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            center.add(request)
        }
    }
}

private final class KeyCapableFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Non-activating floating macOS `NSPanel` host for recording controls HUD and live screen annotation canvas.
/// Keeps recording controls accessible across Spaces and fullscreen apps without stealing focus,
/// and sets `sharingType = .none` as an additional OS-level layer preventing control capture.
@MainActor
public final class FloatingPanelController: NSObject, NSWindowDelegate {
    private var setupPanel: NSPanel?
    private var hudPositioned = false
    private var hudPanel: NSPanel?
    private var annotationPanel: NSPanel?
    public var onSetupVisibilityChanged: ((Bool) -> Void)?

    public override init() {
        super.init()
    }

    public var activeControlWindowNumbers: [Int] {
        [setupPanel?.windowNumber, hudPanel?.windowNumber, annotationPanel?.windowNumber].compactMap { $0 }
    }

    public var isSetupVisible: Bool { setupPanel?.isVisible == true }

    public func showSetup<Content: NSView>(contentView: Content) {
        if let setupPanel {
            let oldMidX = setupPanel.frame.midX
            let oldMaxY = setupPanel.frame.maxY
            setupPanel.contentView = contentView
            let newSize = contentView.fittingSize
            setupPanel.setContentSize(newSize)
            if setupPanel.isVisible {
                setupPanel.setFrameOrigin(NSPoint(
                    x: oldMidX - setupPanel.frame.width / 2,
                    y: oldMaxY - setupPanel.frame.height
                ))
                NSApp.activate()
                setupPanel.makeKeyAndOrderFront(nil)
                onSetupVisibilityChanged?(true)
                return
            }
        }
        let panel = KeyCapableFloatingPanel(
            contentRect: NSRect(origin: .zero, size: contentView.fittingSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.title = "Velo Recorder"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.sharingType = .none
        panel.isMovableByWindowBackground = true
        panel.contentView = contentView
        panel.setContentSize(contentView.fittingSize)
        if let screen = NSScreen.main {
            panel.setFrameOrigin(NSPoint(
                x: screen.visibleFrame.midX - panel.frame.width / 2,
                y: screen.visibleFrame.minY + 44
            ))
        } else {
            panel.center()
        }
        setupPanel = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        onSetupVisibilityChanged?(true)
    }

    public func updateSetupSizeIfNeeded() {
        guard let setupPanel, let contentView = setupPanel.contentView else { return }
        let target = contentView.fittingSize
        guard target.width > 10, target.height > 10 else { return }
        let midX = setupPanel.frame.midX
        let minY = setupPanel.frame.minY
        setupPanel.setContentSize(target)
        setupPanel.setFrameOrigin(NSPoint(x: midX - setupPanel.frame.width / 2, y: minY))
    }

    public func hideSetup() {
        let wasVisible = setupPanel?.isVisible == true
        setupPanel?.orderOut(nil)
        setupPanel = nil
        if wasVisible {
            onSetupVisibilityChanged?(false)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSPanel, win === setupPanel {
            setupPanel = nil
            onSetupVisibilityChanged?(false)
        }
    }

    public func showFloatingHUD<Content: NSView>(contentView: Content) {
        let panel: NSPanel
        let previousMidX = hudPanel?.frame.midX
        let previousMinY = hudPanel?.frame.minY
        if let existing = hudPanel {
            panel = existing
        } else {
            let created = KeyCapableFloatingPanel(
                contentRect: NSRect(x: 80, y: 80, width: 380, height: 156),
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            created.isFloatingPanel = true
            created.level = .statusBar
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.isMovableByWindowBackground = true
            // OS-level exclusion from screen capture where supported
            created.sharingType = .none
            self.hudPanel = created
            panel = created
        }
        panel.contentView = contentView
        panel.setContentSize(contentView.fittingSize)
        if !hudPositioned, let screen = NSScreen.main {
            panel.setFrameOrigin(NSPoint(
                x: screen.visibleFrame.midX - panel.frame.width / 2,
                y: screen.visibleFrame.minY + 44
            ))
            hudPositioned = true
        } else if let previousMidX, let previousMinY {
            panel.setFrameOrigin(NSPoint(
                x: previousMidX - panel.frame.width / 2,
                y: previousMinY
            ))
        }
        panel.orderFrontRegardless()
    }

    public func hideFloatingHUD() {
        hudPanel?.orderOut(nil)
    }

    public func showAnnotationOverlay<Content: NSView>(on screenFrame: CGRect, interactive: Bool, contentView: Content) {
        let panel: NSPanel
        if let existing = annotationPanel {
            panel = existing
        } else {
            let created = NSPanel(
                contentRect: screenFrame,
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            created.isFloatingPanel = true
            created.level = .floating
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.sharingType = .none
            self.annotationPanel = created
            panel = created
        }
        panel.setFrame(screenFrame, display: true)
        panel.ignoresMouseEvents = !interactive
        panel.contentView = contentView
        panel.orderFrontRegardless()
    }

    public func hideAnnotationOverlay() {
        annotationPanel?.orderOut(nil)
    }
}
