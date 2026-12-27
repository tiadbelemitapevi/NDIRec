import Foundation
import CoreMedia
import CoreVideo

/// Teste de capacidade: mede o máximo real de codificação deste Mac (Mpx/s).
/// Usa o MESMO codificador da gravação (VideoEncoder: tempo real, hardware, mesmas propriedades),
/// com vários fluxos 1080p em paralelo alimentados o mais rápido possível.
/// O resultado vira o teto (100%) do percentual de ProRes e H.264/HEVC.
final class CapacityTest: ObservableObject {
    enum Phase: Equatable { case idle, running, done, failed(String) }

    struct Result {
        var proRes: Double?
        var h26x: Double?
        var proResFormat: RecordFormat
        var h26xFormat: RecordFormat
        var proResHardware: Bool?
        var h26xHardware: Bool?
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status = ""
    @Published private(set) var progress = 0.0
    var isRunning: Bool { phase == .running }

    private let lock = NSLock()
    private var _cancelled = false
    private var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    static let width = 1920
    static let height = 1080
    static let warmup: Double = 2
    static let measureSeconds: Double = 8
    static let proResStreams = 12
    static let h26xStreams = 8
    static var totalSeconds: Double { 2 * (warmup + measureSeconds) }

    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }

    func run(proRes: RecordFormat, h26x: RecordFormat, bitrate: Double, completion: @escaping (Result) -> Void) {
        guard !isRunning else { return }
        lock.lock(); _cancelled = false; lock.unlock()
        phase = .running
        progress = 0
        status = "Preparando quadros de teste…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let frames = Self.makeFrames(count: 6)
            guard !frames.isEmpty else {
                DispatchQueue.main.async { self.phase = .failed("Não foi possível criar os quadros de teste") }
                return
            }
            let pr = self.measure(format: proRes, bitrate: 0, streams: Self.proResStreams,
                                  frames: frames, base: 0, span: 0.5)
            let hx = self.cancelled ? nil
                : self.measure(format: h26x, bitrate: bitrate, streams: Self.h26xStreams,
                               frames: frames, base: 0.5, span: 0.5)
            let wasCancelled = self.cancelled
            DispatchQueue.main.async {
                if wasCancelled {
                    self.phase = .failed("Teste cancelado")
                    self.status = "Cancelado"
                    return
                }
                self.progress = 1
                self.phase = (pr == nil && hx == nil) ? .failed("O codificador não iniciou") : .done
                self.status = "Concluído"
                completion(Result(proRes: pr?.mpx, h26x: hx?.mpx, proResFormat: proRes, h26xFormat: h26x,
                                  proResHardware: pr?.hw, h26xHardware: hx?.hw))
            }
        }
    }

    private final class Counter {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Mede a vazão máxima de um formato: N fluxos em paralelo, até 4 quadros dentro de cada codificador.
    private func measure(format: RecordFormat, bitrate: Double, streams: Int, frames: [CVPixelBuffer],
                         base: Double, span: Double) -> (mpx: Double, hw: Bool?)? {
        var encoders: [VideoEncoder] = []
        for _ in 0..<streams {
            // fps 0: sem "taxa esperada" — o codificador não se limita a 60 quadros/s por fluxo
            guard let e = try? VideoEncoder(width: Self.width, height: Self.height, format: format,
                                            bitrateMbps: bitrate, fps: 0) else { break }
            encoders.append(e)
        }
        guard !encoders.isEmpty else { return nil }

        let counter = Counter()
        let t0 = CFAbsoluteTimeGetCurrent()
        let mStart = t0 + Self.warmup
        let mEnd = mStart + Self.measureSeconds
        let sems = encoders.map { _ in DispatchSemaphore(value: 4) }
        for (i, e) in encoders.enumerated() {
            let sem = sems[i]
            e.completion = { sb, _ in
                sem.signal()
                guard sb != nil else { return }
                let now = CFAbsoluteTimeGetCurrent()
                if now >= mStart && now <= mEnd { counter.add() }
            }
        }

        // progresso na tela a cada 0,25 s, com a vazão parcial
        let mpxPerFrame = Double(Self.width * Self.height) / 1e6
        let label = format.label
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            self.progress = base + span * min(1, (now - t0) / (Self.warmup + Self.measureSeconds))
            if now < mStart {
                self.status = "\(label): aquecendo \(encoders.count) fluxos…"
            } else {
                let partial = Double(counter.value) * mpxPerFrame / max(0.1, min(now, mEnd) - mStart)
                self.status = "\(label): \(Int(partial)) Mpx/s"
            }
        }
        timer.resume()

        DispatchQueue.concurrentPerform(iterations: encoders.count) { i in
            let e = encoders[i]
            let sem = sems[i]
            var n: Int64 = 0
            while CFAbsoluteTimeGetCurrent() < mEnd && !self.cancelled {
                if sem.wait(timeout: .now() + 2) == .timedOut { break }
                let pb = frames[Int((n + Int64(i)) % Int64(frames.count))]
                if !e.encode(pb, pts: CMTime(value: n, timescale: 60), duration: CMTime(value: 1, timescale: 60)) {
                    sem.signal()
                    break
                }
                n += 1
            }
        }
        timer.cancel()
        let hw = encoders.first?.isHardware
        for e in encoders {
            e.complete()
            e.invalidate()
        }
        if cancelled { return nil }
        let mpx = Double(counter.value) * mpxPerFrame / Self.measureSeconds
        EventLog.write(String(format: "Teste de capacidade — %@: %.0f Mpx/s (%d fluxos, %.0f quadros/s por fluxo, %@)",
                              format.label, mpx, encoders.count,
                              Double(counter.value) / Self.measureSeconds / Double(encoders.count),
                              hw == false ? "software" : "hardware"))
        return (mpx, hw)
    }

    /// Quadros 1080p UYVY (o mesmo formato que chega do NDI), com degradê e ruído de câmera
    /// para o ProRes trabalhar com dados realistas.
    static func makeFrames(count: Int) -> [CVPixelBuffer] {
        let w = width, h = height
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var out: [CVPixelBuffer] = []
        for k in 0..<count {
            var pbOut: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_422YpCbCr8,
                                      attrs as CFDictionary, &pbOut) == kCVReturnSuccess,
                  let pb = pbOut else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                var seed = UInt32(truncatingIfNeeded: k &* 7919 &+ 17)
                @inline(__always) func clamp(_ v: Int) -> UInt8 { UInt8(max(16, min(235, v))) }
                for y in 0..<h {
                    let row = base + y * bpr
                    let u = clamp(128 + (y * 60 / h) - 30)
                    var x = 0
                    while x < w * 2 {
                        seed = seed &* 1664525 &+ 1013904223
                        let noise = Int((seed >> 24) & 0x1F) - 16
                        let px = x / 2
                        let luma = 40 + px * 160 / w + y * 30 / h + (k * 5)
                        row[x] = u
                        row[x + 1] = clamp(luma + noise)
                        row[x + 2] = clamp(128 + px * 60 / w - 30 + k * 3)
                        row[x + 3] = clamp(luma + noise / 2)
                        x += 4
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            out.append(pb)
        }
        return out
    }
}
