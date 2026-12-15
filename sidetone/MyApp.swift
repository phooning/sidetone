import AppKit
import os
import SwiftUI

@main
struct SidetoneApp: App {
    @NSApplicationDelegateAdaptor(SidetoneDelegate.self) private var delegate

    var body: some Scene {
        Window("Sidetone", id: "monitor") {
            ContentView(model: delegate.model)
        }
        .defaultSize(width: 470, height: 430)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Monitor") {
                MonitorCommands(model: delegate.model)
            }
        }

        MenuBarExtra {
            MonitorMenu(model: delegate.model)
        } label: {
            MonitorMenuLabel(model: delegate.model)
        }
    }
}

final class SidetoneDelegate: NSObject, NSApplicationDelegate {
    let model = MonitorModel()
    private var terminationPending = false
    private var observers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.initialize()
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.willSleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.didWake() }
            }
        ]
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Returning .terminateCancel here would also cancel a logout, restart or shutdown
    // that asked Sidetone to quit. Defer instead, run the blocking Core Audio teardown
    // on a background queue and reply through the main run loop in the modal-panel
    // mode AppKit uses while termination is pending. A deadline bounds the wait.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        guard let teardown = model.prepareForTermination() else { return .terminateNow }
        terminationPending = true
        let reply = TerminationReply()
        DispatchQueue.global(qos: .userInitiated).async {
            teardown()
            reply.send()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) {
            engineLog.error("Core Audio teardown exceeded the quit deadline")
            reply.send()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
    }
}

/// Replies to a deferred termination exactly once, on the main thread, in any run-loop mode.
nonisolated private final class TerminationReply: Sendable {
    private let sent = OSAllocatedUnfairLock(initialState: false)

    func send() {
        let first = sent.withLock { sent in
            defer { sent = true }
            return !sent
        }
        guard first else { return }
        let modes = [CFRunLoopMode.commonModes.rawValue, RunLoop.Mode.modalPanel.rawValue as CFString] as CFArray
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, modes) {
            MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        CFRunLoopWakeUp(main)
    }
}

/// Items for the main menu's Monitor menu.
private struct MonitorCommands: View {
    @ObservedObject var model: MonitorModel

    var body: some View {
        Button(model.phase.canStart ? "Start Monitoring" : "Stop Monitoring", action: model.toggleMonitoring)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!model.canToggleMonitoring)
        Button(model.muted ? "Unmute Monitor" : "Mute Monitor", action: model.toggleMute)
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(model.phase != .running)
        Divider()
        Button("Export Diagnostics…") { model.report().saveInteractively() }
            .keyboardShortcut("e", modifiers: [.command, .shift])
    }
}

private struct MonitorMenu: View {
    @ObservedObject var model: MonitorModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.status)
        Divider()
        Button("Open Sidetone") {
            openWindow(id: "monitor")
            NSApp.activate()
        }
        Button(model.phase.canStart ? "Start Monitoring" : "Stop Monitoring", action: model.toggleMonitoring)
            .disabled(!model.canToggleMonitoring)
        Button(model.muted ? "Unmute Monitor" : "Mute Monitor", action: model.toggleMute)
            .disabled(model.phase != .running)
        Divider()
        Button("Export Diagnostics…") { model.report().saveInteractively() }
        Button("About Sidetone") {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        }
        Divider()
        Button("Quit Sidetone") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

private struct MonitorMenuLabel: View {
    @ObservedObject var model: MonitorModel

    var body: some View {
        Label("Sidetone", systemImage: model.phase == .running && !model.muted
              ? "waveform.circle.fill" : "waveform.circle")
    }
}
