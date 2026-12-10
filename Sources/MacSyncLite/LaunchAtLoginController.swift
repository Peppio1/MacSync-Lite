import AppKit
import ServiceManagement
import SwiftUI

/// Login registration belongs to macOS, not UserDefaults. Reading the real
/// SMAppService status keeps the checkbox truthful even when the user changes
/// the setting directly in System Settings.
@MainActor
final class LaunchAtLoginController: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var requiresApproval = false
    @Published private(set) var isAvailable = true
    @Published private(set) var statusMessage = "Avvio al login non configurato"

    private let previewOnly:Bool
    private var installed:Bool {
        let path=Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory()+"/Applications/")
    }
    init(previewOnly: Bool = false) {
        self.previewOnly=previewOnly
        if previewOnly { statusMessage = "Avvio al login disattivato — dati dimostrativi"; return }
        refresh()
    }

    func refresh() {
        guard !previewOnly else{return}
        // SwiftPM executable (swift run) is not a packaged app and should
        // never be registered as a login item. Test inside MacSync-Lite.app.
        guard Bundle.main.bundleURL.pathExtension.lowercased() == "app",
              Bundle.main.bundleIdentifier != nil else {
            enabled = false
            requiresApproval = false
            isAvailable = false
            statusMessage = "Disponibile soltanto avviando MacSync-Lite.app"
            return
        }
        isAvailable = true
        switch SMAppService.mainApp.status {
        case .enabled:
            enabled = true
            requiresApproval = false
            statusMessage = installed ? "Registrazione attiva in macOS. Avvio al login dell’utente." : "Registrazione attiva, ma app fuori da Applicazioni. Spostala in Applicazioni e verifica la registrazione."
        case .requiresApproval:
            enabled = false
            requiresApproval = true
            statusMessage = "Autorizzazione necessaria in Impostazioni di Sistema > Elementi login"
        case .notRegistered:
            enabled = false
            requiresApproval = false
            isAvailable=installed
            statusMessage = installed ? "Avvio automatico al login disattivato" : "Installa MacSync-Lite in Applicazioni prima di abilitare l’avvio al login."
        case .notFound:
            enabled = false
            requiresApproval = false
            isAvailable = Bundle.main.bundleURL.path.hasPrefix("/Applications/") || Bundle.main.bundleURL.path.hasPrefix(NSHomeDirectory() + "/Applications/")
            statusMessage = isAvailable ? "Registrazione da verificare: prova ad attivare oppure apri Elementi login" : "App non registrabile da questa posizione; spostala in Applicazioni"
        @unknown default:
            enabled = false
            requiresApproval = false
            statusMessage = "Stato avvio al login sconosciuto: verifica Impostazioni di Sistema"
        }
    }

    func setEnabled(_ shouldEnable: Bool) {
        guard !previewOnly else{return}
        refresh()
        guard isAvailable, !shouldEnable || installed else {
            return
        }
        let service = SMAppService.mainApp
        do {
            if shouldEnable {
                if service.status != .enabled { try service.register() }
            } else if service.status != .notRegistered {
                try service.unregister()
            }
            refresh()
        } catch {
            // Never show a success checkmark on failure; the OS is the
            // source of truth and System Settings may override this switch.
            refresh()
            let detail = error as NSError
            statusMessage = "Modifica non riuscita: \(detail.domain) [\(detail.code)] — \(error.localizedDescription)"
        }
    }

    /// Explicit repair only: never override a system/user denial silently.
    func repairRegistration() {
        guard !previewOnly else{return}
        refresh()
        guard installed else{
            statusMessage="Sposta MacSync-Lite.app in Applicazioni e riaprila prima di riparare la registrazione."
            return
        }
        let service=SMAppService.mainApp
        if service.status == .requiresApproval {
            openSystemSettings();return
        }
        do {
            if service.status == .enabled {try service.unregister()}
            if service.status != .enabled {try service.register()}
            refresh()
            if requiresApproval {openSystemSettings()}
        } catch {
            refresh()
            let detail=error as NSError
            statusMessage="Riparazione non riuscita: \(detail.domain) [\(detail.code)] — \(error.localizedDescription)"
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
