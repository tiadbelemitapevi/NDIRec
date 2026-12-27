import Foundation
import AVFoundation
import AppKit

enum RehearsalLevel: Int, Comparable {
    case ok = 0, warn = 1, fail = 2
    static func < (a: RehearsalLevel, b: RehearsalLevel) -> Bool { a.rawValue < b.rawValue }
    var icon: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.octagon.fill"
        }
    }
}

struct RehearsalCheck: Identifiable {
    let id = UUID()
    var title: String
    var level: RehearsalLevel
    var lines: [String]
}

enum RehearsalPhase: Equatable {
    case idle
    case recording(until: Date)
    case finishing
    case done
}

/// Informações de cada quadro capturadas ao parar o ensaio.
struct RehearsalSlotRecord {
    var name: String
    var format: RecordFormat
    var expectAudio: Bool
    var expectTimecode: Bool
    var files: [String]
    var dropped: Int
    var error: String?
    var estimatedMbps: Double
}

/// Ensaio: grava N segundos em todos os quadros prontos, nos destinos reais,
/// e confere os arquivos (vídeo, áudio, timecode, duração, taxa) e a carga do Mac.
final class RehearsalController: ObservableObject {
    @Published var phase: RehearsalPhase = .idle
    @Published var checks: [RehearsalCheck] = []
    @Published var summary: [String] = []
    @Published var overall: RehearsalLevel = .ok
    @Published var showReport = false

    var seconds = 30
    var deleteAfter = true
    var testFolders: [URL] = []
    var maxSystemCPU: Double = 0
    var maxPerfCPU: Double = 0
    var maxGPU: Double = 0
    var maxNetwork: Double = 0
    var linkMbps: Double = 0
    var maxProRes: Double = 0
    var maxH26x: Double = 0
    var timer: DispatchWorkItem?

    var isActive: Bool {
        if case .recording = phase { return true }
        return phase == .finishing
    }

    func reset() {
        checks = []
        summary = []
        overall = .ok
        testFolders = []
        maxSystemCPU = 0; maxPerfCPU = 0; maxGPU = 0; maxNetwork = 0; linkMbps = 0; maxProRes = 0; maxH26x = 0
    }

    func noteStats(_ s: GlobalStats) {
        maxSystemCPU = max(maxSystemCPU, s.systemCPU)
        maxPerfCPU = max(maxPerfCPU, s.tel.perfAvg)
        maxGPU = max(maxGPU, s.tel.gpu ?? 0)
        maxNetwork = max(maxNetwork, s.networkMbps)
        if s.linkMbps > 0 { linkMbps = s.linkMbps }
        maxProRes = max(maxProRes, s.proResLoad)
        maxH26x = max(maxH26x, s.h26xLoad)
    }

    // MARK: Análise dos arquivos

    static func analyze(_ rec: RehearsalSlotRecord, seconds: Double) async -> RehearsalCheck {
        var level = RehearsalLevel.ok
        var lines: [String] = []
        if let e = rec.error {
            lines.append(e)
            level = max(level, e.hasPrefix("Aviso") ? .warn : .fail)
        }
        if rec.files.isEmpty {
            lines.append("Nenhum arquivo foi criado")
            return RehearsalCheck(title: rec.name, level: .fail, lines: lines)
        }
        for (i, path) in rec.files.enumerated() {
            let url = URL(fileURLWithPath: path)
            let label = rec.files.count > 1 ? (i == 0 ? "Destino principal" : "Redundância") : "Arquivo"
            let fm = FileManager.default
            guard let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber, size.int64Value > 0 else {
                lines.append("\(label): arquivo vazio ou ausente")
                level = .fail
                continue
            }
            let asset = AVURLAsset(url: url)
            do {
                let dur = try await asset.load(.duration).seconds
                let video = try await asset.loadTracks(withMediaType: .video)
                let audio = try await asset.loadTracks(withMediaType: .audio)
                let tc = try await asset.loadTracks(withMediaType: .timecode)
                var desc = "\(label): "
                if let v = video.first {
                    let sz = try await v.load(.naturalSize)
                    let fr = try await v.load(.nominalFrameRate)
                    desc += "\(Int(sz.width))×\(Int(sz.height)) \(String(format: "%.2f", fr)) fps · "
                } else {
                    lines.append("\(label): sem faixa de vídeo")
                    level = .fail
                }
                let mbps = dur > 0 ? Double(size.int64Value) * 8 / dur / 1e6 : 0
                desc += String(format: "%.1f s · %.0f Mbps (≈ %.0f GB/h)", dur, mbps, Estimator.gbPerHour(mbps))
                desc += " · áudio: \(audio.isEmpty ? "não" : "\(audio.count) faixa(s)")"
                desc += " · timecode: \(tc.isEmpty ? "não" : "sim")"
                lines.append(desc)
                if dur < 1 {
                    lines.append("\(label): quase nada foi gravado")
                    level = .fail
                } else if dur < seconds - 4 {
                    lines.append(String(format: "\(label): gravou só %.0f s de %.0f s — verifique a fonte e a rede", dur, seconds))
                    level = max(level, .warn)
                }
                if rec.expectAudio && audio.isEmpty {
                    lines.append("\(label): a fonte tem áudio, mas o arquivo saiu sem áudio")
                    level = max(level, .warn)
                }
                if rec.expectTimecode && tc.isEmpty {
                    lines.append("\(label): sem timecode (sincronização multicâmera por timecode não vai funcionar)")
                    level = max(level, .warn)
                }
                if rec.estimatedMbps > 0 && mbps > rec.estimatedMbps * 1.6 {
                    lines.append(String(format: "\(label): taxa real %.0f Mbps bem acima da prevista (%.0f) — previsão de disco otimista", mbps, rec.estimatedMbps))
                    level = max(level, .warn)
                }
            } catch {
                lines.append("\(label): não foi possível ler o arquivo (\(error.localizedDescription))")
                level = .fail
            }
        }
        if rec.dropped > 0 {
            lines.append("\(rec.dropped) quadros descartados durante o ensaio (sobrecarga)")
            level = max(level, .warn)
        }
        return RehearsalCheck(title: "\(rec.name) — \(rec.format.label)", level: level, lines: lines)
    }

    func trashTestFiles() {
        let fm = FileManager.default
        for f in testFolders where fm.fileExists(atPath: f.path) {
            try? fm.trashItem(at: f, resultingItemURL: nil)
            // remove a pasta "_Ensaio NDIRec" se ficou vazia
            let parent = f.deletingLastPathComponent()
            if let items = try? fm.contentsOfDirectory(atPath: parent.path), items.filter({ !$0.hasPrefix(".") }).isEmpty {
                try? fm.trashItem(at: parent, resultingItemURL: nil)
            }
        }
    }

    func revealTestFiles() {
        let existing = testFolders.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(existing) }
    }
}
