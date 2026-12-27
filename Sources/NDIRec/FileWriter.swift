import Foundation
import AVFoundation
import CoreMedia

struct AudioPlan: Equatable {
    var sampleRate: Int
    var channelIndices: [Int]       // canais de origem (0-based)
    var layout: AudioLayoutMode
    var codec: AudioCodecChoice
    var wavPerChannel: Bool
}

struct AudioChunk {
    var rate: Int
    var channels: [[Float]]         // um array por canal selecionado
    var frames: Int
}

/// Áudio pronto para gravar: montado UMA vez e compartilhado por todos os destinos.
struct AudioPayload {
    var multi: CMSampleBuffer?      // faixa multicanal
    var mono: [CMSampleBuffer]      // uma por canal (modo faixas mono)
    var chunk: AudioChunk           // para os WAV
}

// MARK: - Timecode (hora do dia) para sincronizar multicâmera no Final Cut / Premiere

struct TimecodeInfo {
    var startFrame: Int64            // número do quadro no início do arquivo
    var fps: Double                  // taxa real da fonte
    var quanta: Int                  // 24, 25, 30, 50, 60…
    var frameDuration: CMTime
    var format: CMTimeCodeFormatDescription

    /// Timecode = hora local do Mac no momento em que o quadro chegou.
    /// Como todos os quadros usam o mesmo relógio, as câmeras ficam alinhadas por timecode.
    static func make(fps: Double, wallStart: CFAbsoluteTime) -> TimecodeInfo? {
        let table: [(Double, Int, CMTime)] = [
            (23.976, 24, CMTime(value: 1001, timescale: 24000)), (24, 24, CMTime(value: 1, timescale: 24)),
            (25, 25, CMTime(value: 1, timescale: 25)), (29.97, 30, CMTime(value: 1001, timescale: 30000)),
            (30, 30, CMTime(value: 1, timescale: 30)), (50, 50, CMTime(value: 1, timescale: 50)),
            (59.94, 60, CMTime(value: 1001, timescale: 60000)), (60, 60, CMTime(value: 1, timescale: 60)),
        ]
        let f = fps > 0 ? fps : 30
        guard let best = table.min(by: { abs($0.0 - f) < abs($1.0 - f) }) else { return nil }
        var fmt: CMTimeCodeFormatDescription?
        let st = CMTimeCodeFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            timeCodeFormatType: CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode32),
            frameDuration: best.2,
            frameQuanta: UInt32(best.1),
            flags: UInt32(kCMTimeCodeFlag_24HourMax),
            extensions: nil,
            formatDescriptionOut: &fmt)
        guard st == noErr, let fmt else { return nil }
        let date = Date(timeIntervalSinceReferenceDate: wallStart)
        let c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h: Int = c.hour ?? 0
        let m: Int = c.minute ?? 0
        let sec: Int = c.second ?? 0
        let ns: Int = c.nanosecond ?? 0
        let whole: Int = h * 3600 + m * 60 + sec
        let secs: Double = Double(whole) + Double(ns) / 1e9
        return TimecodeInfo(startFrame: Int64(secs * Double(best.1)), fps: f, quanta: best.1,
                            frameDuration: best.2, format: fmt)
    }
}

func makeTimecodeSample(_ frameNumber: Int32, pts: CMTime, format: CMFormatDescription) -> CMSampleBuffer? {
    var be = frameNumber.bigEndian
    var blockOut: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: 4, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockOut) == kCMBlockBufferNoErr,
          let block = blockOut,
          CMBlockBufferReplaceDataBytes(with: &be, blockBuffer: block, offsetIntoDestination: 0,
                                        dataLength: 4) == kCMBlockBufferNoErr else { return nil }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1),
                                    presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var size = 4
    var sb: CMSampleBuffer?
    CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                         makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                         sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                         sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
    return sb
}

// MARK: - Helpers de áudio

func channelLayoutData(_ n: Int) -> Data {
    var layout = AudioChannelLayout()
    switch n {
    case 1: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
    case 2: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
    default: layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(n)
    }
    return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
}

func writerAudioSettings(codec: AudioCodecChoice, rate: Int, channels: Int) -> [String: Any] {
    switch codec {
    case .pcm24:
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVChannelLayoutKey: channelLayoutData(channels),
        ]
    case .aac:
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels == 1 ? 128_000 : 256_000,
            AVChannelLayoutKey: channelLayoutData(channels),
        ]
    }
}

/// Cache das descrições de formato (evita recriar a cada pacote de áudio).
private final class AudioFormatCache {
    static let shared = AudioFormatCache()
    private let lock = NSLock()
    private var cache: [Int: CMAudioFormatDescription] = [:]

    func format(channels ch: Int, rate: Int) -> CMAudioFormatDescription? {
        let key = rate * 1000 + ch
        lock.lock(); defer { lock.unlock() }
        if let f = cache[key] { return f }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * ch),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * ch),
            mChannelsPerFrame: UInt32(ch),
            mBitsPerChannel: 32,
            mReserved: 0)
        var fmt: CMAudioFormatDescription?
        if ch > 2 {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(ch)
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &fmt)
        } else {
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &fmt)
        }
        if let fmt { cache[key] = fmt }
        return fmt
    }
}

/// Cria um CMSampleBuffer PCM float32 intercalado a partir de canais planares.
func makeAudioSampleBuffer(channels: [[Float]], rate: Int, pts: CMTime) -> CMSampleBuffer? {
    let ch = channels.count
    guard ch > 0, let n = channels.first?.count, n > 0 else { return nil }
    guard let fmt = AudioFormatCache.shared.format(channels: ch, rate: rate) else { return nil }

    let byteCount = ch * n * MemoryLayout<Float>.size
    var blockOut: CMBlockBuffer?
    var st = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
        offsetToData: 0, dataLength: byteCount,
        flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockOut)
    guard st == kCMBlockBufferNoErr, let block = blockOut else { return nil }

    // intercala direto na memória do bloco (sem array intermediário)
    var dataPtr: UnsafeMutablePointer<CChar>?
    st = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                     totalLengthOut: nil, dataPointerOut: &dataPtr)
    guard st == kCMBlockBufferNoErr, let raw = dataPtr else { return nil }
    let dst = UnsafeMutableRawPointer(raw).assumingMemoryBound(to: Float.self)
    if ch == 1 {
        channels[0].withUnsafeBufferPointer { src in
            dst.update(from: src.baseAddress!, count: min(n, src.count))
        }
    } else {
        for c in 0..<ch {
            channels[c].withUnsafeBufferPointer { src in
                let count = min(n, src.count)
                var i = 0
                while i < count {
                    dst[i * ch + c] = src[i]
                    i += 1
                }
            }
        }
    }

    var sb: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
        sampleCount: n, presentationTimeStamp: pts, packetDescriptions: nil,
        sampleBufferOut: &sb)
    return sb
}

func makeAudioPayload(_ chunk: AudioChunk, layout: AudioLayoutMode, pts: CMTime) -> AudioPayload {
    if layout == .multichannel {
        return AudioPayload(multi: makeAudioSampleBuffer(channels: chunk.channels, rate: chunk.rate, pts: pts),
                            mono: [], chunk: chunk)
    }
    let mono = chunk.channels.compactMap { makeAudioSampleBuffer(channels: [$0], rate: chunk.rate, pts: pts) }
    return AudioPayload(multi: nil, mono: mono, chunk: chunk)
}

// MARK: - Gravador de um arquivo (um destino, um segmento)

/// Usado sempre na fila da RecordingSession (não é thread-safe por conta própria).
final class FileWriter {
    let url: URL
    let hasAudio: Bool
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var audioInputs: [AVAssetWriterInput] = []
    private var audioLayout: AudioLayoutMode = .multichannel
    private var wavFiles: [AVAudioFile] = []
    private var errorText: String?
    private var wavErrorReported = false
    private var wavError: String?

    // fila na memória para quando o disco engasga (ou quando cede a vez ao Logic):
    // evita descartar quadros comprimidos (descartar um quadro H.264/HEVC corromperia o GOP inteiro).
    // Limite por TEMPO, não por quantidade: 10 s de vídeo e 30 s de áudio.
    private var pendingVideo: [CMSampleBuffer] = []
    private var pendingAudio: [[CMSampleBuffer]] = []
    static let maxPendingVideoSeconds: Double = 10
    static let maxPendingAudioSeconds: Double = 30
    private(set) var droppedVideo = 0
    private(set) var droppedAudio = 0
    // engasgos: quanto tempo a fila ficou sem esvaziar
    private var stallSince: CFAbsoluteTime?
    private var stallReport: Double?

    private var tcInput: AVAssetWriterInput?
    private var tc: TimecodeInfo?
    private var nextTC: CMTime = .zero
    private var lastVideoEnd: CMTime = .invalid

    /// Arquivo de vídeo + WAV por canal (para medir a taxa real de gravação).
    var outputURLs: [URL] { [url] + wavFiles.map(\.url) }

    init(url: URL, fileType: AVFileType, videoFormat: CMFormatDescription,
         audio: AudioPlan?, wavBase: URL?, timecode: TimecodeInfo?) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        // fragmentos a cada 10 s: se o Mac travar ou faltar energia,
        // o arquivo continua legível até o último fragmento
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw RecError.msg("O contêiner não aceita este vídeo") }
        writer.add(videoInput)

        // faixa de timecode associada ao vídeo (só QuickTime .mov)
        if let t = timecode, fileType == .mov {
            let inp = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: t.format)
            inp.expectsMediaDataInRealTime = true
            if writer.canAdd(inp) {
                writer.add(inp)
                let assoc = AVAssetTrack.AssociationType.timecode.rawValue
                if videoInput.canAddTrackAssociation(withTrackOf: inp, type: assoc) {
                    videoInput.addTrackAssociation(withTrackOf: inp, type: assoc)
                }
                tcInput = inp
                tc = t
            }
        }

        var withAudio = false
        if let a = audio, !a.channelIndices.isEmpty {
            audioLayout = a.layout
            let n = a.channelIndices.count
            let counts = a.layout == .multichannel ? [n] : [Int](repeating: 1, count: n)
            for ch in counts {
                let inp = AVAssetWriterInput(mediaType: .audio,
                                             outputSettings: writerAudioSettings(codec: a.codec, rate: a.sampleRate, channels: ch))
                inp.expectsMediaDataInRealTime = true
                if writer.canAdd(inp) {
                    writer.add(inp)
                    audioInputs.append(inp)
                    withAudio = true
                }
            }
            if a.wavPerChannel, let wavBase {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: a.sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 24,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                for idx in a.channelIndices {
                    let u = URL(fileURLWithPath: wavBase.path + String(format: " A%02d.wav", idx + 1))
                    let f = try AVAudioFile(forWriting: u, settings: settings,
                                            commonFormat: .pcmFormatFloat32, interleaved: false)
                    wavFiles.append(f)
                }
            }
        }
        hasAudio = withAudio
        pendingAudio = Array(repeating: [], count: audioInputs.count)

        guard writer.startWriting() else {
            throw RecError.msg(writer.error?.localizedDescription ?? "Falha ao iniciar a escrita")
        }
        writer.startSession(atSourceTime: .zero)
    }

    /// Devolve (uma única vez) a mensagem de erro, se houver.
    func takeError() -> String? {
        if let w = wavError {
            wavError = nil
            return w
        }
        if errorText == nil, writer.status == .failed {
            errorText = writer.error?.localizedDescription ?? "Falha de escrita"
            return "\(url.lastPathComponent): \(errorText!)"
        }
        return nil
    }

    private func drain() {
        while let first = pendingVideo.first, videoInput.isReadyForMoreMediaData {
            if !videoInput.append(first) { return }
            pendingVideo.removeFirst()
        }
        for i in audioInputs.indices {
            let inp = audioInputs[i]
            while let first = pendingAudio[i].first, inp.isReadyForMoreMediaData {
                if !inp.append(first) { return }
                pendingAudio[i].removeFirst()
            }
        }
    }

    private var hasPending: Bool {
        !pendingVideo.isEmpty || pendingAudio.contains { !$0.isEmpty }
    }

    private static func span(_ q: [CMSampleBuffer]) -> Double {
        guard let a = q.first, let b = q.last else { return 0 }
        return CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(b) - CMSampleBufferGetPresentationTimeStamp(a))
    }

    /// Marca início/fim de engasgo (fila que não esvazia por mais de 1 s).
    private func trackStall() {
        let now = CFAbsoluteTimeGetCurrent()
        // um pouco de áudio esperando o vídeo é normal (intercalação do arquivo); conta só vídeo parado
        if !pendingVideo.isEmpty && !videoInput.isReadyForMoreMediaData {
            if stallSince == nil { stallSince = now }
        } else if let s = stallSince {
            stallSince = nil
            let d = now - s
            if d >= 1.0 { stallReport = max(stallReport ?? 0, d) }
        }
    }

    /// Devolve (uma vez) a duração do último engasgo de disco, se passou de 1 s.
    func takeStall() -> Double? {
        defer { stallReport = nil }
        return stallReport
    }

    func appendVideo(_ sb: CMSampleBuffer) {
        guard writer.status == .writing else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        var dur = CMSampleBufferGetDuration(sb)
        if !dur.isValid || dur <= .zero { dur = CMTime(value: 1, timescale: 30) }
        let end = pts + dur
        if !lastVideoEnd.isValid || end > lastVideoEnd { lastVideoEnd = end }
        appendTimecode(upTo: pts)
        pendingVideo.append(sb)
        drain()
        while pendingVideo.count > 1 && Self.span(pendingVideo) > Self.maxPendingVideoSeconds {
            pendingVideo.removeFirst()
            droppedVideo += 1
        }
        trackStall()
    }

    /// Uma amostra de timecode por segundo (contínuas); o fim é aparado no endSession.
    private func appendTimecode(upTo pts: CMTime) {
        guard let t = tc, let inp = tcInput else { return }
        var n = 0
        while nextTC <= pts && n < 7200 {
            guard inp.isReadyForMoreMediaData else { return }
            let frame = t.startFrame + Int64((CMTimeGetSeconds(nextTC) * t.fps).rounded())
            let day = Int64(24 * 3600 * t.quanta)
            let fn = Int32(truncatingIfNeeded: ((frame % day) + day) % day)
            if let sb = makeTimecodeSample(fn, pts: nextTC, format: t.format) { inp.append(sb) }
            nextTC = nextTC + CMTime(value: 1, timescale: 1)
            n += 1
        }
    }

    func appendAudio(_ p: AudioPayload) {
        guard writer.status == .writing else { return }
        if !audioInputs.isEmpty {
            if audioLayout == .multichannel {
                if let sb = p.multi { pendingAudio[0].append(sb) }
            } else {
                for (i, sb) in p.mono.enumerated() where i < pendingAudio.count {
                    pendingAudio[i].append(sb)
                }
            }
            drain()
            for i in pendingAudio.indices {
                while pendingAudio[i].count > 1 && Self.span(pendingAudio[i]) > Self.maxPendingAudioSeconds {
                    pendingAudio[i].removeFirst()
                    droppedAudio += 1
                }
            }
            trackStall()
        }
        for (i, f) in wavFiles.enumerated() where i < p.chunk.channels.count {
            guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat,
                                             frameCapacity: AVAudioFrameCount(p.chunk.frames)),
                  let dst = buf.floatChannelData else { continue }
            buf.frameLength = AVAudioFrameCount(p.chunk.frames)
            p.chunk.channels[i].withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    dst[0].update(from: base, count: min(p.chunk.frames, src.count))
                }
            }
            do { try f.write(from: buf) } catch {
                if !wavErrorReported {
                    wavErrorReported = true
                    wavError = "WAV \(f.url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }

    func finish(_ done: @escaping () -> Void) {
        // tenta esvaziar a fila antes de fechar (até ~2 s)
        var tries = 0
        while hasPending && writer.status == .writing && tries < 100 {
            drain()
            if hasPending { Thread.sleep(forTimeInterval: 0.02) }
            tries += 1
        }
        wavFiles.removeAll()   // fecha os WAV
        switch writer.status {
        case .writing:
            videoInput.markAsFinished()
            audioInputs.forEach { $0.markAsFinished() }
            tcInput?.markAsFinished()
            // termina exatamente no último quadro (apara áudio/timecode excedentes)
            if lastVideoEnd.isValid { writer.endSession(atSourceTime: lastVideoEnd) }
            writer.finishWriting { [self] in
                _ = self.writer
                done()
            }
        case .unknown:
            writer.cancelWriting()
            done()
        default:
            done()
        }
    }
}
