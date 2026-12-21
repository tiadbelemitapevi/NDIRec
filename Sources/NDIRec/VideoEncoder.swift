import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// Codifica um fluxo de CVPixelBuffers com VideoToolbox (ProRes / H.264 / HEVC).
/// Codifica uma única vez; as amostras comprimidas vão para todos os destinos.
final class VideoEncoder {
    private var session: VTCompressionSession?
    let width: Int
    let height: Int
    /// true = codificador de hardware (Media Engine / ProRes Engine); nil = desconhecido
    private(set) var isHardware: Bool?
    /// Chamado uma vez por quadro enviado: amostra codificada ou nil (erro/descartado).
    var completion: ((CMSampleBuffer?, OSStatus) -> Void)?

    static func codecType(for format: RecordFormat) -> CMVideoCodecType? {
        switch format {
        case .proResProxy: return kCMVideoCodecType_AppleProRes422Proxy
        case .proResLT: return kCMVideoCodecType_AppleProRes422LT
        case .proRes422: return kCMVideoCodecType_AppleProRes422
        case .proResHQ: return kCMVideoCodecType_AppleProRes422HQ
        case .proRes4444: return kCMVideoCodecType_AppleProRes4444
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        case .nativeNDI: return nil
        }
    }

    init(width: Int, height: Int, format: RecordFormat, bitrateMbps: Double, fps: Double) throws {
        self.width = width
        self.height = height
        guard let codec = Self.codecType(for: format) else { throw RecError.msg("Formato sem codificador") }

        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
        ]
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &s)
        guard st == noErr, let s else {
            throw RecError.msg("Não foi possível criar o codificador \(format.label) (erro \(st))")
        }
        session = s

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        if fps > 0 {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        }
        if format.usesBitrate {
            let bps = max(1.0, bitrateMbps) * 1_000_000
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: Int(bps)))
            // limita picos a ~1,5x a média em janelas de 1 s (protege disco e rede)
            let limits = [NSNumber(value: Int(bps * 1.5 / 8)), NSNumber(value: 1)] as CFArray
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
            let profile = format == .h264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        }
        VTCompressionSessionPrepareToEncodeFrames(s)

        var hw: Unmanaged<CFTypeRef>?
        let st2 = withUnsafeMutablePointer(to: &hw) { ptr in
            VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: kCFAllocatorDefault, valueOut: UnsafeMutableRawPointer(ptr))
        }
        if st2 == noErr, let value = hw?.takeRetainedValue() {
            isHardware = (value as? NSNumber)?.boolValue
        }
    }

    /// Envia um quadro. Retorna false se não foi aceito (completion NÃO será chamado).
    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime) -> Bool {
        guard let s = session else { return false }
        let st = VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            self.completion?(status == noErr ? sampleBuffer : nil, status)
        }
        return st == noErr
    }

    /// Bloqueia até todos os quadros pendentes serem entregues.
    func complete() {
        guard let s = session else { return }
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
    }

    func invalidate() {
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
    }

    deinit { invalidate() }
}
