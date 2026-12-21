import SwiftUI
import AppKit

/// Controla a janela: tela cheia, botões do sistema e barras que se escondem sozinhas.
final class WindowController: ObservableObject {
    @Published private(set) var barsShown = true
    @Published private(set) var isFullScreen = false

    private weak var window: NSWindow?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var hideItem: DispatchWorkItem?
    private let hideDelay: TimeInterval = 2.5

    /// Ponteiro sobre as barras: não esconde.
    var pointerInBars = false {
        didSet { if !pointerInBars { scheduleHide() } }
    }

    /// Modo imersivo: imagens ocupam a janela e as barras aparecem ao mexer o mouse.
    var immersive = false {
        didSet {
            guard oldValue != immersive else { return }
            if immersive { setBars(true); scheduleHide() } else { hideItem?.cancel(); setBars(true) }
        }
    }

    func attach(_ w: NSWindow) {
        guard window !== w else { return }
        window = w
        w.acceptsMouseMovedEvents = true
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.backgroundColor = .black
        isFullScreen = w.styleMask.contains(.fullScreen)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown,
                                                              .scrollWheel, .keyDown]) { [weak self] e in
            self?.activity()
            return e
        }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: w, queue: .main) { [weak self] _ in
            self?.isFullScreen = true
        })
        observers.append(nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: w, queue: .main) { [weak self] _ in
            self?.isFullScreen = false
        })
    }

    deinit {
        if let m = monitor { NSEvent.removeMonitor(m) }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func toggleFullScreen() { window?.toggleFullScreen(nil) }

    private func activity() {
        guard immersive else { return }
        if !barsShown { setBars(true) }
        scheduleHide()
    }

    private func scheduleHide() {
        guard immersive else { return }
        hideItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.immersive else { return }
            // não esconde com o mouse nas barras, com janela de configuração aberta ou menu aberto
            if self.pointerInBars || self.window?.attachedSheet != nil
                || RunLoop.current.currentMode == .eventTracking {
                self.scheduleHide()
                return
            }
            self.setBars(false)
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hideItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: item)
    }

    private func setBars(_ v: Bool) {
        if barsShown != v { barsShown = v }
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window?.standardWindowButton(b)?.isHidden = !v
        }
    }
}

/// Dá acesso à NSWindow que hospeda a interface SwiftUI.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { if let w = v.window { onWindow(w) } }
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { if let w = v.window { onWindow(w) } }
    }
}

/// Botão padrão das barras: ícone + nome (nome some quando falta espaço).
struct BarButton: View {
    let title: String
    let icon: String
    var showLabel = true
    var tint: Color?
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                if showLabel { Text(title).lineLimit(1) }
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, showLabel ? 10 : 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(tint ?? Color.white.opacity(hover ? 0.18 : 0.09)))
            .foregroundStyle(Color.white)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(title)
    }
}
