import Foundation
import AVFoundation

/// Monitoração de áudio (fone/saída padrão do Mac) de UM slot por vez.
/// Latência mantida baixa: se acumular mais de ~4 pacotes, os novos são descartados.
final class AudioMonitor {
    static let shared = AudioMonitor()

    private let lock = NSLock()          // estado do motor de áudio
    private let countLock = NSLock()     // contador de pacotes (usado pelo callback do player)
    private var active: UUID?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var queued = 0
    private var generation = 0

    var activeSlot: UUID? {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    func setActive(_ id: UUID?) {
        lock.lock(); defer { lock.unlock() }
        if active == id { return }
        active = id
        teardownLocked()
    }

    private func teardownLocked() {
        countLock.lock(); generation += 1; queued = 0; countLock.unlock()
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        format = nil
    }

    /// Chamado pela thread de recepção do slot (retorna na hora se o slot não está sendo ouvido).
    func feed(slot: UUID, planar: UnsafeMutablePointer<UInt8>, strideBytes: Int, channels: Int,
              samples: Int, rate: Int, left: Int, right: Int) {
        lock.lock(); defer { lock.unlock() }
        guard active == slot, channels > 0, samples > 0, rate > 0 else { return }

        if format == nil || Int(format!.sampleRate) != rate {
            teardownLocked()
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2) else { return }
            let e = AVAudioEngine()
            let p = AVAudioPlayerNode()
            e.attach(p)
            e.connect(p, to: e.mainMixerNode, format: fmt)
            do { try e.start() } catch { return }
            p.play()
            engine = e
            player = p
            format = fmt
        }
        guard let fmt = format, let p = player else { return }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples)),
              let dst = buf.floatChannelData else { return }
        countLock.lock()
        if queued > 4 { countLock.unlock(); return }
        queued += 1
        let gen = generation
        countLock.unlock()
        buf.frameLength = AVAudioFrameCount(samples)
        let l = min(max(0, left), channels - 1)
        let r = min(max(0, right), channels - 1)
        memcpy(dst[0], planar + l * strideBytes, samples * MemoryLayout<Float>.size)
        memcpy(dst[1], planar + r * strideBytes, samples * MemoryLayout<Float>.size)

        p.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.countLock.lock()
            if self.generation == gen { self.queued = max(0, self.queued - 1) }
            self.countLock.unlock()
        }
    }
}
