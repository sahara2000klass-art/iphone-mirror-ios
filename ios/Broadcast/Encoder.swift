import CoreMedia
import Foundation
import VideoToolbox

/// Hardware H.264 or HEVC encoder for ReplayKit screen buffers. The PC
/// chooses the bitrate; nothing on the phone lowers it.
final class Encoder {
    enum Output {
        case config(hevc: Bool, record: Data)
        case frame(key: Bool, time: CMTime, data: Data)
        case failure(String)
    }

    let settings: StreamSettings
    private let output: (Output) -> Void
    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private let lock = NSLock()
    private var keyframeDue = true
    private var lastConfig: Data?

    init(settings: StreamSettings, output: @escaping (Output) -> Void) {
        self.settings = settings
        self.output = output
    }

    deinit {
        invalidate()
    }

    func requestKeyframe() {
        lock.lock()
        keyframeDue = true
        lock.unlock()
    }

    /// Callers serialize `encode` and `invalidate`.
    func encode(_ buffer: CVPixelBuffer, at time: CMTime) {
        let bufferWidth = Int32(CVPixelBufferGetWidth(buffer))
        let bufferHeight = Int32(CVPixelBufferGetHeight(buffer))
        if session == nil || bufferWidth != width || bufferHeight != height {
            invalidate()
            guard makeSession(width: bufferWidth, height: bufferHeight) else { return }
        }
        guard let session else { return }
        lock.lock()
        let key = keyframeDue
        keyframeDue = false
        lock.unlock()
        let properties: CFDictionary? = key
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: buffer,
            presentationTimeStamp: time,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self else { return }
            guard status == noErr else {
                self.requestKeyframe()
                self.output(.failure("Кодер iPhone вернул ошибку \(status)."))
                return
            }
            if let sample {
                self.deliver(sample)
            }
        }
        if status != noErr {
            invalidate()
            output(.failure("Кодер iPhone не принял кадр (\(status))."))
        }
    }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    private func makeSession(width: Int32, height: Int32) -> Bool {
        var created: VTCompressionSession?
        let codec = settings.hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codec,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            output(.failure("Не удалось запустить кодер iPhone (\(status))."))
            return false
        }
        let profile = settings.hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_High_AutoLevel
        set(created, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(created, kVTCompressionPropertyKey_ProfileLevel, profile)
        set(created, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(created, kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: settings.bitrate))
        // Peaks may reach one and a half times the average within a second.
        let peak = NSNumber(value: Double(settings.bitrate) * 1.5 / 8)
        set(created, kVTCompressionPropertyKey_DataRateLimits, [peak, NSNumber(value: 1)] as CFArray)
        set(created, kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: settings.maxFPS))
        set(
            created,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            NSNumber(value: settings.keyframeSeconds)
        )
        if !settings.hevc {
            set(created, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
        session = created
        self.width = width
        self.height = height
        lastConfig = nil
        requestKeyframe()
        return true
    }

    private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef) {
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr {
            output(.failure("Кодер iPhone отклонил параметр \(key) (\(status))."))
        }
    }

    private func deliver(_ sample: CMSampleBuffer) {
        if let format = CMSampleBufferGetFormatDescription(sample),
           let record = Self.record(format),
           record != lastConfig
        {
            lastConfig = record
            output(.config(hevc: settings.hevc, record: record))
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        var key = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[String: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool
        {
            key = !notSync
        }
        output(.frame(key: key, time: CMSampleBufferGetPresentationTimeStamp(sample), data: data))
    }

    private static func record(_ format: CMFormatDescription) -> Data? {
        guard let atoms = CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any] else {
            return nil
        }
        return (atoms["avcC"] as? Data) ?? (atoms["hvcC"] as? Data)
    }
}
