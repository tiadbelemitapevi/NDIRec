import Foundation
import Darwin

/// Estimativas de taxa de gravação, rede e carga de processamento.
/// Valores aproximados (tabelas Apple ProRes e médias NDI) — servem para previsão, não são exatos.
enum Estimator {
    static func scale(_ w: Int, _ h: Int, _ fps: Double) -> (pixels: Double, fps: Double) {
        let ww = w > 0 ? w : 1920, hh = h > 0 ? h : 1080
        let f = fps > 0 ? fps : 29.97
        return (Double(ww * hh) / (1920.0 * 1080.0), f)
    }

    /// Fluxo NDI completo (SpeedHQ) ≈ 100 Mbps 1080p30, ≈ 150 Mbps 1080p60.
    static func ndiFullMbps(w: Int, h: Int, fps: Double) -> Double {
        let s = scale(w, h, fps)
        return 100.0 * s.pixels * pow(s.fps / 29.97, 0.6)
    }

    static func videoMbps(format: RecordFormat, bitrate: Double, w: Int, h: Int, fps: Double) -> Double {
        let s = scale(w, h, fps)
        let k = s.pixels * s.fps / 29.97
        switch format {
        case .proResProxy: return 45 * k
        case .proResLT: return 102 * k
        case .proRes422: return 147 * k
        case .proResHQ: return 220 * k
        case .proRes4444: return 330 * k
        case .h264, .hevc: return bitrate
        case .nativeNDI: return ndiFullMbps(w: w, h: h, fps: fps)
        }
    }

    static func audioMbps(config c: SlotConfig, availableChannels: Int, rate: Int) -> Double {
        guard c.recordAudio else { return 0 }
        let r = Double(rate > 0 ? rate : 48000)
        let avail = availableChannels > 0 ? availableChannels : 2
        if c.format.isNative { return Double(avail) * r * 32 / 1e6 }
        let n = Double(parseChannels(c.audioChannels, available: avail).count)
        var mbps: Double
        switch c.effectiveAudioCodec {
        case .pcm24: mbps = n * r * 24 / 1e6
        case .aac: mbps = n * 0.128
        }
        if c.wavPerChannel { mbps += n * r * 24 / 1e6 }
        return mbps
    }

    /// Mbps gravados em CADA destino por este slot.
    static func slotWriteMbps(_ c: SlotConfig, rt: SlotRuntimeState) -> Double {
        videoMbps(format: c.format, bitrate: c.bitrateMbps, w: rt.video.width, h: rt.video.height, fps: rt.video.fps)
            + audioMbps(config: c, availableChannels: rt.audioChannels, rate: rt.audioRate)
    }

    static func gbPerHour(_ mbps: Double) -> Double { mbps * 3600 / 8 / 1000 }

    /// Megapixels/s que o codificador precisa processar.
    static func encodeMpx(_ c: SlotConfig, rt: SlotRuntimeState) -> Double {
        guard !c.format.isNative else { return 0 }
        let w = rt.video.width > 0 ? rt.video.width : 1920
        let h = rt.video.height > 0 ? rt.video.height : 1080
        let f = rt.video.fps > 0 ? rt.video.fps : 29.97
        return Double(w * h) * f / 1e6
    }

    // Capacidade aproximada por chip (Mpx/s), conservadora.
    static let chipName: String = {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "Apple Silicon" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf)
    }()

    private static var tier: Int {
        let n = chipName.lowercased()
        if n.contains("ultra") { return 3 }
        if n.contains("max") { return 2 }
        if n.contains("pro") { return 1 }
        return 0
    }

    static func sysctlInt(_ name: String) -> Int {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : 0
    }

    /// Núcleos de desempenho (P) e eficiência (E) do Apple Silicon.
    static let performanceCores: Int = max(1, sysctlInt("hw.perflevel0.physicalcpu"))
    static let efficiencyCores: Int = sysctlInt("hw.perflevel1.physicalcpu")

    /// Motor ProRes dedicado: M1 Pro/Max/Ultra e TODOS os chips a partir do M2 (inclusive o base).
    /// Só o M1 "comum" codifica ProRes por software, nos núcleos de desempenho.
    static var hasProResEngine: Bool {
        let n = chipName.lowercased()
        guard n.contains("apple") else { return false }
        if tier == 0 && n.contains("m1") { return false }
        return true
    }

    /// Max tem 2 motores ProRes, Ultra tem 4.
    static var proResEngines: Int { hasProResEngine ? [1, 1, 2, 4][tier] : 0 }

    static var proResCapacityMpx: Double {
        hasProResEngine ? [1500, 1500, 3000, 6000][tier] : Double(performanceCores) * 150
    }
    static var h26xCapacityMpx: Double { [1000, 1500, 2500, 5000][tier] }
}

/// Uso de CPU do Mac inteiro (todos os núcleos), em %.
struct SystemCPUMeter {
    private var last: (busy: UInt64, total: UInt64)?

    mutating func sample() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let user = UInt64(info.cpu_ticks.0), sys = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let busy = user + sys + nice
        let total = busy + idle
        defer { last = (busy, total) }
        guard let l = last, total > l.total else { return 0 }
        return Double(busy &- l.busy) / Double(total &- l.total) * 100
    }
}

/// Uso de CPU do próprio processo (média em todos os núcleos).
struct CPUMeter {
    private var lastWall = CFAbsoluteTimeGetCurrent()
    private var lastCPU = CPUMeter.cpuTime()

    static func cpuTime() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
            + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    mutating func sample() -> Double {
        let now = CFAbsoluteTimeGetCurrent()
        let c = CPUMeter.cpuTime()
        let dt = now - lastWall
        defer { lastWall = now; lastCPU = c }
        guard dt > 0 else { return 0 }
        return (c - lastCPU) / dt / Double(ProcessInfo.processInfo.activeProcessorCount) * 100
    }
}

func localIPv4Addresses() -> [String] {
    var result: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let p = ptr {
        let flags = Int32(p.pointee.ifa_flags)
        if let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
           (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        ptr = p.pointee.ifa_next
    }
    return result
}
