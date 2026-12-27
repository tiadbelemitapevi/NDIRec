import SwiftUI
import AppKit
import QuartzCore

// MARK: - Hospeda a AVSampleBufferDisplayLayer do slot

final class LayerHostView: NSView {
    let hosted: CALayer

    init(hosted: CALayer) {
        self.hosted = hosted
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(hosted)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) não usado") }

    func reattach() {
        if hosted.superlayer !== layer {
            layer?.addSublayer(hosted)
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        guard hosted.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.frame = bounds
        CATransaction.commit()
    }
}

struct PreviewLayerView: NSViewRepresentable {
    let sink: PreviewSink
    func makeNSView(context: Context) -> LayerHostView { LayerHostView(hosted: sink.layer) }
    func updateNSView(_ v: LayerHostView, context: Context) { v.reattach() }
}

// MARK: - Medidores (Canvas: barato de redesenhar)

struct AudioMetersView: View {
    @ObservedObject var meter: MeterState
    var maxBars = 16
    var barWidth: CGFloat = 4

    var body: some View {
        let levels = Array(meter.levels.prefix(maxBars))
        Canvas { ctx, size in
            guard !levels.isEmpty else { return }
            let gap: CGFloat = 1
            let w = max(2, (size.width - gap * CGFloat(levels.count - 1)) / CGFloat(levels.count))
            for (i, l) in levels.enumerated() {
                let x = CGFloat(i) * (w + gap)
                ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)),
                         with: .color(Color.black.opacity(0.45)))
                let db = 20 * log10(max(Double(l), 1e-6))
                let n = CGFloat(min(1, max(0, (db + 60) / 60)))
                let h = size.height * n
                let color: Color = db > -3 ? .red : (db > -12 ? .yellow : .green)
                ctx.fill(Path(CGRect(x: x, y: size.height - h, width: w, height: h)), with: .color(color))
            }
        }
        .frame(width: CGFloat(levels.count) * (barWidth + 1))
        .allowsHitTesting(false)
    }
}

// MARK: - Quadro do multiview

struct TileSizeOption: Identifiable {
    let w: Int, h: Int, title: String
    var id: String { "\(w)x\(h)" }
    static let all = [
        TileSizeOption(w: 1, h: 1, title: "Normal (1×1)"),
        TileSizeOption(w: 2, h: 1, title: "Largo (2×1)"),
        TileSizeOption(w: 2, h: 2, title: "Grande (2×2)"),
        TileSizeOption(w: 3, h: 3, title: "Maior (3×3)"),
        TileSizeOption(w: 4, h: 4, title: "Máximo (4×4)"),
    ]
}

struct SlotTileView: View {
    @ObservedObject var engine: SlotEngine
    @ObservedObject var finder: SourceFinder
    @EnvironmentObject var model: AppModel
    var isFocused: Bool
    var onEdit: () -> Void
    var onToggleFocus: () -> Void
    @State private var hovering = false
    @State private var confirmStop = false

    private var c: SlotConfig { engine.config }
    private var listening: Bool { model.monitoredSlot == engine.id }
    private var showInfo: Bool { hovering || model.config.alwaysShowTileInfo }

    var body: some View {
        ZStack {
            PreviewLayerView(sink: engine.preview)
            if !engine.rt.signal.showsPicture { placeholder }
        }
        .overlay(alignment: .topLeading) { nameLabel.padding(5) }
        .overlay(alignment: .topTrailing) { badges.padding(5) }
        .overlay(alignment: .leading) {
            AudioMetersView(meter: engine.meter)
                .padding(.vertical, 34)
                .padding(.leading, 4)
        }
        .overlay(alignment: .bottom) {
            if showInfo {
                controlBar
            } else if let err = engine.lastError {
                HStack {
                    errorPill(err)
                    Spacer(minLength: 0)
                }
                .padding(5)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(engine.isRecording ? Color.red : (listening ? Color.green : Color.white.opacity(0.10)),
                              lineWidth: engine.isRecording || listening ? 3 : 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { onToggleFocus() }
        .contextMenu { contextItems }
        .alert("Parar a gravação de \(c.name)?", isPresented: $confirmStop) {
            Button("Parar", role: .destructive) { model.stopRecording(engine) }
            Button("Continuar gravando", role: .cancel) {}
        } message: {
            Text("O arquivo será finalizado. Os outros quadros continuam gravando.")
        }
    }

    // MARK: Partes

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 8) {
            if c.sourceName.isEmpty {
                Image(systemName: "video.badge.plus").font(.system(size: 26))
                sourceMenu(title: "Escolher fonte NDI")
            } else {
                Image(systemName: "antenna.radiowaves.left.and.right.slash").font(.system(size: 22))
                Text(engine.rt.unsupported ?? (engine.rt.signal == .connecting ? "Conectando…" : "Sem sinal"))
                    .font(.system(size: 12, weight: .semibold))
                Text(c.sourceName).font(.system(size: 10)).lineLimit(1)
                sourceMenu(title: "Trocar fonte")
            }
        }
        .foregroundStyle(Color.white.opacity(0.65))
        .padding(8)
    }

    /// Itens do menu de fontes (usado no canto do quadro, no quadro sem sinal e no botão direito).
    @ViewBuilder private var sourceMenuItems: some View {
        if engine.isRecording {
            Text("Gravando: a nova fonte entra quando esta gravação parar")
            Divider()
        }
        if finder.sources.isEmpty {
            Text("Nenhuma fonte NDI encontrada na rede")
        }
        ForEach(finder.sources, id: \.self) { s in
            Button {
                model.setSource(engine.id, s)
            } label: {
                if s == c.sourceName { Label(s, systemImage: "checkmark") } else { Text(s) }
            }
        }
        if !c.sourceName.isEmpty && !finder.sources.contains(c.sourceName) {
            Text("\(c.sourceName) (fora do ar)")
        }
        Divider()
        Button("Nenhuma fonte") { model.setSource(engine.id, "") }
        Button("Mais opções…", action: onEdit)
    }

    private func sourceMenu(title: String) -> some View {
        Menu {
            sourceMenuItems
        } label: {
            Label(title, systemImage: "list.bullet")
        }
        .fixedSize()
    }

    /// Troca rápida de fonte: aparece no canto, sob o nome, ao passar o mouse.
    private var quickSourceMenu: some View {
        Menu {
            sourceMenuItems
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.left.arrow.right")
                Text(c.sourceName.isEmpty ? "Escolher fonte" : c.sourceName).lineLimit(1)
            }
            .font(.system(size: 10, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .frame(maxWidth: 260, alignment: .leading)
        .help("Trocar a fonte NDI deste quadro")
    }

    private var nameLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(c.name).font(.system(size: 12, weight: .bold))
            if hovering {
                quickSourceMenu
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.6)))
        .foregroundStyle(Color.white)
    }

    @ViewBuilder private var badges: some View {
        HStack(spacing: 4) {
            if listening {
                Image(systemName: "headphones")
                    .font(.system(size: 11, weight: .bold))
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.green.opacity(0.85)))
            }
            if engine.isRecording, let start = engine.recordStart {
                let rehearsal = engine.isRehearsal
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    HStack(spacing: 4) {
                        Circle().fill(Color.white).frame(width: 7, height: 7)
                        Text("\(rehearsal ? "ENSAIO" : "REC") \(formatDuration(ctx.date.timeIntervalSince(start)))")
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(rehearsal ? Color.orange : Color.red))
                }
            } else {
                Text(c.mode == .record ? c.format.shortLabel : "SÓ EXIBE")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.55)))
            }
        }
        .foregroundStyle(Color.white)
    }

    private var infoLine: String {
        var parts = [engine.rt.video.description]
        let picture = engine.rt.signal.showsPicture
        if engine.rt.signal == .frozen { parts.append("imagem parada") }
        if !engine.rt.fullBandwidth && picture { parts.append("proxy") }
        if engine.rt.audioChannels > 0 {
            parts.append("\(engine.rt.audioChannels) canais \(engine.rt.audioRate / 1000) kHz")
        } else if picture {
            parts.append("sem áudio")
        }
        if let hw = engine.rt.encoderHW, engine.isRecording { parts.append(hw ? "encoder HW" : "encoder SW") }
        if engine.isRecording && engine.rt.repeatedFrames > 0 {
            parts.append("\(engine.rt.repeatedFrames) quadros repetidos (fonte parada)")
        }
        let shared = ReceiverHub.shared.sharedCount(engine.activeSource)
        if shared > 1 { parts.append("fonte compartilhada ×\(shared)") }
        return parts.joined(separator: " · ")
    }

    private var controlBar: some View {
        HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(infoLine).font(.system(size: 10).monospacedDigit())
                if c.mode == .record && !c.sourceName.isEmpty {
                    let r = model.bestSlotMbps(engine)
                    let live = engine.isRecording && engine.measuredMbps != nil
                    Text(String(format: "%@ · %@ %.0f Mbps · %.0f GB/h%@", c.format.shortLabel,
                                live ? "medido" : (r.measured ? "medido antes" : "≈"),
                                r.mbps, Estimator.gbPerHour(r.mbps),
                                model.destinationRoots(for: c).count > 1 ? " por destino" : ""))
                        .font(.system(size: 10).monospacedDigit()).opacity(0.75)
                        .help(live ? "Taxa real: crescimento dos arquivos nos últimos 20 s"
                                   : (r.measured ? "Medido numa gravação anterior com o mesmo formato e resolução"
                                                 : "Estimativa pelas tabelas de ProRes/NDI"))
                }
                if engine.rt.encDropped > 0 {
                    Text("\(engine.rt.encDropped) quadros descartados").font(.system(size: 10)).foregroundStyle(Color.orange)
                }
                if let err = engine.lastError { errorPill(err) }
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            if model.canRecord(engine) {
                Button {
                    if engine.isRecording { confirmStop = true } else { model.startRecording(engine) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: engine.isRecording ? "stop.fill" : "circle.fill")
                        Text(engine.isRecording ? "Parar" : "Gravar")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(engine.isRecording ? Color.red : Color.black.opacity(0.6)))
                    .foregroundStyle(engine.isRecording ? Color.white : Color.red)
                }
                .buttonStyle(.plain)
                .help(engine.isRecording ? "Parar a gravação deste quadro" : "Gravar só este quadro")
            }
            iconButton(listening ? "headphones.circle.fill" : "headphones",
                       help: listening ? "Parar de ouvir" : "Ouvir o áudio desta fonte",
                       active: listening) { model.toggleMonitor(engine.id) }
            iconButton(isFocused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       help: isFocused ? "Voltar ao multiview (Esc)" : "Ampliar este quadro",
                       active: false) { onToggleFocus() }
            iconButton("gearshape.fill", help: "Configurar este quadro", active: false) { onEdit() }
        }
        .foregroundStyle(Color.white)
        .padding(6)
        .background(LinearGradient(colors: [.clear, Color.black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
    }

    private func iconButton(_ icon: String, help: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(active ? Color.green.opacity(0.8) : Color.black.opacity(0.6)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func errorPill(_ err: String) -> some View {
        HStack(spacing: 4) {
            Text(err)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(2)
            Button {
                engine.lastError = nil
            } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .help("Fechar esta mensagem")
        }
        .padding(.leading, 6).padding(.trailing, 3).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(err.hasPrefix("Aviso") ? Color.orange.opacity(0.85) : Color.red.opacity(0.9)))
        .foregroundStyle(Color.white)
    }

    @ViewBuilder private var contextItems: some View {
        Menu("Fonte NDI") {
            sourceMenuItems
        }
        Menu("Tamanho do quadro") {
            ForEach(TileSizeOption.all) { o in
                Button {
                    model.setSpan(engine.id, w: o.w, h: o.h)
                } label: {
                    if o.w == c.spanW && o.h == c.spanH { Label(o.title, systemImage: "checkmark") } else { Text(o.title) }
                }
            }
        }
        Divider()
        if model.canRecord(engine) {
            Button(engine.isRecording ? "Parar gravação" : "Iniciar gravação") {
                if engine.isRecording { confirmStop = true } else { model.startRecording(engine) }
            }
        }
        Button(listening ? "Parar de ouvir" : "Ouvir áudio") { model.toggleMonitor(engine.id) }
        Button(isFocused ? "Voltar ao multiview" : "Ampliar este quadro") { onToggleFocus() }
        Button("Configurar…", action: onEdit)
        Divider()
        Button("Ocultar do multiview") { model.setVisible(engine.id, false) }
    }
}
