import Foundation
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage
import ImageIO

struct VideoInfo: Equatable {
    var width = 0
    var height = 0
    var fps: Double = 0
    var fourCC = ""
    var description: String {
        guard width > 0 else { return "—" }
        let f = fps > 0 ? String(format: "%.2f", fps).replacingOccurrences(of: ".00", with: "") : "?"
        return "\(width)×\(height) \(f)p"
    }
}

/// Estado de status vindo da thread de recepção (publicado só quando muda).
/// Situação da imagem de um quadro.
/// "Parada" = a fonte continua conectada mas não mandou quadro novo (ex.: tela de PC estática,
/// que o NDI só envia quando muda). Nesse caso o último quadro continua na tela, sem aviso de "sem sinal".
enum SignalState: Equatable {
    case none, connecting, live, frozen
    var showsPicture: Bool { self == .live || self == .frozen }
}

struct SlotRuntimeState: Equatable {
    var connected = false
    var receiving = false          // chegou quadro no último segundo
    var signal: SignalState = .none
    var video = VideoInfo()
    var audioChannels = 0
    var audioRate = 0
    var recvDropped: Int64 = 0
    var encDropped = 0
    var repeatedFrames = 0         // quadros repetidos porque a fonte parou de mandar vídeo
    var encoderHW: Bool?
    var unsupported: String?
    var fullBandwidth = false      // banda real do receptor (pode ser compartilhado)
}

/// Medidores de áudio separados do status, para não redesenhar o quadro inteiro.
final class MeterState: ObservableObject {
    @Published var levels: [Float] = []
}

// MARK: - Exibição

/// Exibe os quadros numa AVSampleBufferDisplayLayer, fora da thread principal.
/// Modo suave: cada quadro é agendado pelo timestamp NDI (cadência perfeita, ~50 ms de atraso).
/// Modo imediato: mostra assim que chega (menor atraso, pode oscilar com a rede).
final class PreviewSink {
    let layer = AVSampleBufferDisplayLayer()
    // .userInitiated (não .userInteractive): a exibição cede a vez ao Logic e a outros apps de áudio
    private let queue = DispatchQueue(label: "ndirec.preview", qos: .userInitiated)
    private let hostClock = CMClockGetHostTimeClock()
    private var formatDesc: CMVideoFormatDescription?
    private var anchorTS: Int64 = 0
    private var anchorHost: CMTime = .invalid
    private var lastPTS: CMTime = .invalid
    private var smooth = true

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: hostClock, timebaseOut: &tb)
        if let tb {
            CMTimebaseSetTime(tb, time: CMClockGetTime(hostClock))
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
        }
    }

    func setSmooth(_ on: Bool) {
        queue.async {
            self.smooth = on
            self.anchorHost = .invalid
            self.lastPTS = .invalid
        }
    }

    func show(_ pb: CVPixelBuffer, ts: Int64, fps: Double) {
        queue.async { self.enqueue(pb, ts: ts, fps: fps) }
    }

    private func enqueue(_ pb: CVPixelBuffer, ts: Int64, fps: Double) {
        if formatDesc == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDesc!, imageBuffer: pb) {
            var fmt: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                         formatDescriptionOut: &fmt)
            formatDesc = fmt
        }
        guard let fmt = formatDesc else { return }

        let now = CMClockGetTime(hostClock)
        let frameSec = fps > 1 ? 1.0 / fps : 1.0 / 30.0
        var pts = now
        if smooth {
            let latency = CMTime(seconds: max(0.045, 2.5 * frameSec), preferredTimescale: 1_000_000_000)
            if anchorHost.isValid {
                pts = anchorHost + CMTime(value: ts - anchorTS, timescale: 10_000_000) + latency
                let diff = CMTimeGetSeconds(pts - (now + latency))
                // quadro muito atrasado/adiantado (rede, fonte reiniciada): reancora
                if diff < -0.8 * CMTimeGetSeconds(latency) || diff > 0.25 {
                    anchorHost = .invalid
                }
            }
            if !anchorHost.isValid {
                anchorHost = now
                anchorTS = ts
                pts = now + latency
            }
            if lastPTS.isValid && pts <= lastPTS {
                pts = lastPTS + CMTime(value: 1, timescale: 1000)
            }
            lastPTS = pts
        }

        var timing = CMSampleTimingInfo(duration: CMTime(seconds: frameSec, preferredTimescale: 1_000_000_000),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sbOut: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                 formatDescription: fmt, sampleTiming: &timing,
                                                 sampleBufferOut: &sbOut)
        guard let sb = sbOut else { return }
        if !smooth, let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        if #available(macOS 14.0, *) {
            let r = layer.sampleBufferRenderer
            if r.status == .failed || r.requiresFlushToResumeDecoding { r.flush() }
            r.enqueue(sb)
        } else {
            if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
            layer.enqueue(sb)
        }
    }

    func clear() {
        queue.async {
            self.anchorHost = .invalid
            self.lastPTS = .invalid
            if #available(macOS 14.0, *) {
                self.layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            } else {
                self.layer.flushAndRemoveImage()
            }
        }
    }
}


private let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

// MARK: - Slot

/// Um quadro do multiview. Não tem thread própria: recebe os quadros do SourceReceiver
/// da sua fonte (compartilhado com outros quadros que usem a mesma fonte).
final class SlotEngine: ObservableObject, Identifiable {
    let id: UUID
    @Published private(set) var config: SlotConfig
    @Published private(set) var rt = SlotRuntimeState()
    @Published private(set) var isRecording = false
    @Published private(set) var recordStart: Date?
    @Published var isRehearsal = false
    @Published var lastError: String? {
        didSet {
            if let e = lastError, e != oldValue { EventLog.write("\(config.name): \(e)") }
        }
    }
    @Published private(set) var recordingFiles: [String] = []

    let meter = MeterState()
    let preview = PreviewSink()

    /// Arquivo NDI nativo finalizado (pasta principal) + pastas espelho (redundância).
    var onNativeFileCompleted: ((URL, [URL]) -> Void)?

    private let lock = NSLock()
    private var started = false
    private var cfgShadow: SlotConfig
    private var wantedSource = ""
    private var wantedBandwidth: Int32 = 0
    private var previewMaxFps = 0

    // protegido por lock
    private var videoInfo = VideoInfo()
    private var audioFormat: (rate: Int, channels: Int)?
    private var peaks: [Float] = []
    private var lastVideoAt: CFAbsoluteTime = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var session: RecordingSession?
    private var unsupported: String?
    private var frameCounter: UInt64 = 0
    private var monitorChannels: (Int, Int) = (0, 1)
    private var lastMeter: CFAbsoluteTime = 0
    private var lastStatus: CFAbsoluteTime = 0
    private var publishedLevels: [Float] = []

    // só na main
    private var native: NativeRecordingSession?

    init(config: SlotConfig) {
        self.id = config.id
        self.config = config
        self.cfgShadow = config
        self.wantedSource = config.sourceName
        self.wantedBandwidth = Self.bandwidth(for: config)
        self.monitorChannels = Self.monitorPair(config, available: 2)
    }

    static func bandwidth(for c: SlotConfig) -> Int32 {
        let needsFull = (c.mode == .record && !c.format.isNative) || c.preview == .full
        return needsFull ? 100 : 0
    }

    static func monitorPair(_ c: SlotConfig, available: Int) -> (Int, Int) {
        let idx = parseChannels(c.audioChannels, available: max(available, 1))
        let l = idx.first ?? 0
        let r = idx.count > 1 ? idx[1] : l
        return (l, r)
    }

    /// Fonte atualmente recebida (pode diferir de config.sourceName durante a gravação).
    var activeSource: String {
        lock.lock(); defer { lock.unlock() }
        return wantedSource
    }

    // MARK: Ciclo de vida

    func start() {
        guard !started else { return }
        started = true
        pushToHub(sourceChanged: true)
    }

    func shutdown() {
        if isRecording { stopRecording() }
        started = false
        ReceiverHub.shared.remove(self)
        receiverReset()
    }

    /// Aplica a configuração. Durante a gravação, fonte e banda só mudam ao parar
    /// (evita trocar a imagem ou cair para proxy no meio de um arquivo).
    func apply(_ c: SlotConfig) {
        config = c
        lock.lock()
        cfgShadow = c
        var changed = false
        var sourceChanged = false
        if !isRecording {
            sourceChanged = wantedSource != c.sourceName
            changed = sourceChanged || wantedBandwidth != Self.bandwidth(for: c)
            wantedSource = c.sourceName
            wantedBandwidth = Self.bandwidth(for: c)
        }
        monitorChannels = Self.monitorPair(c, available: audioFormat?.channels ?? 2)
        lock.unlock()
        if changed { pushToHub(sourceChanged: sourceChanged) }
    }

    private func pushToHub(sourceChanged: Bool) {
        guard started else { return }
        lock.lock()
        let src = wantedSource
        let full = wantedBandwidth == 100
        lock.unlock()
        if sourceChanged { receiverReset() }
        ReceiverHub.shared.update(self, source: src, needsFull: full)
        if src.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.rt = SlotRuntimeState()
                self.meter.levels = []
            }
        }
    }

    func setPreviewOptions(maxFps: Int, smooth: Bool) {
        lock.lock(); previewMaxFps = max(0, maxFps); lock.unlock()
        preview.setSmooth(smooth)
    }

    // MARK: Entrada (chamado pela thread do SourceReceiver)

    func receiverReset() {
        lock.lock()
        videoInfo = VideoInfo()
        audioFormat = nil
        peaks = []
        lastVideoAt = 0
        lastPixelBuffer = nil
        unsupported = nil
        lock.unlock()
        preview.clear()
    }

    func receiverUnsupported(_ msg: String) {
        lock.lock(); unsupported = msg; lock.unlock()
    }

    func videoWant(fps: Double) -> VideoWant {
        lock.lock(); defer { lock.unlock() }
        frameCounter &+= 1
        var showPreview = true
        if previewMaxFps > 0 && fps > Double(previewMaxFps) + 1 {
            // decimação por fator inteiro: cadência regular (ex.: 60p → 1 a cada 2)
            let k = UInt64(max(1, Int((fps / Double(previewMaxFps)).rounded())))
            showPreview = frameCounter % k == 0
        }
        return VideoWant(preview: showPreview, record: session != nil)
    }

    func deliverVideo(_ pb: CVPixelBuffer?, info: VideoInfo, ts: Int64, fps: Double,
                      now: CFAbsoluteTime, want: VideoWant) {
        lock.lock()
        videoInfo = info
        lastVideoAt = now
        if want.preview, let pb { lastPixelBuffer = pb }
        let rec = want.record ? session : nil
        lock.unlock()
        guard let pb else { return }
        if want.preview { preview.show(pb, ts: ts, fps: fps) }
        rec?.appendVideo(pb, ts: ts, fps: fps, arrival: now)
    }

    func deliverAudio(planar: UnsafeMutablePointer<UInt8>, strideBytes: Int, channels: Int,
                      samples: Int, rate: Int, ts: Int64, peaks pk: [Float]) {
        lock.lock()
        if audioFormat?.channels != channels {
            monitorChannels = Self.monitorPair(cfgShadow, available: channels)
        }
        audioFormat = (rate, channels)
        if peaks.count != channels { peaks = pk } else {
            for i in 0..<channels { peaks[i] = max(peaks[i], pk[i]) }
        }
        let rec = session
        let mon = monitorChannels
        lock.unlock()

        rec?.appendAudio(planar: planar, strideBytes: strideBytes, channels: channels,
                         samples: samples, rate: rate, ts: ts)
        AudioMonitor.shared.feed(slot: id, planar: planar, strideBytes: strideBytes, channels: channels,
                                 samples: samples, rate: rate, left: mon.0, right: mon.1)
    }

    /// ~12x/s: publica medidores; ~4x/s: publica status (só se mudou).
    func tick(now: CFAbsoluteTime, connected: Bool, recvDropped: Int64, full: Bool) {
        lock.lock()
        var levels: [Float]?
        if now - lastMeter >= 1.0 / 12.0 {
            lastMeter = now
            let lv = peaks
            for i in peaks.indices { peaks[i] *= 0.55 }
            if lv.count != publishedLevels.count
                || zip(lv, publishedLevels).contains(where: { abs($0 - $1) > 0.003 }) {
                publishedLevels = lv
                levels = lv
            }
        }
        var status: SlotRuntimeState?
        if now - lastStatus >= 0.25 {
            lastStatus = now
            var s = SlotRuntimeState()
            s.connected = connected
            let since = now - lastVideoAt
            s.receiving = lastVideoAt > 0 && since < 1.0
            if lastVideoAt == 0 {
                s.signal = connected ? .connecting : .none
            } else if since < 1.0 {
                s.signal = .live
            } else if connected || since < 6.0 {
                // conectada sem quadros novos (imagem estática) ou queda curta: mantém o último quadro
                s.signal = .frozen
            } else {
                s.signal = .none
            }
            s.video = videoInfo
            s.audioChannels = audioFormat?.channels ?? 0
            s.audioRate = audioFormat?.rate ?? 0
            s.recvDropped = recvDropped
            s.encDropped = session?.droppedFrames ?? 0
            s.repeatedFrames = session?.repeatedFrames ?? 0
            s.encoderHW = session?.encoderHardware
            s.unsupported = unsupported
            s.fullBandwidth = full
            status = s
        }
        lock.unlock()
        if levels == nil && status == nil { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let levels { self.meter.levels = levels }
            if let status, self.rt != status { self.rt = status }
        }
    }

    /// Arquivos sendo gravados agora (para medir a taxa real).
    func activeRecordingFiles() -> [URL] {
        lock.lock()
        let s = session, n = native
        lock.unlock()
        return (s?.activeFiles ?? []) + (n?.activeFiles ?? [])
    }

    /// Contadores reais do codificador (nil se não está codificando).
    func encoderCounters() -> RecordingSession.EncoderCounters? {
        lock.lock()
        let s = session
        lock.unlock()
        return s?.encoderCounters
    }

    /// Taxa de gravação MEDIDA (Mbps por destino), atualizada pelo app a cada segundo.
    @Published var measuredMbps: Double?

    /// Plano de áudio com o formato que a fonte está enviando agora (nil se ainda não chegou áudio).
    func currentAudioPlan() -> AudioPlan? {
        lock.lock()
        let af = audioFormat
        let c = cfgShadow
        lock.unlock()
        guard c.recordAudio, let af else { return nil }
        let idx = parseChannels(c.audioChannels, available: af.channels)
        guard !idx.isEmpty else { return nil }
        var layout = c.audioLayout
        let codec = c.effectiveAudioCodec
        if codec == .aac && idx.count > 2 { layout = .monoTracks }
        return AudioPlan(sampleRate: af.rate, channelIndices: idx, layout: layout,
                         codec: codec, wavPerChannel: c.wavPerChannel)
    }

    // MARK: Snapshot JPEG (controle web)

    func snapshotJPEG(maxWidth: CGFloat = 480) -> Data? {
        lock.lock(); let pb = lastPixelBuffer; lock.unlock()
        guard let pb else { return nil }
        var img = CIImage(cvPixelBuffer: pb)
        let w = img.extent.width
        if w > maxWidth {
            let s = maxWidth / w
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return sharedCIContext.jpegRepresentation(of: img, colorSpace: cs, options: [key: 0.6])
    }

    // MARK: Gravação (chamar na main)

    func startRecording(folders: [URL], baseName: String, segmentSeconds: Int, ndiRecordPath: String?) {
        guard !isRecording else { return }
        lastError = nil
        let c = config
        do {
            for f in folders {
                try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            }
        } catch {
            lastError = "Não foi possível criar a pasta: \(error.localizedDescription)"
            return
        }

        if c.format.isNative {
            guard let exe = ndiRecordPath, FileManager.default.isExecutableFile(atPath: exe) else {
                lastError = "Gravação NDI nativa indisponível: a ferramenta NDI Record não foi embutida neste app."
                return
            }
            let files = folders.map { RecordingSession.uniqueURL($0.appendingPathComponent(baseName + ".mov")) }
            let s = NativeRecordingSession(exe: exe, source: c.sourceName, files: files, segmentSeconds: segmentSeconds)
            s.onError = { [weak self] msg in
                DispatchQueue.main.async { self?.lastError = msg }
            }
            let mirrors = Array(folders.dropFirst())
            let rehearsal = isRehearsal
            s.onFileCompleted = { [weak self] url, destIndex in
                // converte só a cópia principal; o resultado é copiado para os espelhos
                guard destIndex == 0, !rehearsal else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    EventLog.write("\(self.config.name): arquivo NDI finalizado → \(url.path)")
                    self.onNativeFileCompleted?(url, mirrors)
                }
            }
            do {
                try s.start()
            } catch {
                s.stop()   // encerra processos que já tenham iniciado (outro destino)
                lastError = "Falha ao iniciar NDI Record: \(error.localizedDescription)"
                return
            }
            native = s
            recordingFiles = files.map(\.path)
            EventLog.write("\(c.name): NDI nativo → \(recordingFiles.joined(separator: " | "))")
        } else {
            let plan = RecordingPlan(format: c.format, bitrateMbps: c.bitrateMbps,
                                     container: c.effectiveContainer, folders: folders,
                                     baseName: baseName, segmentSeconds: segmentSeconds,
                                     wantsAudio: c.recordAudio)
            let s = RecordingSession(plan: plan) { [weak self] in self?.currentAudioPlan() }
            s.onError = { [weak self] msg in
                DispatchQueue.main.async { self?.lastError = msg }
            }
            s.onFiles = { [weak self] paths in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.recordingFiles = paths
                    EventLog.write("\(self.config.name): novo arquivo → \(paths.joined(separator: " | "))")
                }
            }
            lock.lock(); session = s; lock.unlock()
        }
        isRecording = true
        recordStart = Date()
        EventLog.write("\(c.name): INÍCIO da gravação — fonte \(c.sourceName), \(c.format.label)")
    }

    /// Para a gravação. `completion` só é chamado quando os arquivos estão fechados
    /// (inclusive os do NDI Record nativo).
    func stopRecording(completion: (() -> Void)? = nil) {
        lock.lock()
        let s = session
        session = nil
        // aplica fonte/banda que ficaram pendentes durante a gravação
        let sourceChanged = wantedSource != cfgShadow.sourceName
        let changed = sourceChanged || wantedBandwidth != Self.bandwidth(for: cfgShadow)
        wantedSource = cfgShadow.sourceName
        wantedBandwidth = Self.bandwidth(for: cfgShadow)
        lock.unlock()
        if changed { pushToHub(sourceChanged: sourceChanged) }

        let group = DispatchGroup()
        if let s {
            group.enter()
            s.stop { group.leave() }
        }
        if let n = native {
            group.enter()
            n.stop { group.leave() }
        }
        group.notify(queue: .main) { completion?() }
        native = nil
        if isRecording {
            let dur = recordStart.map { formatDuration(Date().timeIntervalSince($0)) } ?? "?"
            let drops = s?.droppedFrames ?? 0
            EventLog.write("\(config.name): FIM da gravação — duração \(dur), quadros descartados: \(drops)")
        }
        isRecording = false
        isRehearsal = false
        recordStart = nil
        if let e = lastError, e.hasPrefix("Aviso") { lastError = nil }
    }
}
