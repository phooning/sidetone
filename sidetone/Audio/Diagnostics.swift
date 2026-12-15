import AppKit
import os
import UniformTypeIdentifiers

extension DiagnosticReport {
    /// Writes the report only to a location the user picks. Nothing is sent anywhere.
    func saveInteractively() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Sidetone Diagnostics.json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try jsonData().write(to: url, options: .atomic)
                diagnosticsLog.info("Exported diagnostic report")
            } catch {
                diagnosticsLog.error("Couldn’t export diagnostic report: \(error.localizedDescription, privacy: .public)")
                NSAlert(error: error).runModal()
            }
        }
    }
}
