import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Conversões

struct ConversionRow: View {
    @ObservedObject var job: ConversionJob
    let manager: ConversionManager

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon).foregroundStyle(color)
                Text(job.input.lastPathComponent).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer()
                if job.isActive {
                    Button("Cancelar") { manager.cancel(job) }.controlSize(.small)
                } else {
                    Button("Mostrar") { manager.reveal(job) }.controlSize(.small)
                }
            }
            if job.state == .running {
                ProgressView(value: job.progress)
            }
            Text("\(job.profile.label) · \(job.message)" + (job.automatic ? " · automática" : ""))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.vertical, 4)
    }

    private var icon: String {
        switch job.state {
        case .queued: return "clock"
        case .running: return "gearshape.2"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "minus.circle"
        }
    }

    private var color: Color {
        switch job.state {
        case .done: return .green
        case .failed: return .red
        case .running: return .blue
        default: return .secondary
        }
    }
}

struct ConversionsView: View {
    @ObservedObject var manager: ConversionManager
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Conversões NDI → ProRes").font(.headline)
                Spacer()
                Button("Converter arquivos…") { pickFiles() }
                    .disabled(ConversionManager.ffmpegPath == nil)
            }
            if ConversionManager.ffmpegPath == nil {
                Text("Conversor (FFmpeg) não incluído neste app. Gere o app com ./build_app.sh.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("Formato: \(model.config.convertFormat.label) — altere em Configurações. Os originais são mantidos nas conversões manuais.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            if manager.jobs.isEmpty {
                Text("Nenhuma conversão.").foregroundStyle(.secondary).padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(manager.jobs.reversed()) { j in
                            ConversionRow(job: j, manager: manager)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 360)
                HStack {
                    Spacer()
                    Button("Limpar concluídas") { manager.clearFinished() }
                }
            }
        }
        .padding(14)
        .frame(width: 460)
    }

    private func pickFiles() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.quickTimeMovie, .movie]
        p.message = "Escolha arquivos .mov gravados em NDI nativo"
        if p.runModal() == .OK { model.convertFiles(p.urls) }
    }
}

// MARK: - Ensaio

struct RehearsalSetupView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var seconds = 30
    @State private var deleteAfter = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Ensaio de gravação", systemImage: "checkmark.seal").font(.title3.bold())
            Text("Grava por alguns segundos em todos os \(model.armedCount) quadros prontos para gravar, nos destinos reais (numa pasta \"_Ensaio NDIRec\"), e depois confere cada arquivo: vídeo, áudio, timecode, duração, taxa real, quadros descartados, além da carga do Mac, da rede e da previsão de disco.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("Duração", selection: $seconds) {
                ForEach([15, 30, 60, 120], id: \.self) { Text("\($0) segundos").tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Apagar os arquivos de teste no final (vão para o Lixo)", isOn: $deleteAfter)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Iniciar ensaio") {
                    var c = model.config
                    c.rehearsalSeconds = seconds
                    c.rehearsalDeleteAfter = deleteAfter
                    model.applyGlobal(c)
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.startRehearsal() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.armedCount == 0)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            seconds = model.config.rehearsalSeconds
            deleteAfter = model.config.rehearsalDeleteAfter
        }
    }
}

struct RehearsalReportView: View {
    @ObservedObject var rehearsal: RehearsalController
    @Environment(\.dismiss) private var dismiss

    private var headline: (String, Color) {
        switch rehearsal.overall {
        case .ok: return ("Tudo certo para gravar", .green)
        case .warn: return ("Pronto, com pontos de atenção", .orange)
        case .fail: return ("Há problemas — corrija antes do evento", .red)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: rehearsal.overall.icon).font(.title).foregroundStyle(headline.1)
                Text(headline.0).font(.title2.bold())
            }
            GroupBox("Mac, rede e discos") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(rehearsal.summary, id: \.self) { Text("• " + $0).font(.callout) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rehearsal.checks) { c in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: c.level.icon)
                                    .foregroundStyle(c.level == .ok ? Color.green : (c.level == .warn ? Color.orange : Color.red))
                                Text(c.title).font(.headline)
                            }
                            ForEach(c.lines, id: \.self) { l in
                                Text(l).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        Divider()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 200, maxHeight: 420)
            HStack {
                if !rehearsal.deleteAfter {
                    Button("Mostrar arquivos de teste") { rehearsal.revealTestFiles() }
                    Button("Apagar arquivos de teste") { rehearsal.trashTestFiles() }
                }
                Spacer()
                Button("Fechar") {
                    rehearsal.phase = .idle
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
    }
}

/// Indicador do ensaio em andamento na barra superior.
struct RehearsalIndicator: View {
    @ObservedObject var rehearsal: RehearsalController
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch rehearsal.phase {
        case .recording(let until):
            HStack(spacing: 6) {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("ENSAIO \(max(0, Int(until.timeIntervalSince(ctx.date).rounded(.up)))) s")
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                }
                Button("Cancelar") { model.cancelRehearsal() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange))
            .foregroundStyle(Color.white)
        case .finishing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Conferindo arquivos…").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Color.white)
        default:
            EmptyView()
        }
    }
}
