import Foundation
import CoreVideo
import Accelerate
import CNDI

// MARK: - Helpers NDI (compartilhados)

func ndiFourCC(_ s: String) -> UInt32 {
    let b = Array(s.utf8)
    return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
}

func fourCCString(_ v: UInt32) -> String {
    let bytes = [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
    return String(bytes: bytes, encoding: .ascii) ?? "?"
}

let FOURCC_UYVY = ndiFourCC("UYVY")
let FOURCC_BGRA = ndiFourCC("BGRA")
let FOURCC_BGRX = ndiFourCC("BGRX")
/// Atenção: no SDK o áudio planar float é 'FLTp' (p minúsculo).
let FOURCC_FLTp = ndiFourCC("FLTp")

@inline(__always) func ndiTime(_ timestamp: Int64, _ timecode: Int64) -> Int64 {
    (timestamp != Int64.max && timestamp > 0) ? timestamp : timecode
}

/// O que um quadro quer do próximo quadro de vídeo.
struct VideoWant {
    var preview: Bool
    var record: Bool
    var any: Bool { preview || record }
}

// MARK: - Receptor compartilhado

/// Uma conexão NDI por FONTE. Se vários quadros do multiview usam a mesma fonte,
/// o vídeo é recebido, decodificado e copiado uma vez só e entregue a todos.
final class SourceReceiver {
    let source: String

    private struct Sub {
        weak var slot: SlotEngine?
        var needsFull: Bool
    }

    private let lock = NSLock()
    private var subs: [ObjectIdentifier: Sub] = [:]
    private var subsVersion = 0          // muda a cada entrada/saída de quadro
    private var threadAlive = false

    // só na thread de recepção
    private var pool: CVPixelBufferPool?
    private var poolW = 0, poolH = 0
    private var poolFmt: OSType = 0

    init(source: String) { self.source = source }

    var subscriberCount: Int {
        lock.lock(); defer { lock.unlock() }
        return subs.count
    }

    var isFullBandwidth: Bool {
        lock.lock(); defer { lock.unlock() }
        return subs.values.contains { $0.needsFull }
    }

    func set(_ slot: SlotEngine, needsFull: Bool) {
        lock.lock()
        subs[ObjectIdentifier(slot)] = Sub(slot: slot, needsFull: needsFull)
        subsVersion &+= 1
        let spawn = !threadAlive
        if spawn { threadAlive = true }
        lock.unlock()
        if spawn {
            let t = Thread { [self] in self.run() }
            t.name = "ndi.recv"
            t.qualityOfService = .userInitiated
            t.start()
        }
    }

    /// Retorna true se ficou sem ninguém.
    @discardableResult
    func remove(_ slot: SlotEngine) -> Bool {
        lock.lock(); defer { lock.unlock() }
        subs.removeValue(forKey: ObjectIdentifier(slot))
        subsVersion &+= 1
        return subs.isEmpty
    }

    private func run() {
        var recv: UnsafeMutableRawPointer?
        var currentBW: Int32 = -1
        var lastAttempt: CFAbsoluteTime = 0
        var lastTick: CFAbsoluteTime = 0
        var lastPerf: CFAbsoluteTime = 0
        var connections = 0
        var dropped: Int64 = 0
        var loggedDropV: Int64 = -1       // -1 = ainda sem referência (contadores do receptor atual)
        var loggedDropA: Int64 = 0
        var lastDropLog: CFAbsoluteTime = 0

        // lista de quadros em cache: só é refeita quando alguém entra ou sai
        var seenVersion = -1
        var slots: [SlotEngine] = []
        var bw: Int32 = 0

        while true {
            lock.lock()
            if subsVersion != seenVersion {
                subs = subs.filter { $0.value.slot != nil }
                seenVersion = subsVersion
                slots = subs.values.compactMap { $0.slot }
                bw = subs.values.contains { $0.needsFull } ? 100 : 0
            }
            if subs.isEmpty {
                threadAlive = false
                lock.unlock()
                break
            }
            lock.unlock()

            let now = CFAbsoluteTimeGetCurrent()
            if bw != currentBW {
                if let r = recv { cndi_recv_destroy(r); recv = nil }
                if currentBW != -1 { slots.forEach { $0.receiverReset() } }
                currentBW = bw
                lastAttempt = 0
            }
            if recv == nil && now - lastAttempt > 2 {
                lastAttempt = now
                recv = makeReceiver(bandwidth: bw)
                loggedDropV = -1
            }

            if let r = recv {
                var v = NDIlib_video_frame_v2_t()
                var a = NDIlib_audio_frame_v3_t()
                var m = NDIlib_metadata_frame_t()
                switch cndi_recv_capture(r, &v, &a, &m, 50) {
                case CNDI_FRAME_VIDEO:
                    handleVideo(&v, slots: slots)
                    cndi_recv_free_video(r, &v)
                case CNDI_FRAME_AUDIO:
                    handleAudio(&a, slots: slots)
                    cndi_recv_free_audio(r, &a)
                case CNDI_FRAME_METADATA:
                    cndi_recv_free_metadata(r, &m)
                default:
                    break
                }
            } else {
                Thread.sleep(forTimeInterval: 0.2)
            }

            let t = CFAbsoluteTimeGetCurrent()
            if t - lastTick >= 1.0 / 12.0 {
                lastTick = t
                if t - lastPerf >= 0.25 {
                    lastPerf = t
                    if let r = recv {
                        connections = Int(cndi_recv_connections(r))
                        var total = NDIlib_recv_performance_t()
                        var drop = NDIlib_recv_performance_t()
                        cndi_recv_performance(r, &total, &drop)
                        dropped = drop.video_frames
                        // registra quando a recepção NDI descarta vídeo ou áudio (no máximo a cada 10 s)
                        if (drop.video_frames > loggedDropV || drop.audio_frames > loggedDropA) && t - lastDropLog >= 10 {
                            let dv = drop.video_frames - loggedDropV, da = drop.audio_frames - loggedDropA
                            if loggedDropV >= 0 {
                                EventLog.write("NDI \(source): recepção descartou \(dv) quadros de vídeo e \(da) pacotes de áudio (rede ou fonte atrasando)")
                            }
                            loggedDropV = drop.video_frames
                            loggedDropA = drop.audio_frames
                            lastDropLog = t
                        }
                    } else {
                        connections = 0
                    }
                }
                let connected = recv != nil && connections != 0
                for s in slots { s.tick(now: t, connected: connected, recvDropped: dropped, full: currentBW == 100) }
            }
        }
        if let r = recv { cndi_recv_destroy(r) }
    }

    private func makeReceiver(bandwidth: Int32) -> UnsafeMutableRawPointer? {
        let name = "NDIRec - " + source
        return source.withCString { s in
            name.withCString { n in
                var c = NDIlib_recv_create_v3_t()
                c.source_to_connect_to.p_ndi_name = s
                c.source_to_connect_to.p_url_address = nil
                c.color_format = 1          // UYVY (ou BGRA quando a fonte tem alfa)
                c.bandwidth = bandwidth
                c.allow_video_fields = false
                c.p_ndi_recv_name = n
                return cndi_recv_create(&c)
            }
        }
    }

    private func handleVideo(_ v: inout NDIlib_video_frame_v2_t, slots: [SlotEngine]) {
        guard let data = v.p_data, v.xres > 0, v.yres > 0 else { return }
        let pixFmt: OSType
        let bpp: Int
        if v.FourCC == FOURCC_UYVY {
            pixFmt = kCVPixelFormatType_422YpCbCr8; bpp = 2
        } else if v.FourCC == FOURCC_BGRA || v.FourCC == FOURCC_BGRX {
            pixFmt = kCVPixelFormatType_32BGRA; bpp = 4
        } else {
            let msg = "Formato de vídeo \(fourCCString(v.FourCC)) não suportado"
            slots.forEach { $0.receiverUnsupported(msg) }
            return
        }
        let fps = v.frame_rate_D > 0 ? Double(v.frame_rate_N) / Double(v.frame_rate_D) : 0
        let info = VideoInfo(width: Int(v.xres), height: Int(v.yres), fps: fps, fourCC: fourCCString(v.FourCC))
        let ts = ndiTime(v.timestamp, v.timecode)
        let now = CFAbsoluteTimeGetCurrent()

        let wants = slots.map { ($0, $0.videoWant(fps: fps)) }
        // uma única cópia para todos os quadros que precisam deste frame
        let pb: CVPixelBuffer? = wants.contains { $0.1.any }
            ? makePixelBuffer(src: data, w: Int(v.xres), h: Int(v.yres),
                              stride: Int(v.line_stride_in_bytes), format: pixFmt, bpp: bpp)
            : nil
        for (s, w) in wants {
            s.deliverVideo(pb, info: info, ts: ts, fps: fps, now: now, want: w)
        }
    }

    private func makePixelBuffer(src: UnsafeMutablePointer<UInt8>, w: Int, h: Int, stride: Int,
                                 format: OSType, bpp: Int) -> CVPixelBuffer? {
        if pool == nil || poolW != w || poolH != h || poolFmt != format {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 8]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &p)
            pool = p; poolW = w; poolH = h; poolFmt = format
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
        guard let pb = out else { return nil }

        // IOSurface = memória compartilhada com GPU e codificadores (memória unificada)
        CVPixelBufferLockBaseAddress(pb, [])
        if let dst = CVPixelBufferGetBaseAddress(pb) {
            let dstStride = CVPixelBufferGetBytesPerRow(pb)
            let rowBytes = w * bpp
            let srcStride = stride > 0 ? stride : rowBytes
            if dstStride == srcStride && srcStride == rowBytes {
                memcpy(dst, src, rowBytes * h)
            } else {
                let n = min(rowBytes, srcStride, dstStride)
                for y in 0..<h {
                    memcpy(dst + y * dstStride, src + y * srcStride, n)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        if format == kCVPixelFormatType_422YpCbCr8 {
            let is709 = h >= 720
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                                  is709 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_SMPTE_C,
                                  .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey,
                                  is709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                                  .shouldPropagate)
        }
        return pb
    }

    private func handleAudio(_ a: inout NDIlib_audio_frame_v3_t, slots: [SlotEngine]) {
        guard let data = a.p_data, a.no_channels > 0, a.no_samples > 0 else { return }
        // recv_capture_v3 entrega float planar ('FLTp'); 0 = formato padrão antigo
        guard a.FourCC == FOURCC_FLTp || a.FourCC == 0 else {
            let msg = "Formato de áudio \(fourCCString(a.FourCC)) não suportado"
            slots.forEach { $0.receiverUnsupported(msg) }
            return
        }
        let ch = Int(a.no_channels), n = Int(a.no_samples)
        let stride = a.channel_stride_in_bytes > 0 ? Int(a.channel_stride_in_bytes) : n * 4
        var peaks = [Float](repeating: 0, count: ch)
        for c in 0..<ch {
            let p = UnsafeRawPointer(data + c * stride).assumingMemoryBound(to: Float.self)
            var m: Float = 0
            vDSP_maxmgv(p, 1, &m, vDSP_Length(n))
            peaks[c] = m
        }
        let ts = ndiTime(a.timestamp, a.timecode)
        for s in slots {
            s.deliverAudio(planar: data, strideBytes: stride, channels: ch, samples: n,
                           rate: Int(a.sample_rate), ts: ts, peaks: peaks)
        }
    }
}

// MARK: - Hub

/// Mantém um SourceReceiver por fonte e liga/desliga os quadros a ele.
final class ReceiverHub {
    static let shared = ReceiverHub()
    private let lock = NSLock()
    private var receivers: [String: SourceReceiver] = [:]
    private var slotSource: [ObjectIdentifier: String] = [:]

    func update(_ slot: SlotEngine, source: String, needsFull: Bool) {
        lock.lock(); defer { lock.unlock() }
        let key = ObjectIdentifier(slot)
        if let old = slotSource[key], old != source {
            if let r = receivers[old], r.remove(slot) { receivers[old] = nil }
            slotSource[key] = nil
        }
        guard !source.isEmpty, NDIRuntime.shared.loaded else {
            slotSource[key] = nil
            return
        }
        let r: SourceReceiver
        if let existing = receivers[source] {
            r = existing
        } else {
            r = SourceReceiver(source: source)
            receivers[source] = r
        }
        r.set(slot, needsFull: needsFull)
        slotSource[key] = source
    }

    func remove(_ slot: SlotEngine) {
        update(slot, source: "", needsFull: false)
    }

    /// Quantos quadros compartilham esta fonte.
    func sharedCount(_ source: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return receivers[source]?.subscriberCount ?? 0
    }

    /// Fontes ativas e se cada uma está em resolução total (para estimar a rede).
    func activeSources() -> [(source: String, full: Bool)] {
        lock.lock(); defer { lock.unlock() }
        return receivers.map { ($0.key, $0.value.isFullBandwidth) }
    }
}
