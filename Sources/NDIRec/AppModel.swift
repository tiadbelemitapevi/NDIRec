import Foundation
import AppKit

struct VolumeStat: Identifiable, Equatable {
    var id: String
    var name: String
    var freeBytes: Int64
    var writeMbps: Double
    var remainingSec: Double {
        writeMbps > 0 ? Double(freeBytes) * 8 / (writeMbps * 1e6) : .infinity
    }
}

struct AlertItem: Identifiable, Equatable {
    /// Identifica o "tipo" do aviso (ex.: "disk:SanDisk"), estável mesmo quando o texto muda.
    var key: String
    var text: String
    var critical: Bool
    var id: String { key }
}

struct GlobalStats: Equatable {
    var appCPU: Double = 0           // % do Mac inteiro usado pelo NDI Rec
    var systemCPU: Double = 0        // % do Mac inteiro
    var volumes: [VolumeStat] = []
    var networkMbps: Double = 0
    var proResLoad: Double = 0       // fração da capacidade estimada
    var h26xLoad: Double = 0
    var alerts: [AlertItem] = []
    var forecastMode = true          // true = previsão (nada gravando)
    var totalWriteMbps: Double = 0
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
    private let store = ConfigStore()
    private var web: WebServer?
    private var statsTimer: Timer?
    private var cpuMeter = CPUMeter()
    private var sysMeter = SystemCPUMeter()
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
        let webChanged = g.webEnabled != config.webEnabled || g.webPort != config.webPort
        var n = g
        n.slots = config.slots
        n.immersive = config.immersive
        n.columns = config.columns
        n.autoColumns = config.autoColumns
        config = n
        save()
        engines.forEach { $0.setPreviewOptions(maxFps: config.previewMaxFps, smooth: config.smoothPreview) }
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
        guard recordingCount == 0, !rehearsal.isActive else { return }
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
        summary.append(String(format: "CPU do Mac: pico de %.0f%%", r.maxSystemCPU))
        if r.maxSystemCPU > 90 { overall = max(overall, .warn) }
        if r.maxProRes > 0 {
            summary.append("Codificação ProRes: pico de \(Int(r.maxProRes * 100))% da capacidade estimada")
            if r.maxProRes > 1 { overall = max(overall, .warn) }
        }
        if r.maxH26x > 0 {
            summary.append("Codificação H.264/HEVC: pico de \(Int(r.maxH26x * 100))% da capacidade estimada")
            if r.maxH26x > 1 { overall = max(overall, .warn) }
        }
        summary.append("Rede estimada: pico de \(Int(r.maxNetwork)) Mbps" + (r.maxNetwork > 900 ? " — acima de 1 GbE" : ""))
        if r.maxNetwork > 900 { overall = max(overall, .warn) }
        for v in stats.volumes {
            summary.append("Disco \(v.name): \(formatBytes(v.freeBytes)) livres — com todos os quadros gravando cabe ≈ \(formatHoursMinutes(v.remainingSec))")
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
        let important = v.volumeAvailableCapacityForImportantUsage ?? 0
        let free = important > 0 ? important : Int64(v.volumeAvailableCapacity ?? 0)
        return (v.volume?.path ?? u.path, v.volumeName ?? u.lastPathComponent, free)
    }

    func computeStats() {
        refreshRecordingCount()
        var s = GlobalStats()
        s.appCPU = cpuMeter.sample()
        s.systemCPU = sysMeter.sample()
        let recording = recordingCount > 0
        s.forecastMode = !recording
        let considered = engines.filter { recording ? $0.isRecording : canRecord($0) }

        var vols: [String: VolumeStat] = [:]
        var volCache: [String: (key: String, name: String, free: Int64)] = [:]
        var proRes = 0.0, h26x = 0.0
        for e in considered {
            let mbps = Estimator.slotWriteMbps(e.config, rt: e.rt)
            for root in destinationRoots(for: e.config) where FileManager.default.fileExists(atPath: root.path) {
                let info: (key: String, name: String, free: Int64)
                if let cached = volCache[root.path] {
                    info = cached
                } else if let fresh = volumeInfo(root) {
                    volCache[root.path] = fresh
                    info = fresh
                } else { continue }
                var v = vols[info.key] ?? VolumeStat(id: info.key, name: info.name, freeBytes: info.free, writeMbps: 0)
                v.writeMbps += mbps
                vols[info.key] = v
                s.totalWriteMbps += mbps
            }
            if e.config.format.isProRes { proRes += Estimator.encodeMpx(e.config, rt: e.rt) }
            if e.config.format.usesBitrate { h26x += Estimator.encodeMpx(e.config, rt: e.rt) }
        }
        s.volumes = vols.values.sorted { $0.name < $1.name }
        s.proResLoad = proRes / Estimator.proResCapacityMpx
        s.h26xLoad = h26x / Estimator.h26xCapacityMpx

        // rede: cada receptor + processos NDI Record (cada um recebe o fluxo completo)
        // cada FONTE é recebida uma vez (receptor compartilhado), não cada quadro
        var net = 0.0
        for src in ReceiverHub.shared.activeSources() {
            let v = engines.first { $0.activeSource == src.source && $0.rt.video.width > 0 }?.rt.video ?? VideoInfo()
            net += src.full ? Estimator.ndiFullMbps(w: v.width, h: v.height, fps: v.fps) : 4
        }
        // o NDI Record nativo abre a sua própria conexão por destino
        for e in engines where e.isRecording && e.config.format.isNative {
            let v = e.rt.video
            net += Estimator.ndiFullMbps(w: v.width, h: v.height, fps: v.fps) * Double(destinationRoots(for: e.config).count)
        }
        s.networkMbps = net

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
                                        text: "\(prefix)Disco \(v.name) enche em \(formatHoursMinutes(rem))",
                                        critical: recording && rem < 15 * 60))
            }
        }
        if s.proResLoad > 1.0 {
            alerts.append(AlertItem(key: "prores",
                                    text: "\(prefix)Carga ProRes ≈ \(Int(s.proResLoad * 100))% da capacidade estimada deste Mac — risco de perder quadros",
                                    critical: recording && s.proResLoad > 1.3))
        }
        if s.h26xLoad > 1.0 {
            alerts.append(AlertItem(key: "h26x",
                                    text: "\(prefix)Carga H.264/HEVC ≈ \(Int(s.h26xLoad * 100))% da capacidade estimada — risco de perder quadros",
                                    critical: recording && s.h26xLoad > 1.3))
        }
        if s.systemCPU > 90 {
            alerts.append(AlertItem(key: "cpu", text: "CPU do Mac em \(Int(s.systemCPU))% há alguns segundos",
                                    critical: recording && s.systemCPU > 97))
        }
        if net > 900 {
            alerts.append(AlertItem(key: "net",
                                    text: "Rede estimada \(Int(net)) Mbps — acima de 1 GbE. Use 2,5/10 GbE ou deixe os quadros só de exibição em baixa banda",
                                    critical: recording && net > 1500))
        }
        let nowDate = Date()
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
