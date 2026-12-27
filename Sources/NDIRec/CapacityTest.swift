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
        var proResStreams = 0
        var h26xStreams = 0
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
    static let warmup: Double = 1.5
    static let measureSeconds: Double = 4
    /// Rampa de fluxos simultâneos: sobe até o total parar de crescer (motor no limite).
    static let proResSteps = [6, 12, 18, 24, 32]
    static let h26xSteps = [4, 8, 12, 16, 24, 32]
    /// Ganho mínimo para continuar subindo (abaixo disso o motor já está no teto).
    static let minGain = 0.05
    static var totalSeconds: Double { Double(proResSteps.count + h26xSteps.count) * (warmup + measureSeconds) }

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
            let prShare = Double(Self.proResSteps.count) / Double(Self.proResSteps.count + Self.h26xSteps.count)
            let pr = self.ramp(format: proRes, bitrate: 0, steps: Self.proResSteps,
                               frames: frames, base: 0, span: prShare)
            let hx = self.cancelled ? nil
                : self.ramp(format: h26x, bitrate: bitrate, steps: Self.h26xSteps,
                            frames: frames, base: prShare, span: 1 - prShare)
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
                                  proResHardware: pr?.hw, h26xHardware: hx?.hw,
                                  proResStreams: pr?.streams ?? 0, h26xStreams: hx?.streams ?? 0))
            }
        }
    }

    private final class Counter {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Rampa: mede com N fluxos, soma mais fluxos e mede de novo, até o total parar de subir.
    /// Assim o resultado é o limite do MOTOR, não do número de fluxos do teste.
    /// Só usa codificadores de hardware se o primeiro for de hardware (não mistura com software).
    private func ramp(format: RecordFormat, bitrate: Double, steps: [Int], frames: [CVPixelBuffer],
                      base: Double, span: Double) -> (mpx: Double, hw: Bool?, streams: Int)? {
        var encoders: [VideoEncoder] = []
        var hw: Bool?
        var best = 0.0, bestStreams = 0
        let stepSpan = span / Double(steps.count)
        defer {
            for e in encoders { e.complete(); e.invalidate() }
        }
        for (k, target) in steps.enumerated() {
            if cancelled { return nil }
            var limitReached = false
            while encoders.count < target {
                // fps 0: sem "taxa esperada" — o codificador não se limita a 60 quadros/s por fluxo
                guard let e = try? VideoEncoder(width: Self.width, height: Self.height, format: format,
                                                bitrateMbps: bitrate, fps: 0) else { limitReached = true; break }
                if encoders.isEmpty { hw = e.isHardware }
                if hw == true && e.isHardware == false {
                    // acabaram as sessões de hardware: não mistura com codificação por software
                    e.invalidate()
                    limitReached = true
                    break
                }
                encoders.append(e)
            }
            if encoders.isEmpty { return nil }
            if limitReached && encoders.count <= bestStreams { break }
            // timestamps sempre crescentes entre etapas (cada etapa começa bem à frente)
            let mpx = window(encoders, frames: frames, label: format.label, ptsBase: Int64(k + 1) * 10_000_000,
                             base: base + stepSpan * Double(k), span: stepSpan)
            if cancelled { return nil }
            EventLog.write(String(format: "Teste de capacidade — %@ com %d fluxos: %.0f Mpx/s (%.0f quadros/s por fluxo)",
                                  format.label, encoders.count, mpx,
                                  mpx / (Double(Self.width * Self.height) / 1e6) / Double(encoders.count)))
            let gain = best > 0 ? (mpx - best) / best : 1
            if mpx > best { best = mpx; bestStreams = encoders.count }
            if gain < Self.minGain || limitReached { break }   // o total parou de subir: é o teto
        }
        guard best > 0 else { return nil }
        EventLog.write(String(format: "Teste de capacidade — %@: teto %.0f Mpx/s com %d fluxos (%@)",
                              format.label, best, bestStreams, hw == false ? "software" : "hardware"))
        return (best, hw, bestStreams)
    }

    /// Uma janela de medição: todos os codificadores ao mesmo tempo, cada um na sua thread,
    /// com até 4 quadros dentro de cada codificador. Retorna Mpx/s.
    private func window(_ encoders: [VideoEncoder], frames: [CVPixelBuffer], label: String, ptsBase: Int64,
                        base: Double, span: Double) -> Double {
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

        let mpxPerFrame = Double(Self.width * Self.height) / 1e6
        let n = encoders.count
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            self.progress = base + span * min(1, (now - t0) / (Self.warmup + Self.measureSeconds))
            if now < mStart {
                self.status = "\(label): \(n) fluxos, aquecendo…"
            } else {
                let partial = Double(counter.value) * mpxPerFrame / max(0.1, min(now, mEnd) - mStart)
                self.status = "\(label): \(n) fluxos · \(Int(partial)) Mpx/s"
            }
        }
        timer.resume()

        // uma thread por codificador (concurrentPerform limitaria ao número de núcleos)
        let group = DispatchGroup()
        for i in 0..<n {
            group.enter()
            let e = encoders[i], sem = sems[i]
            let th = Thread { [weak self] in
                defer { group.leave() }
                var k: Int64 = ptsBase
                while CFAbsoluteTimeGetCurrent() < mEnd && !(self?.cancelled ?? true) {
                    if sem.wait(timeout: .now() + 2) == .timedOut { break }
                    let pb = frames[Int((k + Int64(i)) % Int64(frames.count))]
                    if !e.encode(pb, pts: CMTime(value: k, timescale: 60), duration: CMTime(value: 1, timescale: 60)) {
                        sem.signal()
                        break
                    }
                    k += 1
                }
            }
            th.qualityOfService = .userInitiated
            th.start()
        }
        group.wait()
        timer.cancel()
        // esvazia o que ficou dentro dos codificadores antes da próxima etapa
        for e in encoders { e.complete() }
        return Double(counter.value) * mpxPerFrame / Self.measureSeconds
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
