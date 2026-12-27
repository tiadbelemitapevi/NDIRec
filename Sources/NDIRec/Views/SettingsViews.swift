import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct FolderField: View {
    let title: String
    @Binding var path: String
    var placeholder = "não definido"

    var body: some View {
        LabeledContent(title) {
            HStack {
                Text(path.isEmpty ? placeholder : path)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(path.isEmpty ? Color.secondary : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Escolher…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = false
                    p.canCreateDirectories = true
                    p.allowsMultipleSelection = false
                    if !path.isEmpty { p.directoryURL = URL(fileURLWithPath: path) }
                    if p.runModal() == .OK, let u = p.url { path = u.path }
                }
                if !path.isEmpty {
                    Button { path = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Configuração de um slot

struct SlotSettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var draft: SlotConfig
    var isNew: Bool = false
    @ObservedObject var finder: SourceFinder
    @State private var confirmRemove = false

    private var engine: SlotEngine? { model.engine(draft.id) }
    private var locked: Bool { engine?.isRecording ?? false }

    var body: some View {
        VStack(spacing: 0) {
            Text(isNew ? "Nova fonte" : "Configurar \(draft.name)")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top])
            Form {
                Section("Entrada") {
                    TextField("Nome do quadro", text: $draft.name)
                    Picker("Fonte NDI", selection: $draft.sourceName) {
                        Text("— nenhuma —").tag("")
                        if !draft.sourceName.isEmpty && !finder.sources.contains(draft.sourceName) {
                            Text("\(draft.sourceName) (offline)").tag(draft.sourceName)
                        }
                        ForEach(finder.sources, id: \.self) { s in Text(s).tag(s) }
                    }
                    TextField("ou digite o nome exato (MÁQUINA (Fonte))", text: $draft.sourceName)
                        .font(.system(size: 11))
                    Picker("Função", selection: $draft.mode) {
                        ForEach(SlotMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Exibição", selection: $draft.preview) {
                        ForEach(PreviewQuality.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if draft.preview == .low && draft.mode == .record && !draft.format.isNative {
                        Text("Para gravar com recodificação o slot recebe em resolução total; a exibição já usa a imagem completa.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if draft.mode == .record {
                    Section("Gravação") {
                        Picker("Formato", selection: $draft.format) {
                            ForEach(RecordFormat.allCases) { Text($0.label).tag($0) }
                        }
                        if draft.format.isNative {
                            Text("Grava o fluxo NDI original (SpeedHQ) em .mov, sem recodificar, com quase nenhum uso de CPU. Para abrir esses arquivos em editores (Premiere, Resolve, vMix) o Mac de edição precisa do codec NDI, que vem no NDI Tools.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if draft.format.usesBitrate {
                            HStack {
                                Slider(value: $draft.bitrateMbps, in: 2...150, step: 1) { Text("Bitrate") }
                                Text("\(Int(draft.bitrateMbps)) Mbps").monospacedDigit().frame(width: 70, alignment: .trailing)
                            }
                            Picker("Contêiner", selection: $draft.container) {
                                ForEach(ContainerType.allCases) { Text($0.label).tag($0) }
                            }
                        }
                    }

                    Section("Áudio") {
                        Toggle("Gravar áudio", isOn: $draft.recordAudio)
                        if draft.recordAudio && !draft.format.isNative {
                            TextField("Canais (vazio = todos; ex.: 1-2 ou 1,2,5-8)", text: $draft.audioChannels)
                            Picker("Faixas", selection: $draft.audioLayout) {
                                ForEach(AudioLayoutMode.allCases) { Text($0.label).tag($0) }
                            }
                            Picker("Codec", selection: $draft.audioCodec) {
                                ForEach(AudioCodecChoice.allCases) { Text($0.label).tag($0) }
                            }
                            .disabled(draft.effectiveContainer == .mp4)
                            Toggle("Também gravar um WAV por canal (24-bit)", isOn: $draft.wavPerChannel)
                            if let ch = engine?.rt.audioChannels, ch > 0 {
                                let n = parseChannels(draft.audioChannels, available: ch).count
                                Text("A fonte envia \(ch) canais — serão gravados \(n).")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if draft.effectiveAudioCodec == .aac && draft.audioLayout == .multichannel {
                                Text("AAC com mais de 2 canais é gravado como faixas mono separadas.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else if draft.recordAudio {
                            Text("No modo nativo o NDI Record grava todos os canais em ponto flutuante.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    Section("Destino") {
                        Picker("Onde gravar", selection: $draft.destinationMode) {
                            ForEach(DestinationMode.allCases) { Text($0.label).tag($0) }
                        }
                        if draft.destinationMode == .custom {
                            FolderField(title: "Principal", path: $draft.customPrimary)
                            FolderField(title: "Redundância", path: $draft.customSecondary, placeholder: "opcional")
                        } else {
                            LabeledContent("Principal", value: model.config.primaryPath.isEmpty ? "não definido" : model.config.primaryPath)
                            LabeledContent("Redundância", value: model.config.secondaryPath.isEmpty ? "desligada" : model.config.secondaryPath)
                        }
                        estimateText
                    }
                }

                Section("Multiview") {
                    Stepper("Largura: \(draft.spanW) coluna(s)", value: $draft.spanW, in: 1...6)
                    Stepper("Altura: \(draft.spanH) linha(s)", value: $draft.spanH, in: 1...6)
                    Toggle("Mostrar no multiview", isOn: $draft.visible)
                    Text("Dica: arraste um quadro sobre outro para reordenar.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            if locked {
                Text("Este quadro está gravando: mudanças de fonte, formato e exibição valem quando a gravação parar.")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal)
            }

            HStack {
                if !isNew {
                    Button("Remover quadro", role: .destructive) { confirmRemove = true }
                        .disabled(locked)
                }
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Adicionar" : "Salvar") {
                    var d = draft
                    d.name = d.name.trimmingCharacters(in: .whitespaces)
                    if d.name.isEmpty { d.name = "Slot" }
                    d.sourceName = d.sourceName.trimmingCharacters(in: .whitespaces)
                    model.upsertSlot(d)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 560, height: 680)
        .alert("Remover \(draft.name)?", isPresented: $confirmRemove) {
            Button("Remover", role: .destructive) { model.removeSlot(draft.id); dismiss() }
            Button("Cancelar", role: .cancel) {}
        }
    }

    @ViewBuilder private var estimateText: some View {
        let rt = engine?.rt ?? SlotRuntimeState()
        let mbps = Estimator.slotWriteMbps(draft, rt: rt)
        let dests = model.destinationRoots(for: draft).count
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "Estimativa: ≈ %.0f Mbps por destino · %.1f GB por hora", mbps, Estimator.gbPerHour(mbps)))
            if dests > 1 {
                Text(String(format: "Com redundância: %.1f GB/h no total", Estimator.gbPerHour(mbps) * Double(dests)))
            }
            if rt.video.width == 0 {
                Text("(sem sinal: estimado para 1080p29,97)").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}

// MARK: - Configurações gerais

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var draft: AppConfig
    @State private var configMessage: String?

    /// Exporta o que está salvo (as mudanças desta janela só entram ao clicar em Salvar).
    private func exportConfig() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "NDI Rec configurações \(FileNaming.day(Date())).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.exportConfig(to: url)
            configMessage = "Exportado para \(url.lastPathComponent)."
        } catch {
            configMessage = "Não foi possível exportar: \(error.localizedDescription)"
        }
    }

    private func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let err = model.importConfig(from: url) {
            configMessage = err
        } else {
            dismiss()      // fecha sem salvar o rascunho antigo por cima do importado
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Destinos de gravação (todos os slots)") {
                    FolderField(title: "Principal", path: $draft.primaryPath)
                    FolderField(title: "Redundância", path: $draft.secondaryPath, placeholder: "desligada")
                    Text("Com redundância, cada arquivo é gravado nos dois locais ao mesmo tempo (a codificação é feita uma vez só). Use discos diferentes.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Organização", selection: $draft.folderLayout) {
                        ForEach(FolderLayout.allCases) { Text($0.label).tag($0) }
                    }
                    Text("Nome dos arquivos: \"CAM 1 2026-12-27 18-09-00.mov\". No \"Gravar todos\", todas as câmeras usam o mesmo horário no nome; com a divisão ligada, as partes saem como \"… parte 002.mov\".")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Dividir arquivos a cada", selection: $draft.segmentMinutes) {
                        Text("Não dividir").tag(0)
                        ForEach([5, 10, 15, 30, 60], id: \.self) { Text("\($0) min").tag($0) }
                    }
                    Text("Os .mov/.mp4 são gravados em fragmentos de 10 s: se o Mac travar, o arquivo continua aproveitável.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Controle pelo navegador") {
                    Toggle("Ativar", isOn: $draft.webEnabled)
                    TextField("Porta", value: $draft.webPort, format: .number.grouping(.never))
                    SecureField("PIN (opcional)", text: $draft.webPIN)
                    Text(model.webStatus).font(.caption).textSelection(.enabled)
                    if draft.webEnabled && draft.webPIN.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("Sem PIN, qualquer pessoa na mesma rede pode iniciar e parar gravações. Recomendado definir um PIN.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }

                Section("NDI") {
                    LabeledContent("Biblioteca", value: model.runtimeOK ? "\(NDIRuntime.shared.loadedPath) (\(NDIRuntime.shared.version))" : model.runtimeMessage)
                    LabeledContent("Gravação nativa", value: NDIRuntime.findNDIRecordTool().map { _ in "NDI Record embutido ✓" } ?? "indisponível neste app")
                    TextField("Grupos NDI (opcional, separados por vírgula)", text: $draft.ndiGroups)
                    TextField("IPs extras para descoberta (outras sub-redes)", text: $draft.ndiExtraIPs)
                }

                Section("Exibição do multiview") {
                    Picker("Taxa de quadros na tela", selection: $draft.previewMaxFps) {
                        Text("Original da fonte (mais fluido)").tag(0)
                        Text("Até 30 fps").tag(30)
                        Text("Até 15 fps (economia máxima)").tag(15)
                    }
                    Toggle("Exibição suave (sincroniza pelos timestamps NDI, ~50 ms de atraso)", isOn: $draft.smoothPreview)
                    Toggle("Mostrar sempre as informações dos quadros (senão, ao passar o mouse)", isOn: $draft.alwaysShowTileInfo)
                    Text("Limitar a taxa de quadros só afeta a tela; a gravação continua com todos os quadros. Quadros só de exibição em baixa banda economizam rede e CPU.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Conversão NDI nativo → ProRes (para editar no Final Cut)") {
                    Toggle("Converter automaticamente cada arquivo NDI nativo ao terminar", isOn: $draft.autoConvertNative)
                    Picker("Formato da conversão", selection: $draft.convertFormat) {
                        ForEach(RecordFormat.allCases.filter(\.isProRes)) { Text($0.label).tag($0) }
                    }
                    Toggle("Mover o original NDI para o Lixo após converter com sucesso", isOn: $draft.deleteNativeAfterConvert)
                    Toggle("Converter também durante as gravações (senão, espera todas terminarem)", isOn: $draft.convertWhileRecording)
                    Text("Por padrão os arquivos entram na fila e a conversão começa quando nenhuma gravação está rodando, para não disputar processador com Logic, vMix e afins. Ligando a opção acima, com a divisão de arquivos cada parte é convertida assim que fecha, em prioridade baixa. Com redundância, converte a cópia principal e copia o ProRes para o outro destino. Sem apagar o original, a conversão ocupa espaço extra no disco.")
                        .font(.caption).foregroundStyle(.secondary)
                    if ConversionManager.ffmpegPath == nil {
                        Text("Conversor não incluído neste app. Gere o app com ./build_app.sh, que baixa e embute o FFmpeg.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }

                Section("Ensaio") {
                    Picker("Duração do ensaio", selection: $draft.rehearsalSeconds) {
                        ForEach([15, 30, 60, 120], id: \.self) { Text("\($0) s").tag($0) }
                    }
                    Toggle("Apagar os arquivos de teste depois (vão para o Lixo)", isOn: $draft.rehearsalDeleteAfter)
                }

                Section("Convivência com o Logic e outros apps de áudio") {
                    Toggle("Dar prioridade ao disco do Logic e de outros apps", isOn: $draft.yieldDiskIO)
                    Text("Quando o Logic e o NDI Rec gravam no mesmo disco, o Logic passa primeiro. O NDI Rec segura até 10 s de vídeo e 30 s de áudio na memória enquanto espera, sem perder nada. Engasgos de disco ficam no registro de eventos.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Para o áudio do Logic não falhar: (1) projeto e gravações do Logic num disco diferente do das câmeras; (2) interface de áudio (ex.: XR18) e SSD das câmeras em portas diferentes do Mac, nunca no mesmo hub ou dock; (3) Mac na tomada, sem Modo de Pouca Energia; (4) se sobrar pouco processador, grave em NDI nativo (sem decodificar nem codificar) e limite a exibição a 30 fps. O registro de eventos anota a hora de cada problema (temperatura, disco, rede, CPU) para comparar com o momento da falha no Logic.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Registro de eventos") {
                    HStack {
                        Text("Início/fim de cada gravação, arquivos criados, erros e alertas, um arquivo por dia.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Abrir pasta") { EventLog.openFolder() }
                    }
                }

                Section("Configurações salvas") {
                    Text("Ficam em \(model.configFolder.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")), fora do app: atualizar ou reinstalar o NDI Rec não apaga nada. Uma cópia de segurança é guardada a cada abertura (até 30). Se usar um desinstalador como o AppCleaner, desmarque essa pasta.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Abrir pasta") { NSWorkspace.shared.open(model.configFolder) }
                        Button("Exportar…") { exportConfig() }
                        Button("Importar…") { importConfig() }
                            .disabled(model.recordingCount > 0)
                        Spacer()
                    }
                    if let configMessage {
                        Text(configMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section("Este Mac") {
                    LabeledContent("Processador", value: Estimator.chipName)
                    LabeledContent("Núcleos", value: "\(Estimator.performanceCores) de desempenho + \(Estimator.efficiencyCores) de eficiência")
                    LabeledContent("Motor ProRes", value: Estimator.hasProResEngine
                                   ? "sim (\(Estimator.proResEngines) motor\(Estimator.proResEngines > 1 ? "es" : ""))"
                                   : "não — ProRes por software (M1 comum)")
                    Text("Recepção, exibição e gravação rodam com prioridade alta (núcleos de desempenho); conversões, descoberta, web e estatísticas usam prioridade baixa (núcleos de eficiência). H.264/HEVC usam o Media Engine; ProRes usa o motor ProRes quando o chip tem.")
                        .font(.caption).foregroundStyle(.secondary)
                    CapacityTestView(test: model.capacityTest)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Salvar") {
                    draft.webPort = min(65535, max(1024, draft.webPort))
                    model.applyGlobal(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 600, height: 700)
    }
}
