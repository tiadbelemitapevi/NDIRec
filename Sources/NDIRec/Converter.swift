import Foundation
import AppKit

/// Uma conversão NDI nativo (SpeedHQ) → ProRes.
final class ConversionJob: ObservableObject, Identifiable {
    enum State: Equatable { case queued, running, done, failed, cancelled }

    let id = UUID()
    let input: URL
    let profile: RecordFormat
    let mirrors: [URL]            // pastas para onde copiar o resultado (redundância)
    let deleteOriginal: Bool
    let automatic: Bool

    @Published var state: State = .queued
    @Published var progress: Double = 0     // 0…1
    @Published var message = "Na fila"
    @Published var output: URL?

    var process: Process?
    var cancelled = false

    init(input: URL, profile: RecordFormat, mirrors: [URL], deleteOriginal: Bool, automatic: Bool) {
        self.input = input
        self.profile = profile
        self.mirrors = mirrors
        self.deleteOriginal = deleteOriginal
        self.automatic = automatic
    }

    var isActive: Bool { state == .queued || state == .running }
}

/// Fila de conversões com FFmpeg embutido.
/// Decodifica o SpeedHQ (NDI) e codifica ProRes pelo motor ProRes do Mac (VideoToolbox);
/// se falhar, usa o codificador ProRes por software. Roda em prioridade baixa (.utility)
/// para não disputar processador com a gravação ao vivo.
final class ConversionManager: ObservableObject {
    static let shared = ConversionManager()

    @Published private(set) var jobs: [ConversionJob] = []
    /// Quantas conversões simultâneas (o AppModel reduz para 1 durante gravações).
    var maxConcurrent: () -> Int = { 2 }

    static var ffmpegPath: String? {
        var candidates: [String] = []
        if let res = Bundle.main.resourcePath {
            candidates.append(res + "/ffmpeg/ffmpeg")
            candidates.append(res + "/ffmpeg")
        }
        candidates += ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        let fm = FileManager.default
        return candidates.first { p in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue && fm.isExecutableFile(atPath: p)
        }
    }

    var activeCount: Int { jobs.filter(\.isActive).count }

    // MARK: Fila

    func enqueue(_ inputs: [URL], profile: RecordFormat, deleteOriginal: Bool,
                 mirrors: [URL] = [], automatic: Bool = false) {
        let p = profile.isProRes ? profile : .proResLT
        for url in inputs {
            if jobs.contains(where: { $0.input == url && $0.isActive }) { continue }
            let j = ConversionJob(input: url, profile: p, mirrors: mirrors,
                                  deleteOriginal: deleteOriginal, automatic: automatic)
            jobs.append(j)
            EventLog.write("Conversão na fila: \(url.lastPathComponent) → \(p.label)")
        }
        pump()
    }

    func cancel(_ job: ConversionJob) {
        job.cancelled = true
        if job.state == .queued {
            job.state = .cancelled
            job.message = "Cancelada"
        } else {
            job.process?.terminate()
        }
        pump()
    }

    func clearFinished() {
        jobs.removeAll { !$0.isActive }
    }

    func reveal(_ job: ConversionJob) {
        let target = job.output ?? job.input
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func pump() {
        DispatchQueue.main.async { [self] in
            let limit = maxConcurrent()
            if limit <= 0 {
                for j in jobs where j.state == .queued { j.message = "Aguardando o fim das gravações" }
                return
            }
            let running = jobs.filter { $0.state == .running }.count
            var free = limit - running
            for j in jobs where j.state == .queued && free > 0 {
                free -= 1
                start(j)
            }
        }
    }

    // MARK: Execução

    private static func outputURL(for input: URL, profile: RecordFormat) -> URL {
        let suffix: String
        switch profile {
        case .proResProxy: suffix = "ProResProxy"
        case .proResLT: suffix = "ProResLT"
        case .proResHQ: suffix = "ProResHQ"
        case .proRes4444: suffix = "ProRes4444"
        default: suffix = "ProRes422"
        }
        let base = input.deletingPathExtension().path
        return RecordingSession.uniqueURL(URL(fileURLWithPath: "\(base)_\(suffix).mov"))
    }

    private static func vtProfile(_ f: RecordFormat) -> String {
        switch f {
        case .proResProxy: return "proxy"
        case .proResLT: return "lt"
        case .proResHQ: return "hq"
        case .proRes4444: return "4444"
        default: return "standard"
        }
    }

    private func start(_ job: ConversionJob) {
        guard let ffmpeg = Self.ffmpegPath else {
            job.state = .failed
            job.message = "Conversor (FFmpeg) não incluído — gere o app com ./build_app.sh"
            return
        }
        guard FileManager.default.fileExists(atPath: job.input.path) else {
            job.state = .failed
            job.message = "Arquivo não encontrado"
            return
        }
        job.state = .running
        job.progress = 0
        job.message = "Convertendo…"
        let out = Self.outputURL(for: job.input, profile: job.profile)
        run(job, ffmpeg: ffmpeg, output: out, hardware: true)
    }

    private func run(_ job: ConversionJob, ffmpeg: String, output: URL, hardware: Bool) {
        let tmp = URL(fileURLWithPath: output.deletingPathExtension().path + ".convertendo.mov")
        try? FileManager.default.removeItem(at: tmp)

        var args = ["-hide_banner", "-nostdin", "-y", "-i", job.input.path,
                    "-map", "0:v:0", "-map", "0:a?", "-map_metadata", "0"]
        if hardware {
            // motor ProRes do Apple Silicon (M1 Pro/Max/Ultra, M2 e posteriores)
            args += ["-c:v", "prores_videotoolbox", "-profile:v", Self.vtProfile(job.profile)]
            if job.profile != .proRes4444 { args += ["-pix_fmt", "uyvy422"] }
        } else {
            args += ["-c:v", "prores_ks", "-profile:v", Self.vtProfile(job.profile), "-vendor", "apl0",
                     "-pix_fmt", job.profile == .proRes4444 ? "yuva444p10le" : "yuv422p10le"]
        }
        args += ["-c:a", "pcm_s24le", "-progress", "pipe:1", "-nostats", "-f", "mov", tmp.path]

        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = args
        p.qualityOfService = .utility          // prioridade baixa: a gravação ao vivo vem antes
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        let parseLock = NSLock()
        var duration: Double = 0
        var errTail = ""
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            parseLock.lock()
            errTail = String((errTail + s).suffix(1500))
            if duration == 0, let r = s.range(of: "Duration: ") {
                let t = s[r.upperBound...].prefix(11)   // HH:MM:SS.xx
                let parts = t.split(separator: ":")
                if parts.count == 3, let hh = Double(parts[0]), let mm = Double(parts[1]), let ss = Double(parts[2]) {
                    duration = hh * 3600 + mm * 60 + ss
                }
            }
            parseLock.unlock()
        }
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            for line in s.split(separator: "\n") where line.hasPrefix("out_time_us=") || line.hasPrefix("out_time_ms=") {
                guard let v = Double(line.split(separator: "=").last ?? "") else { continue }
                parseLock.lock(); let dur = duration; parseLock.unlock()
                guard dur > 0 else { continue }
                let frac = min(1, max(0, v / 1_000_000 / dur))
                DispatchQueue.main.async {
                    job.progress = frac
                    job.message = "Convertendo \(Int(frac * 100))%" + (hardware ? " (motor ProRes)" : " (software)")
                }
            }
        }

        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            parseLock.lock(); let tail = errTail; parseLock.unlock()
            DispatchQueue.main.async {
                guard let self else { return }
                job.process = nil
                if job.cancelled {
                    try? FileManager.default.removeItem(at: tmp)
                    job.state = .cancelled
                    job.message = "Cancelada"
                    self.pump()
                    return
                }
                if status != 0 {
                    try? FileManager.default.removeItem(at: tmp)
                    if hardware {
                        // motor ProRes indisponível (ex.: M1 base) ou formato não aceito: tenta por software
                        job.message = "Tentando codificador por software…"
                        self.run(job, ffmpeg: ffmpeg, output: output, hardware: false)
                        return
                    }
                    let last = tail.split(separator: "\n").last.map(String.init) ?? ""
                    job.state = .failed
                    job.message = "Falhou: \(last)"
                    EventLog.write("Conversão FALHOU: \(job.input.lastPathComponent) — \(last)")
                    self.pump()
                    return
                }
                self.finish(job, tmp: tmp, output: output, hardware: hardware)
            }
        }

        do {
            try p.run()
            job.process = p
        } catch {
            job.state = .failed
            job.message = "Não foi possível iniciar o conversor: \(error.localizedDescription)"
            pump()
        }
    }

    private func finish(_ job: ConversionJob, tmp: URL, output: URL, hardware: Bool) {
        let fm = FileManager.default
        do {
            try fm.moveItem(at: tmp, to: output)
        } catch {
            job.state = .failed
            job.message = "Não foi possível salvar: \(error.localizedDescription)"
            pump()
            return
        }
        job.output = output
        job.progress = 1
        job.state = .done
        job.message = "Concluída" + (hardware ? " (motor ProRes)" : " (software)")
        EventLog.write("Conversão concluída: \(output.path)")

        let mirrors = job.mirrors
        let deleteOriginal = job.deleteOriginal
        let input = job.input
        DispatchQueue.global(qos: .utility).async {
            // cópia para os destinos de redundância
            for folder in mirrors {
                let dst = RecordingSession.uniqueURL(folder.appendingPathComponent(output.lastPathComponent))
                do {
                    try fm.copyItem(at: output, to: dst)
                    EventLog.write("Cópia da conversão: \(dst.path)")
                } catch {
                    EventLog.write("Falha ao copiar conversão para \(folder.path): \(error.localizedDescription)")
                }
            }
            // apaga o original (vai para o Lixo) só se o ProRes existe e não está vazio
            if deleteOriginal,
               let size = (try? fm.attributesOfItem(atPath: output.path))?[.size] as? NSNumber,
               size.int64Value > 0 {
                try? fm.trashItem(at: input, resultingItemURL: nil)
                EventLog.write("Original NDI movido para o Lixo: \(input.lastPathComponent)")
            }
        }
        pump()
    }
}
