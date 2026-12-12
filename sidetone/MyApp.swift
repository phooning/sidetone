import AppKit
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
    private var terminationApproved = false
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationApproved { return .terminateNow }
        guard !terminationPending else { return .terminateCancel }
        terminationPending = true
        let deadline = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            finishTermination(sender)
        }
        Task { @MainActor in
            await model.shutdown()
            deadline.cancel()
            finishTermination(sender)
        }
        // Returning to the normal run loop lets the main-actor cleanup execute.
        // AppKit's terminate-later modal loop can block delivery of those jobs.
        return .terminateCancel
    }

    private func finishTermination(_ sender: NSApplication) {
        guard terminationPending else { return }
        terminationPending = false
        terminationApproved = true
        sender.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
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
            .disabled(model.phase.canStart ? !model.canStart : model.phase == .stopping)
        Button(model.muted ? "Unmute Monitor" : "Mute Monitor", action: model.toggleMute)
            .disabled(model.phase != .running)
        Divider()
        Button("Export Diagnostics…") { model.report().saveInteractively() }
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
