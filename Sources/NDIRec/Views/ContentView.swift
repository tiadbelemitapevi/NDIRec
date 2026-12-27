import SwiftUI
import AppKit

struct EditingSlot: Identifiable {
    var config: SlotConfig
    var isNew: Bool
    var id: UUID { config.id }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var win = WindowController()
    @State private var editing: EditingSlot?
    @State private var showSettings = false
    @State private var confirmStartAll = false
    @State private var confirmStopAll = false
    @State private var focused: UUID?
    @State private var showRehearsalSetup = false
    @State private var showConversions = false

    private var immersive: Bool { model.config.immersive }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            if immersive {
                grid.ignoresSafeArea()
                VStack(spacing: 0) {
                    topBar.onHover { win.pointerInBars = $0 }
                    AlertsView(store: model.statsStore, criticalOnly: false).padding(.top, 6)
                    Spacer(minLength: 0)
                    BottomBarView(stats: model.statsStore).onHover { win.pointerInBars = $0 }
                }
                .ignoresSafeArea()
                .opacity(win.barsShown ? 1 : 0)
                .allowsHitTesting(win.barsShown)
                .animation(.easeInOut(duration: 0.18), value: win.barsShown)
                if !win.barsShown {
                    AlertsView(store: model.statsStore, criticalOnly: true)
                        .padding(.top, 10)
                }
            } else {
                VStack(spacing: 0) {
                    topBar
                    grid.padding(2)
                        .overlay(alignment: .top) {
                            AlertsView(store: model.statsStore, criticalOnly: false).padding(.top, 6)
                        }
                    BottomBarView(stats: model.statsStore)
                }
                .ignoresSafeArea()
            }
        }
        .background(WindowAccessor { w in
            win.attach(w)
            win.immersive = model.config.immersive
        })
        .background(shortcuts)
        .onChange(of: model.config.immersive) { win.immersive = $0 }
        .onExitCommand {
            if focused != nil { focused = nil } else if immersive { model.setImmersive(false) }
        }
        .sheet(item: $editing) { e in
            SlotSettingsView(draft: e.config, isNew: e.isNew, finder: model.finder)
                .environmentObject(model)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(draft: model.config).environmentObject(model)
        }
        .sheet(isPresented: $showRehearsalSetup) {
            RehearsalSetupView().environmentObject(model)
        }
        .background(RehearsalReportHost(rehearsal: model.rehearsal))
        .alert("Pouco espaço previsto", isPresented: $confirmStartAll) {
            Button("Gravar mesmo assim", role: .destructive) { model.startAll() }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Pela previsão, um dos discos enche em \(formatHoursMinutes(model.forecastMinRemaining)). Deseja iniciar todas as gravações?")
        }
        .alert("Configurações", isPresented: Binding(get: { model.configNotice != nil },
                                                     set: { if !$0 { model.configNotice = nil } })) {
            Button("OK", role: .cancel) { model.configNotice = nil }
        } message: {
            Text(model.configNotice ?? "")
        }
        .alert("Parar todas as gravações?", isPresented: $confirmStopAll) {
            Button("Parar todas", role: .destructive) { model.stopAll() }
            Button("Cancelar", role: .cancel) {}
        }
        .alert("Gravações NDI nativas ainda rodando",
               isPresented: Binding(get: { !model.orphanPIDs.isEmpty },
                                    set: { if !$0 { model.dismissOrphans() } })) {
            Button("Finalizar gravações", role: .destructive) { model.stopOrphans() }
            Button("Deixar rodando", role: .cancel) { model.dismissOrphans() }
        } message: {
            Text("Há \(model.orphanPIDs.count) gravação(ões) NDI nativa(s) de uma sessão anterior do NDI Rec que continuam gravando. Deseja finalizá-las?")
        }
    }

    // MARK: Grade

    private var grid: some View {
        MultiviewGrid(focused: $focused) { slot in
            let current = model.config.slots.first { $0.id == slot.id } ?? slot
            editing = EditingSlot(config: current, isNew: false)
        }
    }

    // MARK: Ações

    private func startAllTapped() {
        if model.forecastMinRemaining < 30 * 60 { confirmStartAll = true } else { model.startAll() }
    }

    private func addSource() {
        editing = EditingSlot(config: SlotConfig(name: model.nextSlotName()), isNew: true)
    }

    /// Atalhos de teclado (botões invisíveis, fora do ViewThatFits para não duplicar).
    private var shortcuts: some View {
        Group {
            Button("") { startAllTapped() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button("") { if model.recordingCount > 0 { confirmStopAll = true } }.keyboardShortcut(".", modifiers: [.command, .shift])
            Button("") { model.setImmersive(!immersive) }.keyboardShortcut("b", modifiers: .command)
            Button("") { win.toggleFullScreen() }.keyboardShortcut("f", modifiers: [.command, .control])
            Button("") { if model.config.slots.count < 16 { addSource() } }.keyboardShortcut("n", modifiers: .command)
            Button("") { showSettings = true }.keyboardShortcut(",", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

    // MARK: Barra superior

    private var topBar: some View {
        HStack(spacing: 8) {
            // espaço para os botões fechar/minimizar/ampliar da janela
            Color.clear.frame(width: win.isFullScreen ? 0 : 66, height: 1)

            recordToggle

            if model.recordingCount > 0 && !model.rehearsal.isActive {
                HStack(spacing: 5) {
                    Circle().fill(Color.red).frame(width: 9, height: 9)
                    Text("\(model.recordingCount) gravando").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Color.white)
            }
            RehearsalIndicator(rehearsal: model.rehearsal)

            Spacer(minLength: 8)

            ViewThatFits(in: .horizontal) {
                rightControls(showLabels: true)
                rightControls(showLabels: false)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(Color(white: 0.09).opacity(immersive ? 0.9 : 1))
        .popover(isPresented: $showConversions, arrowEdge: .bottom) {
            ConversionsView(manager: model.converter).environmentObject(model)
        }
    }

    /// Um botão só: "Gravar todos" vira "Parar todos" enquanto há gravação.
    @ViewBuilder private var recordToggle: some View {
        let recording = model.recordingCount > 0
        if model.rehearsal.isActive {
            BarButton(title: "Ensaio em andamento", icon: "checkmark.seal", tint: .orange) {}
                .disabled(true)
        } else if recording {
            BarButton(title: "Parar todos", icon: "stop.fill", tint: Color(white: 0.28)) { confirmStopAll = true }
                .help("Parar todas as gravações (⇧⌘.)")
        } else {
            BarButton(title: "Gravar todos", icon: "record.circle.fill", tint: .red) { startAllTapped() }
                .disabled(model.armedCount == 0 || model.capacityTest.isRunning)
                .help(model.capacityTest.isRunning ? "Aguarde o teste de capacidade terminar" : "Gravar todos os quadros prontos (⇧⌘R)")
        }
    }

    private func rightControls(showLabels: Bool) -> some View {
        HStack(spacing: 6) {
            layoutMenu(showLabel: showLabels)
            BarButton(title: "Adicionar fonte", icon: "plus.rectangle.on.rectangle", showLabel: showLabels) { addSource() }
                .disabled(model.config.slots.count >= 16)
            RehearsalButton(rehearsal: model.rehearsal, showLabel: showLabels) { showRehearsalSetup = true }
            ConversionsButton(manager: model.converter, showLabel: showLabels) { showConversions.toggle() }
            if focused != nil {
                BarButton(title: "Voltar ao multiview", icon: "square.grid.2x2", showLabel: showLabels) { focused = nil }
            }
            BarButton(title: immersive ? "Fixar barras" : "Ocultar barras",
                      icon: immersive ? "pin.fill" : "rectangle.expand.vertical", showLabel: showLabels) {
                model.setImmersive(!immersive)
            }
            BarButton(title: win.isFullScreen ? "Sair da tela cheia" : "Tela cheia",
                      icon: win.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      showLabel: showLabels) {
                win.toggleFullScreen()
            }
            BarButton(title: "Configurações", icon: "gearshape", showLabel: showLabels) { showSettings = true }
        }
    }

    private func layoutMenu(showLabel: Bool) -> some View {
        Menu {
            Section("Modelos prontos") {
                ForEach(AppModel.LayoutPreset.allCases) { p in
                    Button { model.applyPreset(p) } label: { Label(p.title, systemImage: p.icon) }
                }
            }
            Section("Colunas da grade") {
                Picker("Colunas", selection: Binding(get: { model.config.autoColumns ? 0 : model.config.columns },
                                                     set: { model.setColumns($0) })) {
                    Text("Automático (ocupa o máximo da tela)").tag(0)
                    ForEach(1...6, id: \.self) { n in Text(n == 1 ? "1 coluna" : "\(n) colunas").tag(n) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            let hidden = model.config.slots.filter { !$0.visible }
            if !hidden.isEmpty {
                Section("Quadros ocultos") {
                    ForEach(hidden) { s in
                        Button("Mostrar \(s.name)") { model.setVisible(s.id, true) }
                    }
                }
            }
            Section("Dicas") {
                Text("Tamanho de um quadro: botão direito nele › Tamanho")
                Text("Trocar de lugar: arraste um quadro sobre outro")
                Text("Ampliar: clique duplo no quadro (Esc volta)")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.grid.3x3")
                if showLabel { Text(model.config.autoColumns ? "Layout · auto" : "Layout · \(model.config.columns) col.") }
            }
            .font(.system(size: 12, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.09)))
        .fixedSize()
        .help("Escolher o layout do multiview")
    }
}

// MARK: - Alertas

struct AlertsView: View {
    @ObservedObject var store: StatsStore
    @EnvironmentObject var model: AppModel
    let criticalOnly: Bool

    var body: some View {
        let items = store.visibleAlerts.filter { !criticalOnly || $0.critical }
        VStack(spacing: 4) {
            if !criticalOnly && !model.runtimeOK {
                card(text: model.runtimeMessage, critical: true, onClose: nil)
            }
            ForEach(items) { a in
                card(text: a.text, critical: a.critical) { store.dismiss(a) }
            }
            if !criticalOnly && items.count > 1 {
                Button("Fechar todos os avisos (\(items.count))") { store.dismissAll() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.7)))
            }
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 12)
        .animation(.easeInOut(duration: 0.2), value: items)
    }

    private func closeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.black.opacity(0.25)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Fechar este aviso (volta se ficar mais grave)")
    }

    /// Cartão flutuante: fica por cima da imagem, sem empurrar nem redimensionar os quadros.
    private func card(text: String, critical: Bool, onClose: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
            Text(text).font(.system(size: 12, weight: .medium)).lineLimit(2)
            Spacer(minLength: 4)
            if let onClose { closeButton(onClose) }
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(critical ? Color.red.opacity(0.92) : Color.orange.opacity(0.92)))
        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
        .foregroundStyle(Color.white)
        .transition(.opacity)
    }
}

// MARK: - Barra inferior

struct BottomBarView: View {
    @ObservedObject var stats: StatsStore
    @EnvironmentObject var model: AppModel
    @State private var showMonitor = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(compact: false)
            row(compact: true)
        }
        .font(.system(size: 11).monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(white: 0.09).opacity(model.config.immersive ? 0.9 : 1))
        .foregroundStyle(Color.white)
        .popover(isPresented: $showMonitor, arrowEdge: .top) {
            SystemMonitorView(stats: stats).environmentObject(model)
        }
    }

    private func row(compact: Bool) -> some View {
        let s = stats.stats
        let t = s.tel
        return HStack(spacing: 12) {
            Text(s.forecastMode ? "PREVISÃO" : "GRAVANDO")
                .font(.system(size: 10, weight: .bold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(s.forecastMode ? Color.gray.opacity(0.35) : Color.red))
                .help(s.forecastMode ? "Previsão considerando todos os quadros prontos para gravar" : "Valores medidos das gravações em andamento")
            ForEach(s.volumes) { v in
                HStack(spacing: 4) {
                    Image(systemName: "internaldrive")
                    Text(compact
                         ? "\(v.name) \(formatHoursMinutes(v.remainingSec))"
                         : "\(v.name): \(formatBytes(v.freeBytes)) · \(v.measured ? "" : "≈ ")\(formatMBps(fromMbps: v.writeMbps)) · cabe \(formatHoursMinutes(v.remainingSec))")
                }
                .foregroundStyle(v.remainingSec < 3600 ? Color.orange : Color.white)
                .help("\(formatBytes(v.freeBytes)) livres agora. " + (v.measured
                      ? "Taxa medida: crescimento real dos arquivos (e queda do espaço livre, se outros apps gravam no mesmo disco)."
                      : "Taxa prevista para os quadros prontos para gravar."))
            }
            if s.volumes.isEmpty && !compact {
                Text("Nenhum quadro pronto para gravar").foregroundStyle(Color.gray)
            }
            Spacer(minLength: 8)
            if let id = model.monitoredSlot, let name = model.config.slots.first(where: { $0.id == id })?.name {
                Button {
                    model.toggleMonitor(id)
                } label: {
                    Label(compact ? name : "Ouvindo \(name)", systemImage: "headphones")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.green)
                .help("Clique para parar de ouvir")
            }
            Button {
                showMonitor.toggle()
            } label: {
                HStack(spacing: 10) {
                    CoreBarsView(cores: t.cores)
                    Text("CPU \(Int(s.systemCPU))%").foregroundStyle(s.systemCPU > 85 ? Color.orange : Color.white)
                    if !compact {
                        Text("app \(Int(s.appCPU.rounded()))%").opacity(0.75)
                    }
                    if let g = t.gpu {
                        Text("GPU \(Int(g))%").foregroundStyle(g > 90 ? Color.orange : Color.white)
                    }
                    if !compact && t.memTotal > 0 {
                        Text("Mem \(formatGB(t.memUsed))/\(formatGB(t.memTotal))")
                            .foregroundStyle(t.memPressure >= 2 ? Color.orange : Color.white)
                    }
                    let link = s.linkMbps > 0 ? s.linkMbps : 1000
                    let netShown = s.forecastMode ? s.networkForecastMbps : s.networkMbps
                    Text(compact ? "↓\(Int(s.networkMbps))" : "Rede ↓ \(formatMbps(s.networkMbps))\(s.forecastMode && s.networkForecastMbps > s.networkMbps + 1 ? " (gravando ≈ \(formatMbps(s.networkForecastMbps)))" : "")")
                        .foregroundStyle(netShown > 0.8 * link ? Color.orange : Color.white)
                    if s.proRes.streams > 0 {
                        Text("ProRes \(Int(s.proRes.load * 100))%").foregroundStyle(s.proRes.load > 1 ? Color.orange : Color.white)
                    }
                    if s.h26x.streams > 0 {
                        Text("H.26x \(Int(s.h26x.load * 100))%").foregroundStyle(s.h26x.load > 1 ? Color.orange : Color.white)
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(showMonitor ? 0.15 : 0.06)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Monitor do Mac medido a cada segundo: núcleos de eficiência (E) e desempenho (P), GPU, memória, rede e discos. Clique para ver os detalhes.")
            if !model.webURL.isEmpty && !compact {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.webURL, forType: .string)
                } label: {
                    Label(model.webURL, systemImage: "iphone")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.gray)
                .help("Controle pelo celular — clique para copiar o endereço")
            }
        }
    }
}

func formatGB(_ bytes: UInt64) -> String {
    let g = Double(bytes) / 1_073_741_824
    return g >= 10 ? "\(Int(g.rounded())) GB" : String(format: "%.1f GB", g).replacingOccurrences(of: ".", with: ",")
}

// MARK: - Grade do multiview

struct MultiviewGrid: View {
    @EnvironmentObject var model: AppModel
    @Binding var focused: UUID?
    var onEdit: (SlotConfig) -> Void

    private func visibleSlots() -> [SlotConfig] {
        if let f = focused, let s = model.config.slots.first(where: { $0.id == f }) { return [s] }
        return model.config.slots.filter(\.visible)
    }

    var body: some View {
        GeometryReader { geo in
            let slots = visibleSlots()
            let frames: [UUID: CGRect] = (focused != nil && slots.count == 1)
                ? [slots[0].id: CGRect(origin: .zero, size: geo.size)]
                : GridLayout.place(items: slots.map { (id: $0.id, w: $0.spanW, h: $0.spanH) },
                                   columns: model.config.autoColumns ? 0 : model.config.columns,
                                   size: geo.size, gap: 2)
            ZStack(alignment: .topLeading) {
                ForEach(slots) { s in
                    if let f = frames[s.id], let e = model.engine(s.id) {
                        SlotTileView(engine: e, finder: model.finder, isFocused: focused == s.id,
                                     onEdit: { onEdit(s) },
                                     onToggleFocus: { focused = (focused == s.id) ? nil : s.id })
                            .frame(width: f.width, height: f.height)
                            .draggable(s.id.uuidString)
                            .dropDestination(for: String.self) { items, _ in
                                guard let str = items.first, let src = UUID(uuidString: str) else { return false }
                                withAnimation(.easeInOut(duration: 0.2)) { model.moveSlot(src, before: s.id) }
                                return true
                            }
                            .offset(x: f.minX, y: f.minY)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }
}


// MARK: - Botões que observam objetos próprios

struct RehearsalButton: View {
    @ObservedObject var rehearsal: RehearsalController
    @EnvironmentObject var model: AppModel
    var showLabel: Bool
    let action: () -> Void

    var body: some View {
        BarButton(title: "Ensaio", icon: "checkmark.seal", showLabel: showLabel, action: action)
            .disabled(model.recordingCount > 0 || model.armedCount == 0 || rehearsal.isActive)
            .help("Grava alguns segundos em todos os quadros e confere se está tudo certo antes do evento")
    }
}

struct ConversionsButton: View {
    @ObservedObject var manager: ConversionManager
    var showLabel: Bool
    let action: () -> Void

    var body: some View {
        let active = manager.activeCount
        BarButton(title: active > 0 ? "Conversões (\(active))" : "Conversões",
                  icon: active > 0 ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath",
                  showLabel: showLabel,
                  tint: active > 0 ? Color.blue.opacity(0.7) : nil,
                  action: action)
            .help("Converter gravações NDI nativas para ProRes")
    }
}

/// Apresenta o relatório do ensaio quando ele termina.
struct RehearsalReportHost: View {
    @ObservedObject var rehearsal: RehearsalController

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(isPresented: $rehearsal.showReport) {
                RehearsalReportView(rehearsal: rehearsal)
            }
    }
}
