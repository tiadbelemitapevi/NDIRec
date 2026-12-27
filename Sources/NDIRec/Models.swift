import Foundation

// MARK: - Opções

enum RecordFormat: String, Codable, CaseIterable, Identifiable {
    case nativeNDI
    case proResProxy, proResLT, proRes422, proResHQ, proRes4444
    case h264, hevc

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nativeNDI: return "NDI nativo (sem recodificar)"
        case .proResProxy: return "ProRes 422 Proxy"
        case .proResLT: return "ProRes 422 LT"
        case .proRes422: return "ProRes 422"
        case .proResHQ: return "ProRes 422 HQ"
        case .proRes4444: return "ProRes 4444"
        case .h264: return "H.264 (hardware)"
        case .hevc: return "HEVC / H.265 (hardware)"
        }
    }

    var shortLabel: String {
        switch self {
        case .nativeNDI: return "NDI"
        case .proResProxy: return "PR Proxy"
        case .proResLT: return "PR LT"
        case .proRes422: return "PR 422"
        case .proResHQ: return "PR HQ"
        case .proRes4444: return "PR 4444"
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }

    var isNative: Bool { self == .nativeNDI }
    var isProRes: Bool {
        switch self {
        case .proResProxy, .proResLT, .proRes422, .proResHQ, .proRes4444: return true
        default: return false
        }
    }
    var usesBitrate: Bool { self == .h264 || self == .hevc }
    var supportsMP4: Bool { usesBitrate }
}

enum SlotMode: String, Codable, CaseIterable, Identifiable {
    case record, monitorOnly
    var id: String { rawValue }
    var label: String { self == .record ? "Gravar + exibir" : "Só exibir" }
}

enum PreviewQuality: String, Codable, CaseIterable, Identifiable {
    case low, full
    var id: String { rawValue }
    var label: String { self == .low ? "Baixa banda (proxy)" : "Resolução total" }
}

enum ContainerType: String, Codable, CaseIterable, Identifiable {
    case mov, mp4
    var id: String { rawValue }
    var label: String { self == .mov ? ".mov (QuickTime)" : ".mp4" }
}

enum AudioLayoutMode: String, Codable, CaseIterable, Identifiable {
    case multichannel, monoTracks
    var id: String { rawValue }
    var label: String { self == .multichannel ? "Uma faixa multicanal" : "Uma faixa mono por canal" }
}

enum AudioCodecChoice: String, Codable, CaseIterable, Identifiable {
    case pcm24, aac
    var id: String { rawValue }
    var label: String { self == .pcm24 ? "PCM 24-bit (sem perda)" : "AAC" }
}

enum FolderLayout: String, Codable, CaseIterable, Identifiable {
    case single, perDay, perDayAndSlot
    var id: String { rawValue }
    var label: String {
        switch self {
        case .single: return "Tudo na mesma pasta"
        case .perDay: return "Uma pasta por dia"
        case .perDayAndSlot: return "Uma pasta por dia e por câmera"
        }
    }
}

/// Nomes de arquivo previsíveis e fáceis de importar no Final Cut:
/// "CAM 1 2026-12-27 18-09-00.mov", "… parte 002.mov", "… A01.wav".
/// Formato fixo (en_US_POSIX): não muda com o relógio 12/24 h do macOS.
enum FileNaming {
    private static func formatter(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.timeZone = .current
        d.dateFormat = f
        return d
    }
    static func stamp(_ date: Date) -> String { formatter("yyyy-MM-dd HH-mm-ss").string(from: date) }
    static func day(_ date: Date) -> String { formatter("yyyy-MM-dd").string(from: date) }
    static func time(_ date: Date) -> String { formatter("HH:mm:ss").string(from: date) }
    static func part(_ n: Int) -> String { String(format: " parte %03d", n) }
}

enum DestinationMode: String, Codable, CaseIterable, Identifiable {
    case global, custom
    var id: String { rawValue }
    var label: String { self == .global ? "Usar destinos gerais" : "Destinos próprios deste slot" }
}

// MARK: - Configuração de cada slot

struct SlotConfig: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var sourceName: String = ""
    var mode: SlotMode = .record
    var preview: PreviewQuality = .low
    var format: RecordFormat = .proRes422
    var bitrateMbps: Double = 25
    var container: ContainerType = .mov
    var recordAudio: Bool = true
    var audioLayout: AudioLayoutMode = .multichannel
    var audioCodec: AudioCodecChoice = .pcm24
    var wavPerChannel: Bool = false
    /// "" = todos; exemplos: "1-2", "1,2,5-8"
    var audioChannels: String = ""
    var destinationMode: DestinationMode = .global
    var customPrimary: String = ""
    var customSecondary: String = ""
    var spanW: Int = 1
    var spanH: Int = 1
    var visible: Bool = true

    init(name: String) { self.name = name }

    // Decodificação tolerante: campos novos ganham valor padrão.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SlotConfig(name: "Slot")
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? d.name
        sourceName = (try? c.decodeIfPresent(String.self, forKey: .sourceName)) ?? d.sourceName
        mode = (try? c.decodeIfPresent(SlotMode.self, forKey: .mode)) ?? d.mode
        preview = (try? c.decodeIfPresent(PreviewQuality.self, forKey: .preview)) ?? d.preview
        format = (try? c.decodeIfPresent(RecordFormat.self, forKey: .format)) ?? d.format
        bitrateMbps = (try? c.decodeIfPresent(Double.self, forKey: .bitrateMbps)) ?? d.bitrateMbps
        container = (try? c.decodeIfPresent(ContainerType.self, forKey: .container)) ?? d.container
        recordAudio = (try? c.decodeIfPresent(Bool.self, forKey: .recordAudio)) ?? d.recordAudio
        audioLayout = (try? c.decodeIfPresent(AudioLayoutMode.self, forKey: .audioLayout)) ?? d.audioLayout
        audioCodec = (try? c.decodeIfPresent(AudioCodecChoice.self, forKey: .audioCodec)) ?? d.audioCodec
        wavPerChannel = (try? c.decodeIfPresent(Bool.self, forKey: .wavPerChannel)) ?? d.wavPerChannel
        audioChannels = (try? c.decodeIfPresent(String.self, forKey: .audioChannels)) ?? d.audioChannels
        destinationMode = (try? c.decodeIfPresent(DestinationMode.self, forKey: .destinationMode)) ?? d.destinationMode
        customPrimary = (try? c.decodeIfPresent(String.self, forKey: .customPrimary)) ?? d.customPrimary
        customSecondary = (try? c.decodeIfPresent(String.self, forKey: .customSecondary)) ?? d.customSecondary
        spanW = (try? c.decodeIfPresent(Int.self, forKey: .spanW)) ?? d.spanW
        spanH = (try? c.decodeIfPresent(Int.self, forKey: .spanH)) ?? d.spanH
        visible = (try? c.decodeIfPresent(Bool.self, forKey: .visible)) ?? d.visible
    }

    /// Contêiner efetivo (ProRes e NDI nativo sempre em .mov).
    var effectiveContainer: ContainerType {
        format.supportsMP4 ? container : .mov
    }

    /// Codec de áudio efetivo (.mp4 não aceita PCM).
    var effectiveAudioCodec: AudioCodecChoice {
        effectiveContainer == .mp4 ? .aac : audioCodec
    }
}

// MARK: - Configuração geral

/// Lê um item de lista sem falhar a lista inteira se um item estiver com problema.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

struct AppConfig: Codable {
    var slots: [SlotConfig] = []
    var columns: Int = 4
    /// Escolhe sozinho colunas/linhas para os quadros ocuparem o máximo da janela (sem distorcer)
    var autoColumns: Bool = true
    var primaryPath: String = ""
    var secondaryPath: String = ""
    var folderLayout: FolderLayout = .single
    var segmentMinutes: Int = 0
    var webEnabled: Bool = true
    var webPort: Int = 8090
    var webPIN: String = ""
    var ndiRecordPath: String = ""
    var ndiGroups: String = ""
    var ndiExtraIPs: String = ""
    /// 0 = taxa original da fonte; 30 / 15 = limita a exibição (economiza processamento)
    var previewMaxFps: Int = 0
    /// Exibição suave: quadros cadenciados pelos timestamps NDI (≈50 ms de atraso)
    var smoothPreview: Bool = true
    /// Barras se escondem sozinhas; imagens ocupam a janela inteira
    var immersive: Bool = false
    /// Mostra sempre a barra de informações dos quadros (senão, só ao passar o mouse)
    var alwaysShowTileInfo: Bool = false
    /// Converte para ProRes cada arquivo NDI nativo assim que ele é finalizado
    var autoConvertNative: Bool = false
    var convertFormat: RecordFormat = .proResLT
    /// Move o .mov NDI original para o Lixo depois de converter com sucesso
    var deleteNativeAfterConvert: Bool = false
    /// false = só converte quando nenhuma gravação está rodando (deixa CPU livre p/ Logic, vMix etc.)
    var convertWhileRecording: Bool = false
    var rehearsalSeconds: Int = 30
    var rehearsalDeleteAfter: Bool = true
    /// Disco: cede a vez para outros apps (Logic gravando no mesmo disco). O NDI Rec segura até 10 s na memória.
    var yieldDiskIO: Bool = true
    /// Teste de capacidade: teto medido de codificação deste Mac (Mpx/s). 0 = não medido.
    var capacityProResMpx: Double = 0
    var capacityH26xMpx: Double = 0
    var capacityChip: String = ""
    var capacityTestedAt: Double = 0          // segundos desde 1970
    var capacityProResFormat: String = ""
    var capacityH26xFormat: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig()
        // um slot com problema não derruba os outros
        if let arr = try? c.decodeIfPresent([Lossy<SlotConfig>].self, forKey: .slots) {
            slots = arr.compactMap(\.value)
        } else {
            slots = d.slots
        }
        columns = min(6, max(1, (try? c.decodeIfPresent(Int.self, forKey: .columns)) ?? d.columns))
        autoColumns = (try? c.decodeIfPresent(Bool.self, forKey: .autoColumns)) ?? d.autoColumns
        primaryPath = (try? c.decodeIfPresent(String.self, forKey: .primaryPath)) ?? d.primaryPath
        secondaryPath = (try? c.decodeIfPresent(String.self, forKey: .secondaryPath)) ?? d.secondaryPath
        folderLayout = (try? c.decodeIfPresent(FolderLayout.self, forKey: .folderLayout)) ?? d.folderLayout
        segmentMinutes = (try? c.decodeIfPresent(Int.self, forKey: .segmentMinutes)) ?? d.segmentMinutes
        webEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .webEnabled)) ?? d.webEnabled
        webPort = (try? c.decodeIfPresent(Int.self, forKey: .webPort)) ?? d.webPort
        webPIN = (try? c.decodeIfPresent(String.self, forKey: .webPIN)) ?? d.webPIN
        ndiRecordPath = (try? c.decodeIfPresent(String.self, forKey: .ndiRecordPath)) ?? d.ndiRecordPath
        ndiGroups = (try? c.decodeIfPresent(String.self, forKey: .ndiGroups)) ?? d.ndiGroups
        ndiExtraIPs = (try? c.decodeIfPresent(String.self, forKey: .ndiExtraIPs)) ?? d.ndiExtraIPs
        previewMaxFps = (try? c.decodeIfPresent(Int.self, forKey: .previewMaxFps)) ?? d.previewMaxFps
        smoothPreview = (try? c.decodeIfPresent(Bool.self, forKey: .smoothPreview)) ?? d.smoothPreview
        immersive = (try? c.decodeIfPresent(Bool.self, forKey: .immersive)) ?? d.immersive
        alwaysShowTileInfo = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysShowTileInfo)) ?? d.alwaysShowTileInfo
        autoConvertNative = (try? c.decodeIfPresent(Bool.self, forKey: .autoConvertNative)) ?? d.autoConvertNative
        convertFormat = (try? c.decodeIfPresent(RecordFormat.self, forKey: .convertFormat)) ?? d.convertFormat
        deleteNativeAfterConvert = (try? c.decodeIfPresent(Bool.self, forKey: .deleteNativeAfterConvert)) ?? d.deleteNativeAfterConvert
        convertWhileRecording = (try? c.decodeIfPresent(Bool.self, forKey: .convertWhileRecording)) ?? d.convertWhileRecording
        rehearsalSeconds = (try? c.decodeIfPresent(Int.self, forKey: .rehearsalSeconds)) ?? d.rehearsalSeconds
        rehearsalDeleteAfter = (try? c.decodeIfPresent(Bool.self, forKey: .rehearsalDeleteAfter)) ?? d.rehearsalDeleteAfter
        yieldDiskIO = (try? c.decodeIfPresent(Bool.self, forKey: .yieldDiskIO)) ?? d.yieldDiskIO
        capacityProResMpx = (try? c.decodeIfPresent(Double.self, forKey: .capacityProResMpx)) ?? d.capacityProResMpx
        capacityH26xMpx = (try? c.decodeIfPresent(Double.self, forKey: .capacityH26xMpx)) ?? d.capacityH26xMpx
        capacityChip = (try? c.decodeIfPresent(String.self, forKey: .capacityChip)) ?? d.capacityChip
        capacityTestedAt = (try? c.decodeIfPresent(Double.self, forKey: .capacityTestedAt)) ?? d.capacityTestedAt
        capacityProResFormat = (try? c.decodeIfPresent(String.self, forKey: .capacityProResFormat)) ?? d.capacityProResFormat
        capacityH26xFormat = (try? c.decodeIfPresent(String.self, forKey: .capacityH26xFormat)) ?? d.capacityH26xFormat
    }

    static func makeDefault() -> AppConfig {
        var c = AppConfig()
        c.slots = (1...4).map { SlotConfig(name: "CAM \($0)") }
        c.columns = 2
        let movies = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Movies")
            .appendingPathComponent("NDIRec")
        c.primaryPath = movies.path
        return c
    }
}

// MARK: - Utilitários

/// Converte "1-2,5" em índices 0-based. Vazio = todos os canais disponíveis.
func parseChannels(_ text: String, available: Int) -> [Int] {
    let t = text.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return Array(0..<max(0, available)) }
    var out: [Int] = []
    for part in t.split(separator: ",") {
        let p = part.trimmingCharacters(in: .whitespaces)
        if p.contains("-") {
            let ends = p.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if ends.count == 2, ends[0] >= 1, ends[1] >= ends[0] {
                for n in ends[0]...min(ends[1], 64) { out.append(n - 1) }
            }
        } else if let n = Int(p), n >= 1, n <= 64 {
            out.append(n - 1)
        }
    }
    var seen = Set<Int>()
    return out.filter { seen.insert($0).inserted }
}

func sanitizeFileName(_ s: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_."))
    let cleaned = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        .trimmingCharacters(in: .whitespaces)
    return cleaned.isEmpty ? "Slot" : cleaned
}

func formatBytes(_ bytes: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowedUnits = [.useGB, .useTB, .useMB]
    return f.string(fromByteCount: bytes)
}

func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "—" }
    let s = Int(seconds)
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
    return String(format: "%02d:%02d", m, sec)
}

func formatHoursMinutes(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "—" }
    let m = Int(seconds / 60)
    if m >= 60 { return "\(m / 60)h\(String(format: "%02d", m % 60))" }
    return "\(m) min"
}

enum RecError: LocalizedError {
    case msg(String)
    var errorDescription: String? {
        switch self { case .msg(let s): return s }
    }
}
