import Foundation
import CSys
import AppKit

struct VolumeStat: Identifiable, Equatable {
    var id: String
    var name: String
    var freeBytes: Int64                 // livre de verdade agora
    var freeWithPurgeable: Int64 = 0     // + o que o macOS consegue liberar
    var writeMbps: Double = 0            // taxa usada na previsão
    var estimatedMbps: Double = 0        // pelas tabelas ou por medições anteriores
    var appMeasuredMbps: Double?         // NDI Rec, medido pelo crescimento dos arquivos
    var freeDropMbps: Double?            // queda real do espaço livre (todos os apps)
    var io: DiskIOStat?                  // disco físico (todos os apps)
    var measured = false                 // previsão baseada em medição real
    var estimateMeasured = true          // a previsão usa taxas medidas antes (ensaio/gravação anterior)
    var remainingSec: Double {
        writeMbps > 0.01 ? Double(freeBytes) * 8 / (writeMbps * 1e6) : .infinity
    }
}

/// Codificação ProRes ou H.264/HEVC: medida durante a gravação, estimada antes.
struct EncodeStat: Equatable {
    var streams = 0
    var mpxPerSec = 0.0
    var load = 0.0                       // fração da capacidade estimada do chip
    var latencyMs = 0.0                  // maior atraso médio entre os fluxos
    var queue = 0                        // maior fila dentro do codificador no último segundo
    var hardware: Bool?
    var measured = false
}

struct AlertItem: Identifiable, Equatable {
    /// Identifica o "tipo" do aviso (ex.: "disk:SanDisk"), estável mesmo quando o texto muda.
    var key: String
    var text: String
    var critical: Bool
    var id: String { key }
}

struct GlobalStats: Equatable {
    var appCPU: Double = 0           // % do Mac inteiro usado pelo NDI Rec (+ NDI Record + FFmpeg)
    var systemCPU: Double = 0        // % do Mac inteiro (medido por núcleo)
    var volumes: [VolumeStat] = []
    var networkMbps: Double = 0      // entrada MEDIDA na placa de rede
    var networkOutMbps: Double = 0
    var networkForecastMbps: Double = 0   // previsão de entrada ao começar a gravar
    var linkMbps: Double = 0
    var proRes = EncodeStat()
    var h26x = EncodeStat()
    var alerts: [AlertItem] = []
    var forecastMode = true          // true = previsão (nada gravando)
    var totalWriteMbps: Double = 0
    var tel = TelemetrySnapshot()

    var proResLoad: Double { proRes.load }
    var h26xLoad: Double { h26x.load }
}

/// Taxa medida numa gravação anterior (usada para prever as próximas com mais precisão).
struct MeasuredRate {
    var format: RecordFormat
    var bitrate: Double
    var video: VideoInfo
    var mbps: Double

    func matches(format f: RecordFormat, bitrate b: Double, video v: VideoInfo) -> Bool {
        guard f == format, v.width == video.width, v.height == video.height,
              abs(v.fps - video.fps) < 0.5 else { return false }
        return !f.usesBitrate || abs(b - bitrate) < 0.5
    }
}

func formatLink(_ mbps: Double) -> String {
    guard mbps > 0 else { return "?" }
    if mbps >= 1000 {
        let g = mbps / 1000
        let t = g.rounded() == g ? String(format: "%.0f", g) : String(format: "%.1f", g).replacingOccurrences(of: ".", with: ",")
        return "\(t) GbE"
    }
    return "\(Int(mbps)) Mbps"
}

func formatMbps(_ mbps: Double) -> String {
    if mbps >= 1000 { return String(format: "%.2f Gbps", mbps / 1000).replacingOccurrences(of: ".", with: ",") }
    return "\(Int(mbps.rounded())) Mbps"
}

/// Estatísticas num objeto separado: só a barra inferior e os alertas redesenham a cada segundo.
final class StatsStore: ObservableObject {
    @Published var stats = GlobalStats()
    /// Avisos fechados pelo usuário: chave → se era crítico quando foi fechado.
    /// Um aviso fechado só volta se ficar mais grave (atenção → crítico) ou se sumir e reaparecer.
    @Published private(set) var dismissed: [String: Bool] = [:]

    func isVisible(_ a: AlertItem) -> Bool {
        guard let wasCritical = dismissed[a.key] else { return true }
        return a.critical && !wasCritical
    }

    var visibleAlerts: [AlertItem] { stats.alerts.filter(isVisible) }

    func dismiss(_ a: AlertItem) { dismissed[a.key] = a.critical }

    func dismissAll() {
        for a in stats.alerts { dismissed[a.key] = a.critical }
    }

    /// Esquece fechamentos de avisos que já não existem (se voltarem, aparecem de novo).
    func prune(active: Set<String>) {
        let kept = dismissed.filter { active.contains($0.key) }
        if kept.count != dismissed.count { dismissed = kept }
    }
}

final class AppModel: ObservableObject {
    @Published var config: AppConfig
    @Published private(set) var engines: [SlotEngine] = []
    @Published private(set) var runtimeOK = false
    @Published private(set) var runtimeMessage = ""
    @Published private(set) var webStatus = ""
    @Published private(set) var webURL = ""
    @Published private(set) var recordingCount = 0
    @Published private(set) var monitoredSlot: UUID?
    @Published private(set) var orphanPIDs: [Int32] = []

    let statsStore = StatsStore()
    let finder = SourceFinder()
    let converter = ConversionManager.shared
    let rehearsal = RehearsalController()
    let capacityTest = CapacityTest()
    private let store = ConfigStore()
    private var web: WebServer?
    private var statsTimer: Timer?
    private var measuredRates: [UUID: MeasuredRate] = [:]       // por slot
    private var measuredNDI: [String: MeasuredRate] = [:]       // por fonte NDI (fluxo completo real)
    private var encPrev: [UUID: (c: RecordingSession.EncoderCounters, t: CFAbsoluteTime)] = [:]
    private var booted = false
    private var activity: NSObjectProtocol?
    private var loggedCritical = Set<String>()
    private var dropTrack: [UUID: (count: Int, changedAt: Date)] = [:]
    /// Espera antes de mostrar um aviso: só aparece se o problema durar esse tempo.
    private var alertSince: [String: Date] = [:]
    private var alertLastSeen: [String: (at: Date, item: AlertItem)] = [:]
    static let alertDelayCritical: TimeInterval = 5
    static let alertDelayWarning: TimeInterval = 8
    /// Depois de sumir, o aviso fica mais 3 s (não pisca quando a condição vai e volta).
    static let alertGrace: TimeInterval = 3

    /// Mensagem única mostrada ao abrir (ex.: configuração recuperada de uma cópia de segurança).
    @Published var configNotice: String?
    var configFolder: URL { ConfigStore.folder }

    var stats: GlobalStats { statsStore.stats }

    init() {
        config = store.load() ?? AppConfig.makeDefault()
        configNotice = store.loadNote
        applyCapacity()
    }

    // MARK: Convivência com o Logic e outros apps de áudio

    /// Disco: o NDI Rec cede a vez para a escrita "importante" de outros apps (ex.: Logic gravando no
    /// mesmo disco). A gravação aguenta: a fila na memória segura até 10 s de vídeo e 30 s de áudio.
    func applyDiskYield() {
        let r = csys_set_disk_yield(config.yieldDiskIO ? 1 : 0)
        EventLog.write(config.yieldDiskIO
                       ? "Disco: prioridade para outros apps (Logic) \(r == 0 ? "ativada" : "não aplicada")"
                       : "Disco: prioridade padrão do macOS")
    }

    /// Registro de desempenho: anota quando um problema começa e quando termina (para cruzar com o Logic).
    private var perfEpisodes: [String: Date] = [:]
    private func episode(_ key: String, active: Bool, _ text: @autoclosure () -> String) {
        if active {
            if perfEpisodes[key] == nil {
                perfEpisodes[key] = Date()
                EventLog.write("DESEMPENHO — início: \(text())")
            }
        } else if let start = perfEpisodes.removeValue(forKey: key) {
            EventLog.write(String(format: "DESEMPENHO — fim (%@): durou %.0f s", key, Date().timeIntervalSince(start)))
        }
    }

    private func logPerformance(_ s: GlobalStats) {
        let t = s.tel
        guard t.valid else { return }
        episode("cpu-desempenho", active: t.perfCount > 0 && t.perfAvg > 85,
                "núcleos de desempenho em \(Int(t.perfAvg))% (Mac \(Int(t.systemCPU))%, NDI Rec \(Int(t.appCPU))%)")
        if let g = t.gpu { episode("gpu", active: g > 90, "GPU em \(Int(g))%") }
        episode("temperatura", active: t.thermal >= 2,
                t.thermal >= 3 ? "Mac em temperatura CRÍTICA — o macOS está reduzindo muito o desempenho"
                               : "Mac quente — o macOS está reduzindo o desempenho")
        episode("memoria", active: t.memPressure >= 2, "pressão de memória \(t.memPressure >= 4 ? "crítica" : "alta")")
        episode("pouca-energia", active: t.lowPowerMode, "Modo de Pouca Energia ligado")
        episode("bateria", active: t.onBattery, "Mac funcionando na bateria")
        let link = t.linkMbps > 0 ? t.linkMbps : 1000
        episode("rede", active: t.netInMbps > 0.85 * link,
                "rede recebendo \(formatMbps(t.netInMbps)) (\(Int(t.netInMbps / link * 100))% do link)")
        for v in s.volumes {
            if let lat = v.io?.writeLatencyMs {
                episode("disco-latencia:\(v.name)", active: lat > 50,
                        String(format: "disco %@ lento: %.0f ms por escrita", v.name, lat))
            }
        }
    }

    // MARK: Teste de capacidade

    /// Usa o teto medido só se ele foi medido NESTE chip (configuração importada de outro Mac volta à estimativa).
    func applyCapacity() {
        let same = config.capacityChip == Estimator.chipName
        Estimator.measuredProResMpx = same ? config.capacityProResMpx : 0
        Estimator.measuredH26xMpx = same ? config.capacityH26xMpx : 0
    }

    private func mostUsed(_ formats: [RecordFormat], default d: RecordFormat) -> RecordFormat {
        var count: [RecordFormat: Int] = [:]
        formats.forEach { count[$0, default: 0] += 1 }
        return count.max { $0.value < $1.value }?.key ?? d
    }

    /// Mede o teto real de codificação (só com nada gravando). Usa os formatos que os quadros usam.
    func runCapacityTest() {
        guard recordingCount == 0, !rehearsal.isActive, !capacityTest.isRunning else { return }
        let rec = config.slots.filter { $0.mode == .record }
        let pr = mostUsed(rec.map(\.format).filter(\.isProRes), default: .proRes422)
        let hx = mostUsed(rec.map(\.format).filter(\.usesBitrate), default: .h264)
        let br = rec.first { $0.format == hx }?.bitrateMbps ?? 25
        EventLog.write("Teste de capacidade iniciado — \(pr.label) e \(hx.label), 1080p")
        capacityTest.run(proRes: pr, h26x: hx, bitrate: br) { [weak self] r in
            guard let self else { return }
            if let v = r.proRes, v > 0 {
                self.config.capacityProResMpx = v
                self.config.capacityProResFormat = r.proResFormat.label + (r.proResHardware == false ? " (software)" : "")
                    + ", \(r.proResStreams) fluxos"
            }
            if let v = r.h26x, v > 0 {
                self.config.capacityH26xMpx = v
                self.config.capacityH26xFormat = r.h26xFormat.label + (r.h26xHardware == false ? " (software)" : "")
                    + ", \(r.h26xStreams) fluxos"
            }
            self.config.capacityChip = Estimator.chipName
            self.config.capacityTestedAt = Date().timeIntervalSince1970
            self.applyCapacity()
            self.save()
            EventLog.write("Teste de capacidade: ProRes \(Int(r.proRes ?? 0)) Mpx/s · \(r.h26xFormat.label) \(Int(r.h26x ?? 0)) Mpx/s")
            self.computeStats()
        }
    }

    /// Restaura a estimativa (apaga o teto medido).
    func clearCapacity() {
        config.capacityProResMpx = 0
        config.capacityH26xMpx = 0
        config.capacityChip = ""
        config.capacityTestedAt = 0
        applyCapacity()
        save()
    }

    // MARK: Inicialização

    func boot() {
        guard !booted else { return }
        booted = true
        runtimeOK = NDIRuntime.shared.load()
        runtimeMessage = runtimeOK
            ? "NDI \(NDIRuntime.shared.version)"
            : NDIRuntime.shared.errorMessage
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for p in [config.primaryPath, config.secondaryPath] where !p.isEmpty && p.hasPrefix(home + "/") {
            try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        }
        EventLog.write("NDI Rec aberto — \(runtimeMessage) — \(Estimator.chipName), \(Estimator.performanceCores)P+\(Estimator.efficiencyCores)E núcleos")
        engines = config.slots.map { makeEngine($0) }
        if runtimeOK {
            engines.forEach { $0.start() }
            finder.start(groups: config.ndiGroups, extraIPs: config.ndiExtraIPs)
        }
        converter.maxConcurrent = { [weak self] in
            guard let self else { return 2 }
            // durante gravações: nenhuma conversão (padrão) ou uma por vez; depois, duas em paralelo
            if self.recordingCount > 0 { return self.config.convertWhileRecording ? 1 : 0 }
            return 2
        }
        restartWeb()
        applyDiskYield()
        Telemetry.shared.start()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.computeStats()
        }
        statsTimer?.tolerance = 0.2
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let pids = Self.findOrphanNativeRecorders()
            DispatchQueue.main.async { self?.orphanPIDs = pids }
        }
    }

    private func makeEngine(_ c: SlotConfig) -> SlotEngine {
        let e = SlotEngine(config: c)
        e.setPreviewOptions(maxFps: config.previewMaxFps, smooth: config.smoothPreview)
        e.onNativeFileCompleted = { [weak self] url, mirrors in
            guard let self, self.config.autoConvertNative else { return }
            self.converter.enqueue([url], profile: self.config.convertFormat,
                                   deleteOriginal: self.config.deleteNativeAfterConvert,
                                   mirrors: mirrors, automatic: true)
        }
        return e
    }

    /// Converte arquivos escolhidos pelo usuário (sem apagar os originais).
    func convertFiles(_ urls: [URL]) {
        converter.enqueue(urls, profile: config.convertFormat, deleteOriginal: false)
    }

    func engine(_ id: UUID) -> SlotEngine? { engines.first { $0.id == id } }

    func save() { store.save(config) }

    // MARK: Slots

    func updateSlot(_ c: SlotConfig) {
        guard let i = config.slots.firstIndex(where: { $0.id == c.id }) else { return }
        config.slots[i] = c
        engine(c.id)?.apply(c)
        save()
    }

    /// Salva um slot novo (vindo de "Adicionar fonte") ou existente.
    func upsertSlot(_ c: SlotConfig) {
        if config.slots.contains(where: { $0.id == c.id }) {
            updateSlot(c)
            return
        }
        guard config.slots.count < 16 else { return }
        config.slots.append(c)
        let e = makeEngine(c)
        engines.append(e)
        if runtimeOK { e.start() }
        save()
    }

    func nextSlotName() -> String {
        var n = config.slots.count + 1
        let names = Set(config.slots.map(\.name))
        while names.contains("CAM \(n)") { n += 1 }
        return "CAM \(n)"
    }

    func setSource(_ id: UUID, _ name: String) {
        guard var c = config.slots.first(where: { $0.id == id }) else { return }
        c.sourceName = name
        updateSlot(c)
    }

    func setSpan(_ id: UUID, w: Int, h: Int) {
        guard var c = config.slots.first(where: { $0.id == id }) else { return }
        c.spanW = w; c.spanH = h
        updateSlot(c)
    }

    func setVisible(_ id: UUID, _ v: Bool) {
        guard var c = config.slots.first(where: { $0.id == id }) else { return }
        c.visible = v
        updateSlot(c)
    }

    func removeSlot(_ id: UUID) {
        guard let e = engine(id) else { return }
        if monitoredSlot == id { toggleMonitor(id) }
        e.shutdown()
        engines.removeAll { $0.id == id }
        config.slots.removeAll { $0.id == id }
        refreshRecordingCount()
        save()
    }

    func moveSlot(_ id: UUID, before target: UUID) {
        guard id != target,
              let from = config.slots.firstIndex(where: { $0.id == id }) else { return }
        let item = config.slots.remove(at: from)
        let to = config.slots.firstIndex(where: { $0.id == target }) ?? config.slots.count
        config.slots.insert(item, at: to)
        let order = config.slots.map(\.id)
        engines.sort { (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0) }
        save()
    }

    enum LayoutPreset: String, CaseIterable, Identifiable {
        case g2x2, g3x3, g4x4, big1plus5, big2plus8, big1plus12
        var id: String { rawValue }
        var title: String {
            switch self {
            case .g2x2: return "Grade 2×2 (4 quadros)"
            case .g3x3: return "Grade 3×3 (9 quadros)"
            case .g4x4: return "Grade 4×4 (16 quadros)"
            case .big1plus5: return "1 grande + 5 pequenos"
            case .big2plus8: return "2 grandes + 8 pequenos"
            case .big1plus12: return "1 grande + 12 pequenos"
            }
        }
        var icon: String {
            switch self {
            case .g2x2: return "square.grid.2x2"
            case .g3x3: return "square.grid.3x3"
            case .g4x4: return "square.grid.4x3.fill"
            case .big1plus5, .big1plus12: return "rectangle.inset.topleft.filled"
            case .big2plus8: return "rectangle.split.2x1"
            }
        }
    }

    func applyPreset(_ p: LayoutPreset) {
        var spans: [(Int, Int)] = []
        config.autoColumns = false
        switch p {
        case .g2x2: config.columns = 2
        case .g3x3: config.columns = 3
        case .g4x4: config.columns = 4
        case .big1plus5: config.columns = 3; spans = [(2, 2)]
        case .big2plus8: config.columns = 4; spans = [(2, 2), (2, 2)]
        case .big1plus12: config.columns = 4; spans = [(2, 2)]
        }
        let visibleIDs = config.slots.filter(\.visible).map(\.id)
        for i in config.slots.indices {
            let pos = visibleIDs.firstIndex(of: config.slots[i].id) ?? Int.max
            let s = pos < spans.count ? spans[pos] : (1, 1)
            config.slots[i].spanW = s.0
            config.slots[i].spanH = s.1
            engine(config.slots[i].id)?.apply(config.slots[i])
        }
        save()
    }

    func setColumns(_ n: Int) {
        if n <= 0 {
            config.autoColumns = true
        } else {
            config.autoColumns = false
            config.columns = min(6, max(1, n))
        }
        save()
    }

    func setImmersive(_ on: Bool) {
        config.immersive = on
        save()
    }

    func applyGlobal(_ g: AppConfig) {
        let ndiChanged = g.ndiGroups != config.ndiGroups || g.ndiExtraIPs != config.ndiExtraIPs
        let yieldChanged = g.yieldDiskIO != config.yieldDiskIO
        let webChanged = g.webEnabled != config.webEnabled || g.webPort != config.webPort
        var n = g
        n.slots = config.slots
        n.immersive = config.immersive
        n.columns = config.columns
        n.autoColumns = config.autoColumns
        n.capacityProResMpx = config.capacityProResMpx
        n.capacityH26xMpx = config.capacityH26xMpx
        n.capacityChip = config.capacityChip
        n.capacityTestedAt = config.capacityTestedAt
        n.capacityProResFormat = config.capacityProResFormat
        n.capacityH26xFormat = config.capacityH26xFormat
        config = n
        save()
        engines.forEach { $0.setPreviewOptions(maxFps: config.previewMaxFps, smooth: config.smoothPreview) }
        if yieldChanged { applyDiskYield() }
        if webChanged { restartWeb() }
        if ndiChanged && runtimeOK {
            finder.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.finder.start(groups: self.config.ndiGroups, extraIPs: self.config.ndiExtraIPs)
            }
        }
    }

    // MARK: Configurações (exportar / importar)

    func exportConfig(to url: URL) throws {
        try store.export(config, to: url)
        EventLog.write("Configurações exportadas para \(url.path)")
    }

    /// Substitui toda a configuração por um arquivo exportado. Retorna mensagem de erro (ou nil).
    func importConfig(from url: URL) -> String? {
        guard recordingCount == 0 && !rehearsal.isActive else { return "Pare as gravações antes de importar." }
        guard let c = store.read(url) else { return "Este arquivo não é uma configuração do NDI Rec." }
        store.backupNow()
        if let m = monitoredSlot { toggleMonitor(m) }
        engines.forEach { $0.shutdown() }
        let ndiChanged = c.ndiGroups != config.ndiGroups || c.ndiExtraIPs != config.ndiExtraIPs
        config = c
        applyCapacity()
        engines = config.slots.map { makeEngine($0) }
        if runtimeOK { engines.forEach { $0.start() } }
        if ndiChanged && runtimeOK {
            finder.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.finder.start(groups: self.config.ndiGroups, extraIPs: self.config.ndiExtraIPs)
            }
        }
        refreshRecordingCount()
        restartWeb()
        save()
        EventLog.write("Configurações importadas de \(url.path)")
        return nil
    }

    private func debounceAlerts(_ raw: [AlertItem], now: Date) -> [AlertItem] {
        for a in raw {
            if alertSince[a.key] == nil { alertSince[a.key] = now }
            alertLastSeen[a.key] = (now, a)
        }
        for (k, v) in alertLastSeen where now.timeIntervalSince(v.at) > Self.alertGrace {
            alertLastSeen[k] = nil
            alertSince[k] = nil
        }
        return alertLastSeen
            .compactMap { (k, v) -> (Date, AlertItem)? in
                guard let since = alertSince[k] else { return nil }
                let delay = v.item.critical ? Self.alertDelayCritical : Self.alertDelayWarning
                return now.timeIntervalSince(since) >= delay ? (since, v.item) : nil
            }
            .sorted { $0.0 == $1.0 ? $0.1.key < $1.1.key : $0.0 < $1.0 }
            .map(\.1)
    }

    // MARK: Monitoração de áudio

    func toggleMonitor(_ id: UUID) {
        let new: UUID? = monitoredSlot == id ? nil : id
        monitoredSlot = new
        AudioMonitor.shared.setActive(new)
    }

    // MARK: Destinos

    func destinationRoots(for c: SlotConfig) -> [URL] {
        var paths: [String]
        if c.destinationMode == .custom && !c.customPrimary.isEmpty {
            paths = [c.customPrimary, c.customSecondary]
        } else {
            paths = [config.primaryPath, config.secondaryPath]
        }
        var seen = Set<String>()
        return paths
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Usa a ferramenta embutida no app; o campo manual é só uma substituição avançada.
    var resolvedNDIRecordPath: String? {
        if let found = NDIRuntime.findNDIRecordTool() { return found }
        let p = config.ndiRecordPath.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty, FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }

    // MARK: Gravação

    var isAnyRecording: Bool { engines.contains { $0.isRecording } }

    func canRecord(_ e: SlotEngine) -> Bool {
        e.config.mode == .record && !e.config.sourceName.isEmpty
    }

    private func refreshRecordingCount() {
        let n = engines.filter(\.isRecording).count
        if n != recordingCount {
            recordingCount = n
            if n == 0 { converter.pump() }   // gravações acabaram: libera as conversões em espera
        }
        updateSleepAssertion()
    }

    /// `date`: horário usado no nome do arquivo (o "Gravar todos" usa o mesmo para todas as câmeras).
    func startRecording(_ e: SlotEngine, at date: Date = Date()) {
        guard canRecord(e), !e.isRecording else { return }
        guard !capacityTest.isRunning else {
            e.lastError = "Aguarde o teste de capacidade terminar (ou cancele em Configurações)"
            return
        }
        var roots = destinationRoots(for: e.config)
        guard !roots.isEmpty else {
            e.lastError = "Defina uma pasta de gravação nas Configurações"
            return
        }
        // A pasta de destino precisa EXISTIR: se um HD externo estiver desconectado, o macOS
        // deixaria criar "/Volumes/NOME" no disco interno e gravar lá sem ninguém perceber.
        let fm = FileManager.default
        let missing = roots.filter { !fm.fileExists(atPath: $0.path) }
        // e ter espaço; com redundância, segue no destino que estiver bom
        let full = roots.filter { fm.fileExists(atPath: $0.path) && (volumeInfo($0)?.free ?? 0) < 2_000_000_000 }
        let bad = missing + full
        roots.removeAll { r in bad.contains(r) }
        guard !roots.isEmpty else {
            var parts: [String] = []
            if !missing.isEmpty { parts.append("pasta não encontrada (disco desconectado?): \(missing.map(\.path).joined(separator: ", "))") }
            if !full.isEmpty { parts.append("sem espaço: \(full.map(\.path).joined(separator: ", "))") }
            e.lastError = "Não gravou — " + parts.joined(separator: "; ")
            return
        }
        let safe = sanitizeFileName(e.config.name)
        let folders = roots.map { root -> URL in
            switch config.folderLayout {
            case .single:
                return root
            case .perDay:
                return root.appendingPathComponent(FileNaming.day(date), isDirectory: true)
            case .perDayAndSlot:
                return root.appendingPathComponent(FileNaming.day(date), isDirectory: true)
                           .appendingPathComponent(safe, isDirectory: true)
            }
        }
        e.startRecording(folders: folders, baseName: "\(safe) \(FileNaming.stamp(date))",
                         segmentSeconds: max(0, config.segmentMinutes) * 60,
                         ndiRecordPath: resolvedNDIRecordPath)
        if !bad.isEmpty && e.isRecording {
            e.lastError = "Aviso: destino indisponível ignorado (\(bad.map(\.path).joined(separator: ", "))) — gravando só no outro"
        }
        refreshRecordingCount()
        computeStats()
    }

    func stopRecording(_ e: SlotEngine, completion: (() -> Void)? = nil) {
        e.stopRecording(completion: completion)
        refreshRecordingCount()
        computeStats()
    }

    func startAll() {
        guard !rehearsal.isActive else { return }
        let now = Date()   // mesmo horário no nome de todos os arquivos desta tomada
        engines.filter { canRecord($0) && !$0.isRecording }.forEach { startRecording($0, at: now) }
    }

    // MARK: Ensaio

    var armedCount: Int { engines.filter { canRecord($0) }.count }

    func startRehearsal() {
        guard recordingCount == 0, !rehearsal.isActive, !capacityTest.isRunning else { return }
        let slots = engines.filter { canRecord($0) }
        guard !slots.isEmpty else { return }
        rehearsal.reset()
        rehearsal.seconds = max(10, config.rehearsalSeconds)
        rehearsal.deleteAfter = config.rehearsalDeleteAfter
        let stamp = FileNaming.stamp(Date())
        let fm = FileManager.default
        var testFolders = Set<URL>()
        for e in slots {
            let roots = destinationRoots(for: e.config).filter { fm.fileExists(atPath: $0.path) }
            guard !roots.isEmpty else {
                e.lastError = "Ensaio: pasta de destino não encontrada (disco desconectado?)"
                continue
            }
            let safe = sanitizeFileName(e.config.name)
            let tests = roots.map {
                $0.appendingPathComponent("_Ensaio NDIRec", isDirectory: true)
                  .appendingPathComponent(stamp, isDirectory: true)
            }
            tests.forEach { testFolders.insert($0) }
            e.isRehearsal = true
            e.startRecording(folders: tests.map { $0.appendingPathComponent(safe, isDirectory: true) },
                             baseName: safe + " ensaio", segmentSeconds: 0,
                             ndiRecordPath: resolvedNDIRecordPath)
            if !e.isRecording { e.isRehearsal = false }
        }
        rehearsal.testFolders = Array(testFolders)
        refreshRecordingCount()
        guard recordingCount > 0 else { return }
        rehearsal.phase = .recording(until: Date().addingTimeInterval(Double(rehearsal.seconds)))
        EventLog.write("ENSAIO iniciado: \(rehearsal.seconds) s, \(recordingCount) quadro(s)")
        let item = DispatchWorkItem { [weak self] in self?.finishRehearsal() }
        rehearsal.timer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(rehearsal.seconds), execute: item)
    }

    func cancelRehearsal() { finishRehearsal(cancelled: true) }

    func finishRehearsal(cancelled: Bool = false) {
        guard case .recording = rehearsal.phase else { return }
        rehearsal.timer?.cancel()
        rehearsal.phase = .finishing
        var records: [RehearsalSlotRecord] = []
        let group = DispatchGroup()
        for e in engines where e.isRehearsal && e.isRecording {
            let c = e.config
            records.append(RehearsalSlotRecord(
                name: c.name, format: c.format,
                expectAudio: c.recordAudio && e.rt.audioChannels > 0,
                expectTimecode: c.effectiveContainer == .mov,
                files: e.recordingFiles, dropped: e.rt.encDropped, error: e.lastError,
                estimatedMbps: Estimator.slotWriteMbps(c, rt: e.rt)))
            group.enter()
            e.stopRecording { group.leave() }
        }
        refreshRecordingCount()
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            if cancelled {
                self.rehearsal.trashTestFiles()
                self.rehearsal.phase = .idle
                EventLog.write("ENSAIO cancelado")
                return
            }
            let secs = Double(self.rehearsal.seconds)
            Task { @MainActor in
                var checks: [RehearsalCheck] = []
                for r in records { checks.append(await RehearsalController.analyze(r, seconds: secs)) }
                self.completeRehearsal(checks)
            }
        }
    }

    private func completeRehearsal(_ checks: [RehearsalCheck]) {
        computeStats()
        let r = rehearsal
        var overall = checks.map(\.level).max() ?? .ok
        var summary: [String] = []
        summary.append(String(format: "CPU do Mac (medida): pico de %.0f%% · núcleos de desempenho %.0f%%", r.maxSystemCPU, r.maxPerfCPU))
        if r.maxSystemCPU > 90 || r.maxPerfCPU > 95 { overall = max(overall, .warn) }
        if r.maxGPU > 0 {
            summary.append(String(format: "GPU (medida): pico de %.0f%%", r.maxGPU))
            if r.maxGPU > 95 { overall = max(overall, .warn) }
        }
        if r.maxProRes > 0 {
            summary.append("Codificação ProRes: pico de \(Int(r.maxProRes * 100))% do teto \(Estimator.proResCapacityMeasured ? "medido" : "estimado")")
            if r.maxProRes > 1 { overall = max(overall, .warn) }
        }
        if r.maxH26x > 0 {
            summary.append("Codificação H.264/HEVC: pico de \(Int(r.maxH26x * 100))% do teto \(Estimator.h26xCapacityMeasured ? "medido" : "estimado")")
            if r.maxH26x > 1 { overall = max(overall, .warn) }
        }
        let link = r.linkMbps > 0 ? r.linkMbps : 1000
        summary.append("Rede (medida na placa): pico de \(formatMbps(r.maxNetwork))"
                       + (r.linkMbps > 0 ? " — \(Int(r.maxNetwork / link * 100))% do link de \(formatLink(r.linkMbps))" : ""))
        if r.maxNetwork > 0.8 * link { overall = max(overall, .warn) }
        for v in stats.volumes {
            summary.append("Disco \(v.name): \(formatBytes(v.freeBytes)) livres — com todos os quadros gravando cabe ≈ \(formatHoursMinutes(v.remainingSec))"
                           + (v.estimatedMbps > 0 && v.estimateMeasured ? " (\(formatMBps(fromMbps: v.estimatedMbps)), pelas taxas medidas no ensaio)" : ""))
            if v.remainingSec < 2 * 3600 { overall = max(overall, .warn) }
        }
        if r.deleteAfter {
            r.trashTestFiles()
            summary.append("Arquivos de teste movidos para o Lixo")
        }
        r.checks = checks
        r.summary = summary
        r.overall = overall
        r.phase = .done
        r.showReport = true
        let label = overall == .ok ? "OK" : (overall == .warn ? "ATENÇÃO" : "PROBLEMAS")
        EventLog.write("ENSAIO concluído: \(label) — " + checks.map { "\($0.title): \($0.level == .ok ? "ok" : $0.lines.joined(separator: "; "))" }.joined(separator: " | "))
    }

    func stopAll(completion: (() -> Void)? = nil) {
        if case .recording = rehearsal.phase { finishRehearsal(cancelled: true) }
        let group = DispatchGroup()
        for e in engines where e.isRecording {
            group.enter()
            e.stopRecording { group.leave() }
        }
        refreshRecordingCount()
        group.notify(queue: .main) { completion?() }
    }

    /// Menor tempo restante previsto entre os discos.
    var forecastMinRemaining: Double {
        stats.volumes.map(\.remainingSec).min() ?? .infinity
    }

    private func updateSleepAssertion() {
        if recordingCount > 0 {
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .userInitiated, .latencyCritical],
                    reason: "Gravação NDI em andamento")
            }
        } else if let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    // MARK: Gravações nativas órfãs (app fechou/travou com NDI Record rodando)

    static func findOrphanNativeRecorders() -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let me = ProcessInfo.processInfo.processIdentifier
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { $0.contains("/Resources/ndi/ndi-record") }
            .compactMap { line in Int32(line.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") }
            .filter { $0 != me }
    }

    func stopOrphans() {
        let pids = orphanPIDs
        orphanPIDs = []
        for pid in pids { kill(pid, SIGINT) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
            for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGTERM) }
        }
    }

    func dismissOrphans() { orphanPIDs = [] }

    // MARK: Web

    func restartWeb() {
        web?.stop()
        web = nil
        webURL = ""
        guard config.webEnabled else { webStatus = "Controle web desligado"; return }
        let w = WebServer(model: self)
        do {
            try w.start(port: config.webPort)
            web = w
            let ips = localIPv4Addresses()
            webURL = ips.first.map { "http://\($0):\(config.webPort)" } ?? ""
            webStatus = ips.isEmpty
                ? "Web: porta \(config.webPort)"
                : ips.map { "http://\($0):\(config.webPort)" }.joined(separator: "  ")
        } catch {
            webStatus = "Web: falha ao abrir porta \(config.webPort) (\(error.localizedDescription))"
        }
    }

    // MARK: Estatísticas e alertas

    private func volumeInfo(_ url: URL) -> (key: String, name: String, free: Int64)? {
        var u = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: u.path) && u.path != "/" { u = u.deletingLastPathComponent() }
        guard let v = try? u.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey,
                                                      .volumeAvailableCapacityForImportantUsageKey,
                                                      .volumeAvailableCapacityKey]) else { return nil }
        let free = Int64(v.volumeAvailableCapacity ?? 0)
        return (v.volume?.path ?? u.path, v.volumeName ?? u.lastPathComponent, free)
    }

    /// Taxa de gravação por destino deste slot: medida (agora ou numa gravação anterior igual) ou estimada.
    func bestSlotMbps(_ e: SlotEngine) -> (mbps: Double, measured: Bool) {
        if e.isRecording, let m = e.measuredMbps { return (m, true) }
        let v = e.rt.video
        if let r = measuredRates[e.id], r.matches(format: e.config.format, bitrate: e.config.bitrateMbps, video: v) {
            return (r.mbps, true)
        }
        if e.config.format.isNative, let r = measuredNDI[e.config.sourceName],
           r.matches(format: .nativeNDI, bitrate: 0, video: v) {
            return (r.mbps, true)
        }
        return (Estimator.slotWriteMbps(e.config, rt: e.rt), false)
    }

    /// Fluxo NDI completo de uma fonte: medido em gravação nativa anterior, senão estimado.
    private func ndiStreamMbps(source: String, video v: VideoInfo) -> Double {
        if let r = measuredNDI[source], r.matches(format: .nativeNDI, bitrate: 0, video: v) { return r.mbps }
        return Estimator.ndiFullMbps(w: v.width, h: v.height, fps: v.fps)
    }

    private static func changed(_ a: Double?, _ b: Double?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (x?, y?): return abs(x - y) > max(0.5, y * 0.02)
        default: return true
        }
    }

    func computeStats() {
        refreshRecordingCount()
        var s = GlobalStats()
        let tel = Telemetry.shared.latest
        s.tel = tel
        s.systemCPU = tel.systemCPU
        s.appCPU = tel.appShare
        let recording = recordingCount > 0
        s.forecastMode = !recording
        let considered = engines.filter { recording ? $0.isRecording : canRecord($0) }
        let nowDate = Date()
        let nowCF = CFAbsoluteTimeGetCurrent()

        // o que medir no próximo segundo: arquivos em gravação e volumes de destino
        var watchFiles: [UUID: [URL]] = [:]
        for e in engines where e.isRecording { watchFiles[e.id] = e.activeRecordingFiles() }
        var watchRoots: [URL] = []
        var seenRoots = Set<String>()
        for e in engines where e.isRecording || canRecord(e) {
            for r in destinationRoots(for: e.config) where seenRoots.insert(r.path).inserted { watchRoots.append(r) }
        }
        Telemetry.shared.watch(files: watchFiles, volumes: watchRoots)

        // taxa real de cada slot (por destino) e memória para as próximas previsões
        for e in engines {
            var m: Double?
            if e.isRecording, let total = tel.slotWriteMbps[e.id], let start = e.recordStart,
               nowDate.timeIntervalSince(start) >= 8 {
                let v = total / Double(max(1, e.recordingFiles.count))
                m = v
                // a partir de 15 s a taxa já é confiável: o ensaio (30 s) também alimenta as previsões
                if nowDate.timeIntervalSince(start) >= 15, v > 0, e.rt.video.width > 0 {
                    let r = MeasuredRate(format: e.config.format, bitrate: e.config.bitrateMbps, video: e.rt.video, mbps: v)
                    measuredRates[e.id] = r
                    if e.config.format.isNative && !e.activeSource.isEmpty { measuredNDI[e.activeSource] = r }
                }
            }
            if Self.changed(e.measuredMbps, m) { e.measuredMbps = m }
        }

        // discos: espaço livre real + taxa medida (gravando) ou prevista
        var vols: [String: VolumeStat] = [:]
        var volCache: [String: (key: String, name: String, free: Int64)] = [:]
        var anyMeasured = false
        for e in considered {
            let rate = bestSlotMbps(e)
            if e.isRecording && rate.measured { anyMeasured = true }
            for root in destinationRoots(for: e.config) where FileManager.default.fileExists(atPath: root.path) {
                let info: (key: String, name: String, free: Int64)
                if let cached = volCache[root.path] {
                    info = cached
                } else if let fresh = volumeInfo(root) {
                    volCache[root.path] = fresh
                    info = fresh
                } else { continue }
                var v = vols[info.key] ?? VolumeStat(id: info.key, name: info.name, freeBytes: info.free)
                v.estimatedMbps += rate.mbps
                v.estimateMeasured = v.estimateMeasured && rate.measured
                vols[info.key] = v
            }
        }
        for (k, var v) in vols {
            if let t = tel.volumes[k] {
                v.freeBytes = t.free
                v.freeWithPurgeable = t.freeWithPurgeable
                v.appMeasuredMbps = t.appWriteMbps
                v.freeDropMbps = t.freeDropMbps
                v.io = t.io
            }
            if recording, anyMeasured, let app = v.appMeasuredMbps {
                // o que realmente enche o disco: os arquivos do app ou, se for maior, a queda do espaço livre
                // (inclui Logic, conversões e outros apps gravando no mesmo disco)
                v.writeMbps = max(app, v.freeDropMbps ?? 0)
                v.measured = true
            } else {
                v.writeMbps = v.estimatedMbps
            }
            vols[k] = v
        }
        s.volumes = vols.values.sorted { $0.name < $1.name }
        s.totalWriteMbps = s.volumes.map(\.writeMbps).reduce(0, +)

        // codificação: vazão real do codificador durante a gravação, estimativa antes
        var pr = EncodeStat(), hx = EncodeStat()
        var estPR = 0.0, estHX = 0.0, nPR = 0, nHX = 0
        for e in considered {
            if e.config.format.isProRes { estPR += Estimator.encodeMpx(e.config, rt: e.rt); nPR += 1 }
            if e.config.format.usesBitrate { estHX += Estimator.encodeMpx(e.config, rt: e.rt); nHX += 1 }
        }
        for e in engines {
            guard e.isRecording, let c = e.encoderCounters() else { encPrev[e.id] = nil; continue }
            let prev = encPrev[e.id]
            encPrev[e.id] = (c: c, t: nowCF)
            guard let p = prev, nowCF > p.t, c.mpx >= p.c.mpx else { continue }
            let mpxps = (c.mpx - p.c.mpx) / (nowCF - p.t)
            var t = c.format.isProRes ? pr : hx
            t.streams += 1
            t.mpxPerSec += mpxps
            t.latencyMs = max(t.latencyMs, c.latencyMs)
            t.queue = max(t.queue, c.maxInFlight)
            if let hw = c.hardware { t.hardware = (t.hardware ?? true) && hw }
            t.measured = true
            if c.format.isProRes { pr = t } else { hx = t }
        }
        if !pr.measured { pr.mpxPerSec = estPR; pr.streams = nPR }
        if !hx.measured { hx.mpxPerSec = estHX; hx.streams = nHX }
        pr.load = pr.mpxPerSec / Estimator.proResCapacityMpx
        hx.load = hx.mpxPerSec / Estimator.h26xCapacityMpx
        s.proRes = pr
        s.h26x = hx

        // rede: medida na placa; antes de gravar, soma o que a gravação vai acrescentar
        // (cada gravação NDI nativa abre um fluxo completo por destino; ProRes/H.264 já recebem em banda cheia)
        s.networkMbps = tel.netInMbps
        s.networkOutMbps = tel.netOutMbps
        s.linkMbps = tel.linkMbps
        var extra = 0.0
        if !recording {
            for e in considered where e.config.format.isNative {
                let dests = destinationRoots(for: e.config).filter { FileManager.default.fileExists(atPath: $0.path) }.count
                extra += ndiStreamMbps(source: e.config.sourceName, video: e.rt.video) * Double(max(1, dests))
            }
        }
        s.networkForecastMbps = tel.netInMbps + extra
        let net = recording ? s.networkMbps : s.networkForecastMbps

        // alertas — cada um com uma chave estável (permite fechar sem voltar a cada segundo).
        // Antes de gravar são só previsão: nunca aparecem como críticos.
        var alerts: [AlertItem] = []
        let prefix = recording ? "" : "Previsão: "
        var missingRoots = Set<String>()
        for e in considered {
            for r in destinationRoots(for: e.config) where !FileManager.default.fileExists(atPath: r.path) {
                missingRoots.insert(r.path)
            }
        }
        for m in missingRoots.sorted() {
            alerts.append(AlertItem(key: "missing:\(m)",
                                    text: "Destino de gravação não encontrado (disco desconectado?): \(m)", critical: true))
        }
        for v in s.volumes {
            let rem = v.remainingSec
            if v.freeBytes < 5_000_000_000 {
                alerts.append(AlertItem(key: "disk:\(v.id)",
                                        text: "Disco \(v.name) quase cheio (\(formatBytes(v.freeBytes)) livres)", critical: true))
            } else if rem < 60 * 60 {
                alerts.append(AlertItem(key: "disk:\(v.id)",
                                        text: "\(prefix)Disco \(v.name) enche em \(formatHoursMinutes(rem))\(v.measured ? " (pela gravação medida)" : "")",
                                        critical: recording && rem < 15 * 60))
            }
        }
        let prMeasured = Estimator.proResCapacityMeasured, hxMeasured = Estimator.h26xCapacityMeasured
        if pr.load > (prMeasured ? 0.85 : 1.0) {
            alerts.append(AlertItem(key: "prores",
                                    text: "\(prefix)ProRes \(Int(pr.mpxPerSec)) Mpx/s = \(Int(pr.load * 100))% do teto \(prMeasured ? "medido" : "estimado") deste Mac — risco de perder quadros",
                                    critical: recording && pr.load > (prMeasured ? 1.0 : 1.3)))
        }
        if hx.load > (hxMeasured ? 0.85 : 1.0) {
            alerts.append(AlertItem(key: "h26x",
                                    text: "\(prefix)H.264/HEVC \(Int(hx.mpxPerSec)) Mpx/s = \(Int(hx.load * 100))% do teto \(hxMeasured ? "medido" : "estimado") — risco de perder quadros",
                                    critical: recording && hx.load > (hxMeasured ? 1.0 : 1.3)))
        }
        if s.systemCPU > 90 {
            alerts.append(AlertItem(key: "cpu", text: "CPU do Mac em \(Int(s.systemCPU))% (núcleos de desempenho \(Int(tel.perfAvg))%)",
                                    critical: recording && s.systemCPU > 97))
        } else if tel.perfCount > 0 && tel.perfAvg > 95 {
            alerts.append(AlertItem(key: "cpu", text: "Núcleos de desempenho em \(Int(tel.perfAvg))% — pouca folga para gravação e plugins",
                                    critical: false))
        }
        if let g = tel.gpu, g > 95 {
            alerts.append(AlertItem(key: "gpu", text: "GPU em \(Int(g))% — a exibição pode travar. Limite a exibição a 30 fps ou use baixa banda nos quadros",
                                    critical: false))
        }
        if tel.memPressure >= 4 {
            alerts.append(AlertItem(key: "mem", text: "Memória do Mac em pressão crítica — feche apps que não estão em uso",
                                    critical: recording))
        } else if tel.memPressure == 2 {
            alerts.append(AlertItem(key: "mem", text: "Memória do Mac em pressão alta (\(formatBytes(Int64(tel.memUsed))) de \(formatBytes(Int64(tel.memTotal))))",
                                    critical: false))
        }
        if tel.thermal >= 2 {
            alerts.append(AlertItem(key: "thermal",
                                    text: tel.thermal >= 3
                                        ? "Mac em temperatura crítica — o macOS está reduzindo muito o desempenho (risco de falhas no Logic e na gravação)"
                                        : "Mac quente — o macOS está reduzindo o desempenho. Pode causar falhas de áudio no Logic mesmo sem a CPU no máximo",
                                    critical: recording && tel.thermal >= 3))
        }
        if tel.lowPowerMode {
            alerts.append(AlertItem(key: "lowpower", text: "Modo de Pouca Energia ligado — desempenho reduzido. Desligue em Ajustes › Bateria",
                                    critical: false))
        }
        if tel.onBattery && (recording || !considered.isEmpty) {
            alerts.append(AlertItem(key: "battery", text: "Mac na bateria — ligue na tomada para gravar",
                                    critical: false))
        }
        let link = tel.linkMbps > 0 ? tel.linkMbps : 1000
        let linkText = tel.linkMbps > 0 ? formatLink(tel.linkMbps) : "1 GbE (presumido)"
        if net > 0.8 * link {
            let pct = Int(net / link * 100)
            let text = recording
                ? "Rede recebendo \(formatMbps(net)) — \(pct)% do link de \(linkText). Deixe os quadros só de exibição em baixa banda ou use rede mais rápida"
                : "Previsão: ao gravar, a rede deve receber ≈ \(formatMbps(net)) — \(pct)% do link de \(linkText)"
            alerts.append(AlertItem(key: "net", text: text, critical: recording && net > 0.92 * link))
        }
        for e in engines {
            // quadros descartados: avisa só enquanto o número estiver aumentando
            if e.isRecording {
                let n = e.rt.encDropped
                let prev = dropTrack[e.id]
                if prev == nil || prev!.count != n { dropTrack[e.id] = (n, nowDate) }
                if n > 0, let t = dropTrack[e.id], nowDate.timeIntervalSince(t.changedAt) < 15 {
                    alerts.append(AlertItem(key: "drops:\(e.id)",
                                            text: "\(e.config.name): perdendo quadros na gravação (\(n) até agora)", critical: false))
                }
            } else {
                dropTrack[e.id] = nil
            }
            if e.isRecording && !e.config.format.isNative && !e.rt.signal.showsPicture {
                alerts.append(AlertItem(key: "nosignal:\(e.id)", text: "\(e.config.name): gravando sem sinal", critical: true))
            }
            if e.isRecording, let err = e.lastError, !err.hasPrefix("Aviso") {
                alerts.append(AlertItem(key: "err:\(e.id):\(err)", text: "\(e.config.name): \(err)", critical: true))
            }
        }
        s.alerts = alerts      // o ensaio registra tudo, sem espera
        logPerformance(s)
        if case .recording = rehearsal.phase { rehearsal.noteStats(s) }
        // Só mostra o que dura: crítico após 5 s, atenção após 8 s; some 3 s depois de resolver.
        let shown = debounceAlerts(alerts, now: nowDate)
        s.alerts = shown
        let critKeys = Set(shown.filter(\.critical).map(\.key))
        for a in shown where a.critical && !loggedCritical.contains(a.key) { EventLog.write("ALERTA: \(a.text)") }
        loggedCritical = critKeys
        statsStore.prune(active: Set(shown.map(\.key)))
        if s != statsStore.stats { statsStore.stats = s }
    }
}

// MARK: - Persistência

/// Configurações em ~/Library/Application Support/NDIRec — pasta do usuário, fora do app:
/// reinstalar ou atualizar o NDI Rec não apaga nada. Guarda também cópias de segurança.
final class ConfigStore {
    static let folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("NDIRec", isDirectory: true)
    private var url: URL { Self.folder.appendingPathComponent("config.json") }
    private var backupsFolder: URL { Self.folder.appendingPathComponent("Backups", isDirectory: true) }
    private let maxBackups = 30
    private var backedUpThisLaunch = false
    /// Preenchido quando a configuração precisou ser recuperada.
    private(set) var loadNote: String?

    private func encode(_ c: AppConfig) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(c)
    }

    private func decode(_ d: Data) -> AppConfig? {
        try? JSONDecoder().decode(AppConfig.self, from: d)
    }

    func read(_ file: URL) -> AppConfig? {
        guard let d = try? Data(contentsOf: file) else { return nil }
        return decode(d)
    }

    func load() -> AppConfig? {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: url) {
            if let c = decode(d) {
                backup(d)          // uma cópia por abertura do app
                return c
            }
            // Arquivo existe mas não pôde ser lido: guarda para análise e nunca sobrescreve sem cópia.
            let bad = Self.folder.appendingPathComponent("config ilegível \(FileNaming.stamp(Date())).json")
            try? fm.copyItem(at: url, to: bad)
            EventLog.write("Configuração ilegível guardada em \(bad.path)")
            for b in backups() {
                if let c = read(b) {
                    loadNote = "O arquivo de configurações estava danificado. Recuperei a cópia de segurança de \(b.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "config ", with: ""))."
                    EventLog.write("Configuração recuperada de \(b.path)")
                    return c
                }
            }
            loadNote = "O arquivo de configurações estava danificado e não havia cópia de segurança. Comecei com a configuração padrão (o arquivo antigo foi guardado na pasta de configurações)."
            return nil
        }
        // Sem config.json (apagado?): usa a cópia de segurança mais recente, se houver.
        for b in backups() {
            if let c = read(b) {
                loadNote = "Configurações restauradas da cópia de segurança mais recente."
                EventLog.write("config.json ausente — restaurado de \(b.path)")
                return c
            }
        }
        return nil
    }

    func save(_ c: AppConfig) {
        guard let d = encode(c) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? d.write(to: url, options: .atomic)
    }

    func export(_ c: AppConfig, to file: URL) throws {
        guard let d = encode(c) else { throw RecError.msg("Não foi possível gerar o arquivo.") }
        try d.write(to: file, options: .atomic)
    }

    /// Cópia imediata do config atual (ex.: antes de importar outro).
    func backupNow() {
        backedUpThisLaunch = false
        if let d = try? Data(contentsOf: url) { backup(d) }
    }

    /// Cópias em Backups/, mais recentes primeiro (o nome contém data e hora).
    func backups() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: backupsFolder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func backup(_ data: Data) {
        guard !backedUpThisLaunch else { return }
        backedUpThisLaunch = true
        let fm = FileManager.default
        try? fm.createDirectory(at: backupsFolder, withIntermediateDirectories: true)
        let existing = backups()
        if let last = existing.first, let ld = try? Data(contentsOf: last), ld == data { return }
        let dst = backupsFolder.appendingPathComponent("config \(FileNaming.stamp(Date())).json")
        try? data.write(to: dst, options: .atomic)
        for old in backups().dropFirst(maxBackups) { try? fm.removeItem(at: old) }
    }
}
