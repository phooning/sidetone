import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: MonitorModel
    @State private var visible = false
    @State private var diagnosticsExpanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                GroupBox {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                        GridRow {
                            Text("Input")
                            devicePicker(output: false)
                        }
                        GridRow {
                            Text("Channel")
                            Picker("Input channel", selection: Binding(get: { model.configuration.channel },
                                                                        set: model.selectChannel)) {
                                if let input = model.selectedInput {
                                    if model.configuration.channel >= input.inputCount {
                                        Text("Unavailable").tag(model.configuration.channel)
                                    }
                                    ForEach(0..<input.inputCount, id: \.self) { index in
                                        Text("Channel \(index + 1)").tag(index)
                                    }
                                } else {
                                    Text("Select an input first").tag(model.configuration.channel)
                                }
                            }
                            .labelsHidden()
                            .disabled(model.selectedInput == nil)
                        }
                        GridRow {
                            Text("Output")
                            devicePicker(output: true)
                        }
                    }
                    .padding(8)
                    .disabled(!model.phase.canStart)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 11) {
                    SignalMeters(model: model, active: visible && model.phase == .running)
                    HStack {
                        Text("Monitor gain")
                        Slider(value: Binding(get: { model.configuration.gainDB },
                                                               set: model.setGain),
                               in: MonitorConfiguration.gainRange, step: 1)
                            .accessibilityLabel("Monitor gain")
                        Text(gainText)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 58, alignment: .trailing)
                    }
                }

                HStack(spacing: 10) {
                    Button(action: model.toggleMonitoring) {
                        Label(model.phase.canStart ? "Start Monitoring" : "Stop Monitoring",
                              systemImage: model.phase.canStart ? "play.fill" : "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canToggleMonitoring)

                    Button(action: model.toggleMute) {
                        Label(model.muted ? "Unmute" : "Mute",
                              systemImage: model.muted ? "speaker.slash" : "speaker.wave.2")
                    }
                    .disabled(model.phase != .running)
                    Spacer()
                    Picker("Buffer", selection: Binding(get: { model.configuration.bufferFrames },
                                                        set: model.selectBuffer)) {
                        ForEach(MonitorConfiguration.bufferChoices, id: \.self) { frames in
                            Text(frames == 0 ? "Auto" : "\(frames) frames").tag(frames)
                        }
                    }
                    .fixedSize()
                    .disabled(!model.phase.canStart)
                }
                .controlSize(.large)

                Divider()

                DisclosureGroup("Diagnostics", isExpanded: $diagnosticsExpanded) {
                    if diagnosticsExpanded {
                        DiagnosticsView(model: model, visible: visible)
                            .padding(.top, 9)
                    }
                }
            }
            .padding(22)
        }
        .frame(minWidth: 440, minHeight: 390)
        .background(WindowVisibility(visible: $visible))
        .onDisappear { visible = false }
    }

    private var gainText: String {
        let style = FloatingPointFormatStyle<Double>.number.sign(strategy: .always(includingZero: false))
            .precision(.fractionLength(0))
        return "\(model.configuration.gainDB.formatted(style)) dB"
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 42, height: 42)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Sidetone").font(.title2.weight(.semibold))
                Text(model.phase == .running && model.muted ? "Monitor muted." : model.status)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.microphoneAuthorization.requiresSystemSettings {
                    Button("Open Microphone Privacy Settings…", action: openMicrophoneSettings)
                        .buttonStyle(.link)
                }
            }
            Spacer(minLength: 4)
            Label(model.phase.rawValue, systemImage: statusIcon)
                .labelStyle(.titleAndIcon)
                .font(.callout)
                .foregroundStyle(statusColor)
        }
    }

    private var statusIcon: String {
        switch model.phase {
        case .running: model.muted ? "speaker.slash" : "checkmark.circle.fill"
        case .failed: "exclamationmark.circle"
        case .suspended: "pause.circle"
        case .stopped: "circle"
        default: "arrow.trianglehead.clockwise"
        }
    }

    private var statusColor: Color {
        switch model.phase {
        case .running: model.muted ? .secondary : .green
        case .failed, .suspended: .orange
        default: .secondary
        }
    }

    private func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

    private func devicePicker(output: Bool) -> some View {
        let uid = output ? model.configuration.outputUID : model.configuration.inputUID
        let devices = model.devices.filter { output ? $0.selectableOutput : $0.inputCount > 0 }
        return Picker(output ? "Output device" : "Input device",
                      selection: Binding(get: { output ? model.configuration.outputUID : model.configuration.inputUID },
                                         set: output ? model.selectOutput : model.selectInput)) {
            Text(devices.isEmpty ? (output ? "No headphone or external output" : "No input devices") : "Select…")
                .tag("")
            if !uid.isEmpty && !devices.contains(where: { $0.uid == uid }) {
                Text("Saved device unavailable").tag(uid)
            }
            ForEach(devices) { device in
                Text(device.name).tag(device.uid)
            }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SignalMeters: View {
    let model: MonitorModel
    let active: Bool
    /// Meter cadence (25 Hz). The audio callback is unaffected; it only publishes atomics.
    static let interval = Duration.milliseconds(40)
    @State private var snapshot: STSnapshot?
    @State private var shown: MeterReading?
    @State private var monitorClipping = false

    /// Meter values at display resolution (0.5 dB), used to skip redundant redraws.
    private struct MeterReading: Equatable {
        let levels: [Int]
        let hasOutput: Bool

        init?(_ snapshot: STSnapshot?) {
            guard let snapshot else { return nil }
            levels = [snapshot.inputRMS, snapshot.inputPeak, snapshot.outputRMS, snapshot.outputPeak].map {
                DiagnosticReport.decibels($0).map { Int(($0 * 2).rounded()) } ?? Int.min
            }
            hasOutput = snapshot.outputFrames > 0
        }
    }

    var body: some View {
        VStack(spacing: 9) {
            meter("Mic input", rms: snapshot?.inputRMS, peak: snapshot?.inputPeak) {
                StableText((snapshot?.inputPeak ?? 0) >= 1 ? "Full scale" : "", template: "Full scale")
                    .foregroundStyle(.orange)
            }

            meter("Monitor output", rms: snapshot?.outputRMS, peak: snapshot?.outputPeak,
                  clipping: monitorClipping) {
                StableText(monitorClipping ? "Clipping" : "", template: "Clipping")
                    .foregroundStyle(.orange)
                StableText(headroomText, template: "Headroom 188.8 dB")
                    .foregroundStyle(.secondary)
                    .help("Distance from the monitor output peak to 0 dBFS")
            }
        }
        .task(id: active) {
            guard active else {
                snapshot = nil
                shown = nil
                monitorClipping = false
                return
            }
            var lastClips = model.meterSnapshot()?.outputClips ?? 0
            var clipUntil: ContinuousClock.Instant?
            while !Task.isCancelled {
                let current = model.meterSnapshot()
                if let count = current?.outputClips, count > lastClips {
                    clipUntil = .now + .milliseconds(1200)
                }
                lastClips = current?.outputClips ?? 0
                let clipping = clipUntil.map { $0 > .now } ?? false
                if monitorClipping != clipping { monitorClipping = clipping }
                // Redraw only when the meters would visibly change: SwiftUI layout
                // dominates the app's CPU use while the window is visible.
                let reading = MeterReading(current)
                if reading != shown {
                    shown = reading
                    snapshot = current
                }
                do { try await Task.sleep(for: SignalMeters.interval) } catch { return }
            }
        }
    }

    private var headroomText: String {
        guard let snapshot, snapshot.outputFrames > 0 else { return "Headroom —" }
        guard let headroom = DiagnosticReport.outputHeadroom(snapshot.outputPeak) else { return "Headroom ∞ dB" }
        return String(format: "Headroom %.1f dB", headroom)
    }

    private func meter<Detail: View>(_ title: String, rms: Float?, peak: Float?, clipping: Bool = false,
                                     @ViewBuilder detail: () -> Detail) -> some View {
        let rmsDB = rms.flatMap(DiagnosticReport.decibels)
        let peakDB = peak.flatMap(DiagnosticReport.decibels)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                detail()
                    .font(.caption)
                    .monospacedDigit()
                StableText(peakDB.map { String(format: "%.1f dBFS", $0) } ?? "−∞ dBFS", template: "−188.8 dBFS")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Peak")
                    .accessibilityValue(peakDB.map { String(format: "%.1f dBFS", $0) } ?? "Silence")
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(clipping || (peakDB ?? -90) >= 0 ? .orange : Color.accentColor)
                        .frame(width: geometry.size.width * fraction(rmsDB))
                    if let peakDB {
                        Rectangle().fill(.primary.opacity(0.64))
                            .frame(width: 2)
                            .offset(x: max(0, (geometry.size.width - 2) * fraction(peakDB)))
                    }
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
        }
    }

    private func fraction(_ decibels: Double?) -> Double { max(0, min(1, ((decibels ?? -60) + 60) / 60)) }
}

/// Text whose changes never resize its container. The template reserves the
/// largest expected width; the live string is drawn in an overlay. Without this,
/// every meter text change re-measured the whole scroll view (Time Profiler:
/// ~40 % of main-thread samples in ScrollView sizeThatFits).
private struct StableText: View {
    let text: String
    let template: String

    init(_ text: String, template: String) {
        self.text = text
        self.template = template
    }

    var body: some View {
        Text(template)
            .hidden()
            .overlay(alignment: .trailing) {
                Text(text).lineLimit(1).fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityHidden(text.isEmpty)
    }
}

private struct DiagnosticsView: View {
    @ObservedObject var model: MonitorModel
    let visible: Bool
    @State private var report: DiagnosticReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let report {
                Text(report.clockSynchronization ?? "Start monitoring to inspect the active route.")
                    .foregroundStyle(.secondary)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 5) {
                    if let input = report.input { row("Input", deviceText(input)) }
                    if let output = report.output { row("Output", deviceText(output)) }
                    row("Callback buffer", report.callbackBufferFrames.map { "\($0) frames" } ?? "—")
                    row("Latency estimate", report.estimatedLatencyMs.map { String(format: "%.2f ms", $0) } ?? "—")
                    row("Monitoring time", Duration.seconds(report.sessionDurationSeconds).formatted(.time(pattern: .hourMinuteSecond)))
                    row("Callbacks", report.counters.callbacks.formatted())
                    row("Frames in / out", "\(report.counters.inputFrames.formatted()) / \(report.counters.outputFrames.formatted())")
                    row("Mic full-scale samples", report.counters.inputClips.formatted())
                    row("Monitor clipped samples", report.counters.outputClips.formatted())
                    row("Mic RMS / peak", "\(levelText(report.rmsDBFS)) / \(levelText(report.peakDBFS))")
                    row("Monitor RMS / peak", "\(levelText(report.outputRMSDBFS)) / \(levelText(report.outputPeakDBFS))")
                    row("Monitor headroom", report.outputHeadroomDB.map { String(format: "%.1f dB", $0) } ?? "—")
                    row("Underruns / Overruns", "\(report.counters.underruns) / \(report.counters.overruns)")
                    row("Timestamp gaps / Overloads",
                        "\(report.counters.timestampGaps) / " + (report.overloadObservationSupported == true
                         ? String(report.counters.overloadNotifications) : "—"))
                    row("Reconnections / Restarts", "\(report.counters.reconnections) / \(report.counters.restarts)")
                    row("Invalid samples / Layout faults", "\(report.counters.invalidSamples) / \(report.counters.layoutFaults)")
                }
                if let note = report.bufferNote { Text(note).foregroundStyle(.secondary) }
            }
            Button("Export Diagnostics…") { model.report().saveInteractively() }
        }
        .font(.callout)
        .task(id: "\(visible)-\(model.phase.rawValue)") {
            guard visible else { return }
            repeat {
                report = model.report()
                guard model.phase == .running else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().textSelection(.enabled)
        }
    }

    private func levelText(_ db: Double?) -> String {
        db.map { String(format: "%.1f dBFS", $0) } ?? "—"
    }

    private func deviceText(_ endpoint: DeviceDetails) -> String {
        let nominal = endpoint.rate.map { String(format: "%.0f Hz nominal", $0) }
        let actual = endpoint.actualRate.map { String(format: "%.1f Hz actual", $0) }
        return ([endpoint.name] + [nominal, actual].compactMap { $0 }).joined(separator: " · ")
    }
}

private struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.onVisibility = { newValue in
            if visible != newValue { visible = newValue }
        }
        view.refresh()
    }

    final class Probe: NSView {
        var onVisibility: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(refresh),
                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
                center.addObserver(self, selector: #selector(closing),
                                   name: NSWindow.willCloseNotification, object: window)
            }
            refresh()
        }

        @objc func refresh() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onVisibility?(self.window?.occlusionState.contains(.visible) == true)
            }
        }

        @objc private func closing() { onVisibility?(false) }
    }
}
