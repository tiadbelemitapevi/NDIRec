import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isAnyRecording else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Há gravações em andamento"
        alert.informativeText = "Parar todas as gravações e fechar o NDI Rec? Os arquivos serão finalizados antes de sair."
        alert.addButton(withTitle: "Parar e sair")
        alert.addButton(withTitle: "Cancelar")
        alert.alertStyle = .critical
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        model.stopAll {
            // dá tempo para o NDI Record (nativo) fechar os arquivos
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}

@main
struct NDIRecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("NDI Rec", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 800, minHeight: 500)
                .preferredColorScheme(.dark)
                .onAppear {
                    delegate.model = model
                    model.boot()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
