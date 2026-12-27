import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

struct RecordingPlan {
    var format: RecordFormat
    var bitrateMbps: Double
    var container: ContainerType
    var folders: [URL]            // 1 ou 2 destinos (redundância)
    var baseName: String
    var segmentSeconds: Int       // 0 = arquivo único
    var wantsAudio: Bool
}

/// Gravação codificada (ProRes / H.264 / HEVC) de um slot.
/// Recebe quadros do receptor NDI, codifica UMA vez e grava em todos os destinos.
/// Todo o estado vive na fila serial `queue`; o codificador usa os núcleos/engines do chip por conta própria.
final class RecordingSession {
    let plan: RecordingPlan
    var onError: ((String) -> Void)?
    var onFiles: (([String]) -> Void)?

    /// Fornece o formato de áudio atual da fonte (lido a cada novo arquivo/segmento).
    private let audioProvider: () -> AudioPlan?

    private let queue = DispatchQueue(label: "ndirec.session", qos: .userInitiated)
    private var encoder: VideoEncoder?
    private var startTS: Int64?
    private var tsAdjust: Int64 = 0
    private var lastVideoRel: Int64 = Int64.min
    private var segBase: CMTime = .zero
    private var segIndex = 0
    private var forceNewSegment = false
    private var writers: [FileWriter] = []
    private var segmentAudio: AudioPlan?
    private var stopped = false
    private var audioMissingWarned = false
    private var rateWarned = false
    private var lastErrorAt: CFAbsoluteTime = 0
    private var startWall: CFAbsoluteTime = 0      // relógio do Mac no 1º quadro (para timecode)
    private var currentFps: Double = 30
    private var nextAudioPTS: CMTime?              // continuidade do áudio no arquivo atual
    private let finishGroup = DispatchGroup()

    private let statLock = NSLock()
    private var pending = 0          // quadros esperando na fila
    private var inFlight = 0         // quadros dentro do codificador
    private var _dropped = 0
    private var _hw: Bool?
    // medições reais do codificador
    private var _encFrames: Int64 = 0
    private var _encMpx: Double = 0
    private var _latencyMs: Double = 0
    private var _maxInFlightSeen = 0
    private var submitTimes: [CFAbsoluteTime] = []
    private var curMpx: Double = 0
    private var _files: [URL] = []
    private var _writerDroppedVideo = 0
    private var _writerDroppedAudio = 0
    private var _repeatedFrames = 0

    // Repetição do último quadro quando a fonte para de mandar vídeo (ex.: tela de PC parada).
    // Sem isso, o arquivo .mov segura o áudio esperando o vídeo (intercalação) e o áudio se perde.
    static let repeatAfter: Double = 2.0
    private var lastPB: CVPixelBuffer?
    private var lastRealWall: CFAbsoluteTime = 0
    private var lastTimelineWall: CFAbsoluteTime = 0
    private var repeatStartRel: Int64 = 0
    private var repeatSpan: Int64 = 0              // > 0 enquanto/depois de repetir, até um quadro real entrar
    private var repeatTimer: DispatchSourceTimer?
    private var closedDropsV = 0, closedDropsA = 0, reportedDrops = 0
    private var lastDriftLog: CFAbsoluteTime = 0

    /// Contadores acumulados (o app calcula Mpx/s pela diferença a cada segundo).
    struct EncoderCounters {
        var frames: Int64
        var mpx: Double
        var latencyMs: Double
        var inFlight: Int
        var maxInFlight: Int
        var hardware: Bool?
        var format: RecordFormat
    }

    var encoderCounters: EncoderCounters {
        statLock.lock(); defer { statLock.unlock() }
        let c = EncoderCounters(frames: _encFrames, mpx: _encMpx, latencyMs: _latencyMs,
                                inFlight: inFlight, maxInFlight: _maxInFlightSeen, hardware: _hw, format: plan.format)
        _maxInFlightSeen = inFlight
        return c
    }

    /// Arquivos sendo escritos agora (vídeo + WAV), para medir a taxa real de gravação.
    var activeFiles: [URL] {
        statLock.lock(); defer { statLock.unlock() }
        return _files
    }

    /// Quadros perdidos: descartados antes do codificador + descartados porque o disco não acompanhou.
    var droppedFrames: Int {
        statLock.lock(); defer { statLock.unlock() }
        return _dropped + _writerDroppedVideo
    }
    var droppedAudioPackets: Int {
        statLock.lock(); defer { statLock.unlock() }
        return _writerDroppedAudio
    }
    var repeatedFrames: Int {
        statLock.lock(); defer { statLock.unlock() }
        return _repeatedFrames
    }
    var encoderHardware: Bool? {
        statLock.lock(); defer { statLock.unlock() }
        return _hw
    }

    init(plan: RecordingPlan, audioProvider: @escaping () -> AudioPlan?) {
        self.plan = plan
        self.audioProvider = audioProvider
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.1, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.repeatTick() }
        t.resume()
        repeatTimer = t
    }

    deinit { repeatTimer?.cancel() }

    private func log(_ text: String) {
        EventLog.write("\(plan.baseName): \(text)")
    }

    private var fileType: AVFileType { plan.container == .mp4 ? .mp4 : .mov }
    private var fileExt: String { plan.container == .mp4 ? "mp4" : "mov" }

    private func report(_ msg: String, throttle: Bool = false) {
        if throttle {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastErrorAt < 5 { return }
            lastErrorAt = now
        }
        onError?(msg)
    }

    // MARK: Vídeo (chamado pela thread de recepção)

    func appendVideo(_ pb: CVPixelBuffer, ts: Int64, fps: Double, arrival: CFAbsoluteTime) {
        // proteção contra sobrecarga: descarta ANTES de codificar (não corrompe o arquivo)
        let maxInFlight = max(8, Int(fps * 0.5))
        statLock.lock()
        if pending > 6 || inFlight > maxInFlight {
            _dropped += 1
            statLock.unlock()
            return
        }
        pending += 1
        statLock.unlock()
        queue.async {
            self.encode(pb, ts: ts, fps: fps, arrival: arrival)
            self.statLock.lock(); self.pending -= 1; self.statLock.unlock()
        }
    }

    private func encode(_ pb: CVPixelBuffer, ts: Int64, fps: Double, arrival: CFAbsoluteTime) {
        guard !stopped else { return }
        let frameDur: Int64 = fps > 0 ? Int64(10_000_000.0 / fps) : 333_667
        if fps > 0 { currentFps = fps }
        let now = CFAbsoluteTimeGetCurrent()

        if startTS == nil {
            startTS = ts
            startWall = arrival
        }
        lastRealWall = now      // chegou vídeo de verdade: para a repetição
        var rel = ts - startTS! + tsAdjust
        if lastVideoRel != Int64.min && rel <= lastVideoRel {
            if repeatSpan > 0 && lastVideoRel - rel <= repeatSpan + 10_000_000 {
                // quadro real mais antigo que os repetidos: descarta (a linha do tempo e o áudio seguem intactos)
                return
            }
            // relógio da fonte voltou (fonte reiniciou): mantém a linha do tempo contínua
            let fixed = lastVideoRel + frameDur
            tsAdjust += fixed - rel
            rel = fixed
        }
        if repeatSpan > 0 {
            log(String(format: "vídeo da fonte voltou — %.1f s cobertos repetindo o último quadro",
                       Double(repeatSpan) / 1e7))
            repeatSpan = 0
        }
        lastVideoRel = rel
        lastPB = pb
        lastTimelineWall = now
        submit(pb, rel: rel, frameDur: frameDur, fps: fps)
    }

    /// A cada 0,1 s: se a fonte está há mais de 2 s sem mandar vídeo, repete o último quadro
    /// no ritmo do relógio (o arquivo continua com taxa constante e o áudio não trava).
    private func repeatTick() {
        guard !stopped, startTS != nil, let pb = lastPB, encoder != nil, lastVideoRel != Int64.min else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastRealWall >= Self.repeatAfter else { return }
        let frameDur = Int64(10_000_000.0 / max(1, currentFps))
        let fdSec = Double(frameDur) / 1e7
        if repeatSpan == 0 {
            repeatStartRel = lastVideoRel
            log("fonte sem vídeo novo há \(Int(Self.repeatAfter)) s — repetindo o último quadro (mantém o áudio e a linha do tempo)")
        }
        var n = 0
        while lastTimelineWall + fdSec <= now && n < 30 {
            statLock.lock(); let busy = inFlight >= 8; statLock.unlock()
            if busy { break }
            lastVideoRel += frameDur
            lastTimelineWall += fdSec
            submit(pb, rel: lastVideoRel, frameDur: frameDur, fps: currentFps)
            n += 1
        }
        repeatSpan = max(1, lastVideoRel - repeatStartRel)
        if n > 0 { statLock.lock(); _repeatedFrames += n; statLock.unlock() }
    }

    private func submit(_ pb: CVPixelBuffer, rel: Int64, frameDur: Int64, fps: Double) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if encoder == nil || encoder!.width != w || encoder!.height != h {
            if let old = encoder {
                old.complete()
                old.invalidate()
                statLock.lock(); submitTimes.removeAll(); statLock.unlock()
                // enfileirado depois das últimas amostras do codificador antigo
                queue.async { self.forceNewSegment = true }
            }
            do {
                let e = try VideoEncoder(width: w, height: h, format: plan.format,
                                         bitrateMbps: plan.bitrateMbps, fps: fps)
                e.completion = { [weak self] sb, status in
                    guard let self else { return }
                    let done = CFAbsoluteTimeGetCurrent()
                    self.statLock.lock()
                    self.inFlight -= 1
                    if !self.submitTimes.isEmpty {
                        let ms = (done - self.submitTimes.removeFirst()) * 1000
                        self._latencyMs = self._latencyMs == 0 ? ms : self._latencyMs * 0.9 + ms * 0.1
                    }
                    if sb != nil {
                        self._encFrames += 1
                        self._encMpx += self.curMpx
                    }
                    self.statLock.unlock()
                    if let sb {
                        self.queue.async { self.handleEncoded(sb) }
                    } else if status != noErr {
                        self.statLock.lock(); self._dropped += 1; self.statLock.unlock()
                        self.queue.async { self.report("Erro de codificação (\(status))", throttle: true) }
                    }
                }
                encoder = e
                statLock.lock(); _hw = e.isHardware; curMpx = Double(w * h) / 1e6; statLock.unlock()
            } catch {
                report(error.localizedDescription, throttle: true)
                return
            }
        }
        let pts = CMTime(value: rel, timescale: 10_000_000)
        let dur = CMTime(value: frameDur, timescale: 10_000_000)
        statLock.lock()
        inFlight += 1
        _maxInFlightSeen = max(_maxInFlightSeen, inFlight)
        submitTimes.append(CFAbsoluteTimeGetCurrent())
        statLock.unlock()
        if encoder?.encode(pb, pts: pts, duration: dur) != true {
            statLock.lock()
            inFlight -= 1
            _dropped += 1
            if !submitTimes.isEmpty { submitTimes.removeLast() }
            statLock.unlock()
        }
    }

    /// Engasgos e perdas da escrita em disco: registra e avisa (sem repetir a cada quadro).
    private func checkWriters() {
        var dv = closedDropsV, da = closedDropsA
        for w in writers {
            dv += w.droppedVideo
            da += w.droppedAudio
            if let st = w.takeStall() {
                log(String(format: "o disco segurou a escrita por %.1f s em %@ — a fila na memória segurou, sem perdas",
                           st, w.url.deletingLastPathComponent().path))
            }
        }
        statLock.lock(); _writerDroppedVideo = dv; _writerDroppedAudio = da; statLock.unlock()
        if dv + da > reportedDrops {
            reportedDrops = dv + da
            report("Aviso: o disco não acompanhou a gravação — \(dv) quadros e \(da) pacotes de áudio perdidos até agora", throttle: true)
        }
    }

    private func handleEncoded(_ sb: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let isSync = Self.isSyncSample(sb)

        let segmentDue = plan.segmentSeconds > 0 && !writers.isEmpty &&
            CMTimeGetSeconds(pts - segBase) >= Double(plan.segmentSeconds)
        if writers.isEmpty || forceNewSegment || segmentDue {
            if isSync, let fmt = CMSampleBufferGetFormatDescription(sb) {
                finishWriters()
                openWriters(format: fmt, base: pts)
                forceNewSegment = false
            } else if writers.isEmpty {
                return   // espera o próximo quadro-chave para abrir o arquivo
            }
        }
        appendToWriters(sb, pts: pts)
    }

    private func appendToWriters(_ sb: CMSampleBuffer, pts: CMTime) {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sb),
            presentationTimeStamp: pts - segBase,
            decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sb,
                                              sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                              sampleBufferOut: &out)
        guard let out else { return }
        for w in writers {
            w.appendVideo(out)
            if let e = w.takeError() { report(e) }
        }
        checkWriters()
    }

    static func isSyncSample(_ sb: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false),
              CFArrayGetCount(arr) > 0 else { return true }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFDictionary.self)
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        guard let value = CFDictionaryGetValue(dict, key) else { return true }
        let b = unsafeBitCast(value, to: CFBoolean.self)
        return !CFBooleanGetValue(b)
    }

    private func openWriters(format: CMFormatDescription, base: CMTime) {
        segIndex += 1
        segBase = base
        // formato de áudio lido agora: se a fonte passou a mandar áudio, o novo arquivo já o inclui
        segmentAudio = plan.wantsAudio ? audioProvider() : nil
        nextAudioPTS = nil
        let timecode = plan.container == .mov
            ? TimecodeInfo.make(fps: currentFps, wallStart: startWall + CMTimeGetSeconds(base))
            : nil
        if plan.wantsAudio && segmentAudio == nil && !audioMissingWarned {
            audioMissingWarned = true
            report("Aviso: a fonte não está enviando áudio — gravando só vídeo")
        }
        let suffix = (plan.segmentSeconds > 0 || segIndex > 1) ? FileNaming.part(segIndex) : ""
        var paths: [String] = []
        for folder in plan.folders {
            let url = Self.uniqueURL(folder.appendingPathComponent(plan.baseName + suffix + "." + fileExt))
            do {
                let w = try FileWriter(url: url, fileType: fileType, videoFormat: format,
                                       audio: segmentAudio, wavBase: url.deletingPathExtension(),
                                       timecode: timecode)
                writers.append(w)
                paths.append(url.path)
            } catch {
                report("Falha ao criar \(url.lastPathComponent) em \(folder.path): \(error.localizedDescription)")
            }
        }
        if writers.isEmpty {
            report("Nenhum destino disponível para gravar")
        }
        let urls = writers.flatMap { $0.outputURLs }
        statLock.lock(); _files = urls; statLock.unlock()
        onFiles?(paths)
    }

    /// Fecha os arquivos FORA da fila de gravação: a troca de segmento não trava a captura.
    private func finishWriters() {
        let old = writers
        for w in old {
            closedDropsV += w.droppedVideo
            closedDropsA += w.droppedAudio
        }
        writers = []
        statLock.lock(); _files = []; statLock.unlock()
        for w in old {
            if let e = w.takeError() { report(e) }
            finishGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                w.finish { self.finishGroup.leave() }
            }
        }
    }

    static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let base = url.deletingPathExtension().path
        let ext = url.pathExtension
        var i = 2
        while true {
            let u = URL(fileURLWithPath: "\(base) (\(i)).\(ext)")
            if !fm.fileExists(atPath: u.path) { return u }
            i += 1
        }
    }

    // MARK: Áudio (chamado pela thread de recepção; os dados são copiados na hora)

    func appendAudio(planar: UnsafeMutablePointer<UInt8>, strideBytes: Int, channels: Int,
                     samples: Int, rate: Int, ts: Int64) {
        guard plan.wantsAudio else { return }
        // copia TODOS os canais: o plano do segmento decide quais entram
        var chans: [[Float]] = []
        chans.reserveCapacity(channels)
        for c in 0..<channels {
            let p = UnsafeRawPointer(planar + c * strideBytes).assumingMemoryBound(to: Float.self)
            chans.append(Array(UnsafeBufferPointer(start: p, count: samples)))
        }
        let chunk = AudioChunk(rate: rate, channels: chans, frames: samples)
        queue.async { self.handleAudio(chunk, ts: ts) }
    }

    private func handleAudio(_ all: AudioChunk, ts: Int64) {
        guard !stopped, let startTS, !writers.isEmpty, let ap = segmentAudio else { return }
        guard writers.contains(where: { $0.hasAudio }) else { return }
        if all.rate != ap.sampleRate {
            if !rateWarned {
                rateWarned = true
                report("Taxa de amostragem do áudio mudou (\(all.rate) Hz); áudio pausado neste arquivo")
            }
            return
        }
        let stamp = CMTime(value: ts - startTS + tsAdjust, timescale: 10_000_000) - segBase
        // Áudio contínuo: cada pacote começa onde o anterior terminou (sem estalos nem sobreposição);
        // só ressincroniza pelo timestamp se desviar mais de 40 ms.
        // Áudio contínuo: cada pacote começa onde o anterior terminou (sem estalos nem buracos).
        // Variações de até 250 ms no relógio da fonte são absorvidas; acima disso:
        //  • a fonte pulou áudio → ressincroniza (fica um trecho em silêncio, registrado);
        //  • o áudio adiantou demais (deriva) → descarta um pacote para voltar ao sincronismo.
        var rel = stamp
        if let next = nextAudioPTS {
            let diff = CMTimeGetSeconds(stamp - next)
            if diff < -0.25 {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastDriftLog > 60 {
                    lastDriftLog = now
                    log(String(format: "áudio %.0f ms adiantado em relação ao vídeo da fonte — corrigindo", -diff * 1000))
                }
                return
            } else if diff <= 0.25 {
                rel = next
            } else {
                log(String(format: "a fonte NDI pulou %.0f ms de áudio (falha na fonte ou na rede)", diff * 1000))
            }
        }
        if rel < .zero { return }
        nextAudioPTS = rel + CMTime(value: CMTimeValue(all.frames), timescale: CMTimeScale(all.rate))
        // seleciona os canais do plano (canal inexistente vira silêncio)
        let selected: [[Float]] = ap.channelIndices.map { idx in
            idx < all.channels.count ? all.channels[idx] : [Float](repeating: 0, count: all.frames)
        }
        let chunk = AudioChunk(rate: all.rate, channels: selected, frames: all.frames)
        let payload = makeAudioPayload(chunk, layout: ap.layout, pts: rel)
        for w in writers {
            w.appendAudio(payload)
            if let e = w.takeError() { report(e) }
        }
        checkWriters()
    }

    // MARK: Parar

    func stop(_ done: @escaping () -> Void) {
        queue.async {
            self.stopped = true
            self.repeatTimer?.cancel()
            self.repeatTimer = nil
            self.lastPB = nil
            self.encoder?.complete()
            // as últimas amostras do codificador já foram enfileiradas; finaliza depois delas
            self.queue.async {
                self.finishWriters()
                self.encoder?.invalidate()
                self.encoder = nil
                self.finishGroup.notify(queue: .global(qos: .userInitiated)) { done() }
            }
        }
    }
}

// MARK: - Gravação NDI nativa (sem recodificar), via ferramenta "NDI Record" do SDK

final class NativeRecordingSession {
    private final class Proc {
        let process: Process
        let stdin: FileHandle
        let basePath: String
        let destIndex: Int
        var currentPath: String
        init(process: Process, stdin: FileHandle, basePath: String, destIndex: Int, currentPath: String) {
            self.process = process
            self.stdin = stdin
            self.basePath = basePath
            self.destIndex = destIndex
            self.currentPath = currentPath
        }
    }
    private var procs: [Proc] = []

    /// Arquivos que o NDI Record está escrevendo agora.
    var activeFiles: [URL] {
        lock.lock(); defer { lock.unlock() }
        return procs.map { URL(fileURLWithPath: $0.currentPath) }
    }
    private var timer: DispatchSourceTimer?
    private var stopping = false
    private var chopIndex = 1
    private let lock = NSLock()
    private let exitGroup = DispatchGroup()
    var onError: ((String) -> Void)?
    /// Arquivo terminado (url, índice do destino): após cada divisão e ao parar.
    var onFileCompleted: ((URL, Int) -> Void)?

    let exe: String
    let source: String
    let files: [URL]
    let segmentSeconds: Int

    init(exe: String, source: String, files: [URL], segmentSeconds: Int) {
        self.exe = exe
        self.source = source
        self.files = files
        self.segmentSeconds = segmentSeconds
    }

    private func reportCompleted(_ path: String, _ index: Int) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber,
              size.int64Value > 0 else { return }
        onFileCompleted?(URL(fileURLWithPath: path), index)
    }

    func start() throws {
        for (index, url) in files.enumerated() {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            let firstPath = segmentSeconds > 0
                ? url.deletingPathExtension().path + FileNaming.part(1) + ".mov"
                : url.path
            // -uselocaltime: timecode pela hora local, igual aos arquivos ProRes/H.264 (multicâmera alinha)
            p.arguments = ["-i", source, "-o", firstPath, "-nothumbnail", "-uselocaltime"]
            // a ferramenta embutida acha a libndi que está na mesma pasta
            var env = ProcessInfo.processInfo.environment
            env["DYLD_LIBRARY_PATH"] = (exe as NSString).deletingLastPathComponent
            p.environment = env
            p.qualityOfService = .userInitiated
            let inPipe = Pipe()
            let outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = outPipe
            let name = url.lastPathComponent
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                if let s = String(data: d, encoding: .utf8), s.contains("record_error") {
                    self?.onError?("NDI Record (\(name)): erro de gravação")
                }
            }
            let proc = Proc(process: p, stdin: inPipe.fileHandleForWriting,
                            basePath: url.deletingPathExtension().path, destIndex: index,
                            currentPath: firstPath)
            exitGroup.enter()
            p.terminationHandler = { [weak self] pr in
                guard let self else { return }
                self.lock.lock()
                let stopping = self.stopping
                let last = proc.currentPath
                self.lock.unlock()
                if stopping {
                    self.reportCompleted(last, proc.destIndex)
                } else {
                    self.onError?("NDI Record encerrou inesperadamente (\(name), código \(pr.terminationStatus))")
                }
                self.exitGroup.leave()
            }
            do {
                try p.run()
            } catch {
                exitGroup.leave()
                throw error
            }
            lock.lock(); procs.append(proc); lock.unlock()
        }
        if segmentSeconds > 0 {
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            t.schedule(deadline: .now() + .seconds(segmentSeconds), repeating: .seconds(segmentSeconds))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.chop()
            }
            t.resume()
            timer = t
        }
    }

    private func chop() {
        lock.lock()
        chopIndex += 1
        let idx = chopIndex
        var finished: [(String, Int)] = []
        for p in procs where p.process.isRunning {
            let path = p.basePath + FileNaming.part(idx) + ".mov"
            finished.append((p.currentPath, p.destIndex))
            p.currentPath = path
            send("<record_chop filename=\"\(xmlEscape(path))\"/>", to: p)
        }
        lock.unlock()
        // dá tempo para o NDI Record fechar o arquivo anterior
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [weak self] in
            for (path, i) in finished { self?.reportCompleted(path, i) }
        }
    }

    private func send(_ s: String, to p: Proc) {
        if let d = (s + "\n").data(using: .utf8) {
            try? p.stdin.write(contentsOf: d)
        }
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Pede para o NDI Record fechar os arquivos; `completion` quando todos os processos saírem.
    func stop(completion: (() -> Void)? = nil) {
        lock.lock(); stopping = true; lock.unlock()
        timer?.cancel(); timer = nil
        for p in procs where p.process.isRunning { send("<exit/>", to: p) }
        let list = procs
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for p in list where p.process.isRunning { p.process.terminate() }
        }
        exitGroup.notify(queue: .global()) { completion?() }
    }
}
