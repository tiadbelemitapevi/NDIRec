import Foundation
import Darwin
import CSys
import SystemConfiguration

// MARK: - Tipos

struct CoreLoad: Equatable, Identifiable {
    var index: Int
    var efficiency: Bool
    var load: Double                 // 0…100
    var id: Int { index }
}

/// Uso de um grupo de processos do app (100% = um núcleo inteiro, como no Monitor de Atividade).
struct ProcUsage: Equatable, Identifiable {
    var name: String
    var count: Int
    var cpu: Double
    var memory: UInt64
    var id: String { name }
}

struct NetIfaceStat: Equatable, Identifiable {
    var bsd: String                  // en0, en7…
    var name: String                 // "Ethernet", "Wi-Fi", "USB 10/100/1G/2.5G LAN"…
    var inMbps: Double
    var outMbps: Double
    var linkMbps: Double             // velocidade do link (0 = a placa não informa)
    var id: String { bsd }
}

struct DiskIOStat: Equatable {
    var bsd: String
    var writeMBps: Double            // todos os apps
    var readMBps: Double
    var writeLatencyMs: Double?      // tempo médio por operação de escrita
}

struct VolumeTelemetry: Equatable {
    var key: String                  // caminho do volume (/Volumes/SanDisk)
    var name: String
    var free: Int64                  // livre de verdade agora
    var freeWithPurgeable: Int64     // + espaço que o macOS consegue liberar
    var freeDropMbps: Double?        // quanto o espaço livre está caindo (todos os apps), média ~60 s
    var appWriteMbps: Double?        // gravação MEDIDA do NDI Rec neste volume (crescimento dos arquivos)
    var io: DiskIOStat?
}

struct TelemetrySnapshot: Equatable {
    var cores: [CoreLoad] = []
    var systemCPU = 0.0
    var effAvg = 0.0
    var perfAvg = 0.0
    var appCPU = 0.0                 // NDI Rec + NDI Record + FFmpeg (100% = 1 núcleo)
    var processes: [ProcUsage] = []
    var appMemory: UInt64 = 0
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = 0
    var memPressure = 1              // 1 normal · 2 atenção · 4 crítica
    var gpu: Double?
    var interfaces: [NetIfaceStat] = []
    var netInMbps = 0.0
    var netOutMbps = 0.0
    var linkMbps = 0.0               // link da interface com mais tráfego
    var thermal = 0                  // 0 normal · 1 morno · 2 quente (macOS reduz desempenho) · 3 crítico
    var lowPowerMode = false
    var onBattery = false
    var slotWriteMbps: [UUID: Double] = [:]   // total de todos os destinos do slot
    var volumes: [String: VolumeTelemetry] = [:]
    var valid = false

    var effCount: Int { cores.filter(\.efficiency).count }
    var perfCount: Int { cores.filter { !$0.efficiency }.count }
    /// Uso do app como fração do Mac inteiro (0…100).
    var appShare: Double { cores.isEmpty ? 0 : appCPU / Double(cores.count) }
}

// MARK: - Coleta

/// Mede o Mac de verdade, uma vez por segundo, numa fila de baixa prioridade (núcleos de eficiência).
/// Tudo com APIs públicas: tiques por núcleo, contadores da placa de rede, estatísticas do disco físico,
/// GPU pelo IOAccelerator e crescimento real dos arquivos gravados.
final class Telemetry {
    static let shared = Telemetry()

    private let queue = DispatchQueue(label: "ndirec.telemetry", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var _latest = TelemetrySnapshot()
    private var watchFiles: [UUID: [URL]] = [:]
    private var watchVolumes: [URL] = []

    var latest: TelemetrySnapshot {
        lock.lock(); defer { lock.unlock() }
        return _latest
    }

    /// Arquivos em gravação (por slot) e pastas de destino a acompanhar.
    func watch(files: [UUID: [URL]], volumes: [URL]) {
        lock.lock()
        watchFiles = files
        watchVolumes = volumes
        lock.unlock()
    }

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.3, repeating: 1.0, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    // Estado das amostras anteriores (só acessado na fila).
    private lazy var coreKinds: [Bool] = Self.detectCoreKinds()
    private var lastTicks: [(busy: UInt32, total: UInt32)] = []
    private var lastSampleAt: CFAbsoluteTime = 0
    private var lastProc: [Int32: UInt64] = [:]
    private let tbFactor = csys_abs_to_ns()
    private lazy var unitToNs: Double = tbFactor
    private var lastSelfRaw: UInt64?
    private var lastSelfCPU: Double?
    private var lastNet: [String: (i: UInt64, o: UInt64)] = [:]
    private var ifaceNames: [String: String] = [:]
    private var ifaceNamesAt: CFAbsoluteTime = 0
    private var fileSizes: [String: Int64] = [:]
    private var fileVolume: [String: String] = [:]           // pasta → chave do volume
    private var slotBytes: [UUID: [(t: CFAbsoluteTime, total: Int64)]] = [:]
    private var slotTotal: [UUID: Int64] = [:]
    private var volBytes: [String: [(t: CFAbsoluteTime, total: Int64)]] = [:]
    private var volTotal: [String: Int64] = [:]
    private var freeRing: [String: [(t: CFAbsoluteTime, free: Int64)]] = [:]
    private var lastDisk: [String: (t: CFAbsoluteTime, r: UInt64, w: UInt64, ow: UInt64, tw: UInt64)] = [:]

    static let rateWindow: CFAbsoluteTime = 20      // janela da taxa de gravação medida
    static let freeWindow: CFAbsoluteTime = 60      // janela da queda de espaço livre

    private func sample() {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = lastSampleAt > 0 ? now - lastSampleAt : 0
        lastSampleAt = now
        lock.lock()
        let files = watchFiles
        let roots = watchVolumes
        lock.unlock()

        var s = TelemetrySnapshot()
        sampleCPU(&s)
        sampleProcesses(&s, dt: dt)
        sampleMemory(&s)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: s.thermal = 0
        case .fair: s.thermal = 1
        case .serious: s.thermal = 2
        case .critical: s.thermal = 3
        @unknown default: s.thermal = 0
        }
        s.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        s.onBattery = csys_on_battery() == 1
        let g = csys_gpu_utilization()
        s.gpu = g >= 0 ? min(100, g) : nil
        sampleNetwork(&s, dt: dt, now: now)
        sampleFiles(&s, files: files, now: now)
        sampleVolumes(&s, roots: roots, now: now)
        s.valid = dt > 0

        lock.lock(); _latest = s; lock.unlock()
    }

    // MARK: CPU por núcleo

    /// true = núcleo de eficiência. Lê o tipo de cada núcleo no IODeviceTree;
    /// se não der, usa o padrão do Apple Silicon (eficiência numerados primeiro).
    private static func detectCoreKinds() -> [Bool] {
        let count = max(1, ProcessInfo.processInfo.processorCount)
        var buf = [CChar](repeating: 0, count: count)
        _ = csys_core_types(&buf, Int32(count))
        let eCount = Estimator.sysctlInt("hw.perflevel1.logicalcpu")
        let e = CChar(UInt8(ascii: "E")), p = CChar(UInt8(ascii: "P"))
        return (0..<count).map { i in
            if buf[i] == e { return true }
            if buf[i] == p { return false }
            return i < eCount
        }
    }

    private func sampleCPU(_ s: inout TelemetrySnapshot) {
        let count = max(1, ProcessInfo.processInfo.processorCount)
        var busy = [UInt32](repeating: 0, count: count)
        var total = [UInt32](repeating: 0, count: count)
        let n = Int(csys_cpu_ticks(&busy, &total, Int32(count)))
        guard n > 0 else { return }
        var cores: [CoreLoad] = []
        var sumBusy = 0.0, sumTotal = 0.0
        if lastTicks.count == n {
            for i in 0..<n {
                let db = Double(busy[i] &- lastTicks[i].busy)
                let dtot = Double(total[i] &- lastTicks[i].total)
                let load = dtot > 0 ? min(100, db / dtot * 100) : 0
                sumBusy += db; sumTotal += dtot
                cores.append(CoreLoad(index: i, efficiency: i < coreKinds.count ? coreKinds[i] : false, load: load))
            }
        }
        lastTicks = (0..<n).map { (busy: busy[$0], total: total[$0]) }
        s.cores = cores
        guard !cores.isEmpty else { return }
        s.systemCPU = sumTotal > 0 ? sumBusy / sumTotal * 100 : 0
        let e = cores.filter(\.efficiency), p = cores.filter { !$0.efficiency }
        s.effAvg = e.isEmpty ? 0 : e.map(\.load).reduce(0, +) / Double(e.count)
        s.perfAvg = p.isEmpty ? 0 : p.map(\.load).reduce(0, +) / Double(p.count)
    }

    // MARK: Processos do app (NDI Rec + NDI Record + FFmpeg)

    private static func friendlyName(_ raw: String) -> String {
        let l = raw.lowercased()
        if l.contains("ndi-record") || l.contains("ndi record") || l.contains("recording") { return "NDI Record (gravação nativa)" }
        if l.contains("ffmpeg") { return "FFmpeg (conversão)" }
        return raw.isEmpty ? "outro" : raw
    }

    private func sampleProcesses(_ s: inout TelemetrySnapshot, dt: CFAbsoluteTime) {
        let me = getpid()
        var kids = [Int32](repeating: 0, count: 64)
        let nk = Int(csys_child_pids(me, &kids, 64))
        let pids = [me] + Array(kids.prefix(max(0, nk)))
        var seen: [Int32: UInt64] = [:]
        var groups: [String: ProcUsage] = [:]

        for pid in pids {
            var raw: UInt64 = 0, foot: UInt64 = 0
            var nameBuf = [CChar](repeating: 0, count: 128)
            guard csys_proc_usage(pid, &raw, &foot, &nameBuf, 128) == 0 else { continue }
            seen[pid] = raw
            var cpu = 0.0
            let label: String
            if pid == me {
                label = "NDI Rec"
                // o próprio processo: getrusage (microssegundos, exato) e calibra a unidade do kernel
                let ru = CPUMeter.cpuTime()
                if let l = lastSelfCPU, dt > 0 { cpu = max(0, (ru - l) / dt * 100) }
                if let lr = lastSelfRaw, let l = lastSelfCPU, raw > lr {
                    let dNs = (ru - l) * 1e9
                    if dNs > 2e7 {
                        let r = dNs / Double(raw - lr)
                        if abs(r - tbFactor) / tbFactor < 0.35 { unitToNs = tbFactor }
                        else if abs(r - 1) < 0.35 { unitToNs = 1 }
                    }
                }
                lastSelfCPU = ru
                lastSelfRaw = raw
            } else {
                label = Self.friendlyName(String(cString: nameBuf))
                if let prev = lastProc[pid], dt > 0, raw >= prev {
                    cpu = Double(raw - prev) * unitToNs / (dt * 1e9) * 100
                }
            }
            var g = groups[label] ?? ProcUsage(name: label, count: 0, cpu: 0, memory: 0)
            g.count += 1
            g.cpu += cpu
            g.memory += foot
            groups[label] = g
        }
        lastProc = seen
        let list = groups.values.sorted {
            if $0.name == "NDI Rec" { return true }
            if $1.name == "NDI Rec" { return false }
            return $0.cpu > $1.cpu
        }
        s.processes = list
        s.appCPU = list.map(\.cpu).reduce(0, +)
        s.appMemory = list.map(\.memory).reduce(0, +)
    }

    // MARK: Memória

    private func sampleMemory(_ s: inout TelemetrySnapshot) {
        var app: UInt64 = 0, wired: UInt64 = 0, comp: UInt64 = 0, total: UInt64 = 0
        var pressure: Int32 = 1
        guard csys_memory(&app, &wired, &comp, &total, &pressure) == 0 else { return }
        s.memUsed = app + wired + comp          // "Memória usada" do Monitor de Atividade
        s.memTotal = total
        s.memPressure = Int(pressure)
    }

    // MARK: Rede (contadores reais da placa)

    private static func isPhysical(_ bsd: String) -> Bool {
        // en* = Ethernet, Wi-Fi, adaptadores USB/Thunderbolt. Fora: loopback, VPN, AirDrop, bridge.
        bsd.hasPrefix("en")
    }

    private func refreshInterfaceNames(now: CFAbsoluteTime) {
        guard now - ifaceNamesAt > 30 else { return }
        ifaceNamesAt = now
        let all = SCNetworkInterfaceCopyAll() as! [SCNetworkInterface]
        var m: [String: String] = [:]
        for i in all {
            if let b = SCNetworkInterfaceGetBSDName(i) as String?,
               let n = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? {
                m[b] = n
            }
        }
        ifaceNames = m
    }

    private func sampleNetwork(_ s: inout TelemetrySnapshot, dt: CFAbsoluteTime, now: CFAbsoluteTime) {
        refreshInterfaceNames(now: now)
        var buf = [csys_iface](repeating: csys_iface(), count: 64)
        let n = Int(csys_net_read(&buf, 64))
        var list: [NetIfaceStat] = []
        var next: [String: (i: UInt64, o: UInt64)] = [:]
        for k in 0..<max(0, n) {
            let f = buf[k]
            let bsd = withUnsafeBytes(of: f.name) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            guard f.up != 0, f.loopback == 0, Self.isPhysical(bsd) else { continue }
            next[bsd] = (i: f.ibytes, o: f.obytes)
            guard let prev = lastNet[bsd], dt > 0 else { continue }
            let di = f.ibytes >= prev.i ? f.ibytes - prev.i : 0      // contador zerado: ignora
            let dout = f.obytes >= prev.o ? f.obytes - prev.o : 0
            let inM = Double(di) * 8 / dt / 1e6
            let outM = Double(dout) * 8 / dt / 1e6
            // só mostra interfaces com tráfego ou com link conhecido (evita listar portas ociosas)
            guard inM + outM > 0.05 || f.baudrate > 0 else { continue }
            list.append(NetIfaceStat(bsd: bsd, name: ifaceNames[bsd] ?? bsd,
                                     inMbps: inM, outMbps: outM, linkMbps: Double(f.baudrate) / 1e6))
        }
        lastNet = next
        list.sort { $0.inMbps + $0.outMbps > $1.inMbps + $1.outMbps }
        s.interfaces = list
        s.netInMbps = list.map(\.inMbps).reduce(0, +)
        s.netOutMbps = list.map(\.outMbps).reduce(0, +)
        s.linkMbps = list.first(where: { $0.inMbps + $0.outMbps > 0.05 })?.linkMbps ?? list.first?.linkMbps ?? 0
    }

    // MARK: Gravação real (crescimento dos arquivos)

    private func volumeKey(forDirectory dir: String) -> String? {
        if let k = fileVolume[dir] { return k }
        let v = try? URL(fileURLWithPath: dir).resourceValues(forKeys: [.volumeURLKey])
        guard let k = v?.volume?.path else { return nil }
        fileVolume[dir] = k
        return k
    }

    private static func rate(_ ring: [(t: CFAbsoluteTime, total: Int64)], now: CFAbsoluteTime) -> Double? {
        guard let first = ring.first, let last = ring.last, last.t - first.t >= 3 else { return nil }
        return Double(last.total - first.total) * 8 / (last.t - first.t) / 1e6
    }

    private func sampleFiles(_ s: inout TelemetrySnapshot, files: [UUID: [URL]], now: CFAbsoluteTime) {
        var nextSizes: [String: Int64] = [:]
        var volAdd: [String: Int64] = [:]
        for (slot, urls) in files {
            var add: Int64 = 0
            for u in urls {
                let p = u.path
                var st = stat()
                guard stat(p, &st) == 0 else { continue }
                let size = Int64(st.st_size)
                let prev = fileSizes[p] ?? 0
                let delta = max(0, size - prev)
                add += delta
                nextSizes[p] = size
                // o volume entra na conta mesmo sem crescimento (taxa zero também é informação)
                if let vk = volumeKey(forDirectory: (p as NSString).deletingLastPathComponent) {
                    volAdd[vk, default: 0] += delta
                }
            }
            let total = (slotTotal[slot] ?? 0) + add
            slotTotal[slot] = total
            var ring = slotBytes[slot] ?? []
            ring.append((t: now, total: total))
            ring.removeAll { now - $0.t > Self.rateWindow }
            slotBytes[slot] = ring
            if let r = Self.rate(ring, now: now) { s.slotWriteMbps[slot] = r }
        }
        // slots que pararam de gravar: zera o histórico
        for k in slotBytes.keys where files[k] == nil {
            slotBytes[k] = nil
            slotTotal[k] = nil
        }
        fileSizes = nextSizes

        for (vk, add) in volAdd {
            let total = (volTotal[vk] ?? 0) + add
            volTotal[vk] = total
            var ring = volBytes[vk] ?? []
            ring.append((t: now, total: total))
            ring.removeAll { now - $0.t > Self.rateWindow }
            volBytes[vk] = ring
        }
        for k in volBytes.keys where volAdd[k] == nil {
            volBytes[k] = nil
            volTotal[k] = nil
        }
        if fileVolume.count > 500 { fileVolume.removeAll() }
    }

    // MARK: Volumes (espaço livre real + disco físico)

    private func sampleVolumes(_ s: inout TelemetrySnapshot, roots: [URL], now: CFAbsoluteTime) {
        var seenKeys = Set<String>()
        for root in roots {
            // pasta ainda não criada: mede o volume da pasta existente mais próxima
            var u = root
            let fm = FileManager.default
            while !fm.fileExists(atPath: u.path) && u.path != "/" { u = u.deletingLastPathComponent() }
            let fresh = URL(fileURLWithPath: u.path)     // URL nova: sem cache de valores
            guard let v = try? fresh.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey,
                                                              .volumeAvailableCapacityKey,
                                                              .volumeAvailableCapacityForImportantUsageKey]),
                  let key = v.volume?.path, !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)
            let free = Int64(v.volumeAvailableCapacity ?? 0)
            let important = v.volumeAvailableCapacityForImportantUsage ?? 0
            var vt = VolumeTelemetry(key: key, name: v.volumeName ?? fresh.lastPathComponent,
                                     free: free, freeWithPurgeable: max(free, important),
                                     freeDropMbps: nil, appWriteMbps: nil, io: nil)

            var ring = freeRing[key] ?? []
            ring.append((t: now, free: free))
            ring.removeAll { now - $0.t > Self.freeWindow }
            freeRing[key] = ring
            if let first = ring.first, now - first.t >= 20 {
                vt.freeDropMbps = max(0, Double(first.free - free) * 8 / (now - first.t) / 1e6)
            }
            if let r = volBytes[key], let rate = Self.rate(r, now: now) { vt.appWriteMbps = rate }

            var rb: UInt64 = 0, wb: UInt64 = 0, orr: UInt64 = 0, ow: UInt64 = 0, tr: UInt64 = 0, tw: UInt64 = 0
            var bsdBuf = [CChar](repeating: 0, count: 64)
            if csys_disk_io(key, &rb, &wb, &orr, &ow, &tr, &tw, &bsdBuf, 64) == 0 {
                let bsd = String(cString: bsdBuf)
                if let l = lastDisk[key], now > l.t, wb >= l.w, rb >= l.r {
                    let dtd = now - l.t
                    let dOps = ow >= l.ow ? ow - l.ow : 0
                    let dTime = tw >= l.tw ? tw - l.tw : 0
                    vt.io = DiskIOStat(bsd: bsd,
                                       writeMBps: Double(wb - l.w) / dtd / 1e6,
                                       readMBps: Double(rb - l.r) / dtd / 1e6,
                                       writeLatencyMs: dOps > 0 ? Double(dTime) / Double(dOps) / 1e6 : nil)
                }
                lastDisk[key] = (t: now, r: rb, w: wb, ow: ow, tw: tw)
            }
            s.volumes[key] = vt
        }
        for k in freeRing.keys where !seenKeys.contains(k) { freeRing[k] = nil }
        for k in lastDisk.keys where !seenKeys.contains(k) { lastDisk[k] = nil }
    }
}
