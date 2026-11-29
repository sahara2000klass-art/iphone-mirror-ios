import CoreMedia
import Foundation
import ImageIO
import ReplayKit
import UIKit
import os

/// Encodes the whole screen while the broadcast runs and hands it to
/// iPhone Mirror on the PC. Nothing is encoded until the PC connects.
final class SampleHandler: RPBroadcastSampleHandler {
    private let server = StreamServer()
    /// Serializes the encoder and the state the capture thread shares with the server.
    private let lock = NSLock()
    private var encoder: Encoder?
    private var orientation: UInt8 = 1
    private var sentOrientation: UInt8 = 0
    /// The newest screen picture, re-encoded when the PC connects to a still screen.
    private var lastBuffer: CVPixelBuffer?
    private var lastAccepted = CMTime.invalid
    private var lastEncoded = CMTime.invalid

    private let statsLock = NSLock()
    private var statsStart = CFAbsoluteTimeGetCurrent()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        server.onReady = { [weak self] in self?.connected() }
        server.onMessage = { [weak self] type, payload in self?.message(type, payload) }
        server.onClosed = { [weak self] in self?.disconnected() }
        server.onFailure = { [weak self] error in self?.fail("Порт \(Wire.port) недоступен: \(error.localizedDescription)") }
        do {
            try server.start()
        } catch {
            fail("Порт \(Wire.port) недоступен: \(error.localizedDescription)")
        }
    }

    override func broadcastFinished() {
        server.stop()
        lock.lock()
        encoder?.invalidate()
        encoder = nil
        lastBuffer = nil
        lock.unlock()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let turn = Self.orientation(of: sampleBuffer)
        lock.lock()
        defer { lock.unlock() }
        lastBuffer = buffer
        orientation = turn
        guard let encoder, let client = server.connected else { return }
        count { $0.captured += 1 }
        let settings = encoder.settings
        if lastAccepted.isValid,
           CMTimeGetSeconds(CMTimeSubtract(time, lastAccepted)) < 0.9 / Double(settings.maxFPS)
        {
            count { $0.dropped += 1 }
            return
        }
        // More than half a second of video still waiting for the cable: the
        // PC has fallen behind, so skip pictures instead of queueing them.
        if client.backlog > max(settings.bitrate / 16, 4 << 20) {
            count { $0.dropped += 1 }
            return
        }
        lastAccepted = time
        send(encoder, buffer, at: time, to: client)
        report(to: client)
    }

    // MARK: - PC connection

    private func connected() {
        lock.lock()
        sentOrientation = 0
        lastAccepted = .invalid
        lock.unlock()
        server.connected?.send(Wire.packet(Wire.hello, Self.hello()))
    }

    private func disconnected() {
        lock.lock()
        encoder?.invalidate()
        encoder = nil
        lock.unlock()
    }

    private func message(_ type: UInt8, _ payload: Data) {
        switch type {
        case Wire.settings:
            let settings = StreamSettings(json: payload)
            lock.lock()
            defer { lock.unlock() }
            if encoder?.settings != settings {
                encoder?.invalidate()
                encoder = Encoder(settings: settings) { [weak self] in self?.encoded($0) }
            }
            encoder?.requestKeyframe()
            // A still screen produces no new pictures: show the last one now.
            if let encoder, let buffer = lastBuffer, let client = server.connected {
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                send(encoder, buffer, at: now, to: client)
            }
        case Wire.keyframe:
            lock.lock()
            encoder?.requestKeyframe()
            lock.unlock()
        default:
            break
        }
    }

    /// Called with `lock` held.
    private func send(_ encoder: Encoder, _ buffer: CVPixelBuffer, at time: CMTime, to client: StreamServer.Client) {
        if orientation != sentOrientation {
            sentOrientation = orientation
            client.send(Wire.packet(Wire.orientation, Data([orientation])))
        }
        // The encoder needs increasing timestamps, also after a repeated picture.
        var stamp = time
        if lastEncoded.isValid, CMTimeCompare(stamp, lastEncoded) <= 0 {
            stamp = CMTimeAdd(lastEncoded, CMTime(value: 1, timescale: 1000))
        }
        lastEncoded = stamp
        encoder.encode(buffer, at: stamp)
    }

    private func encoded(_ output: Encoder.Output) {
        guard let client = server.connected else { return }
        switch output {
        case let .config(hevc, record):
            client.send(Wire.packet(Wire.config, Data([hevc ? 2 : 1]), record))
        case let .frame(key, time, data):
            let seconds = CMTimeGetSeconds(time)
            let micros = seconds.isFinite && seconds > 0 ? UInt64(seconds * 1_000_000) : 0
            client.send(Wire.packet(Wire.frame, Data([key ? 1 : 0]), Wire.bigEndian(micros), data))
            count {
                $0.encoded += 1
                $0.bytes += data.count
            }
        case let .failure(text):
            client.send(Wire.packet(Wire.notice, Data(text.utf8)))
        }
    }

    private func fail(_ text: String) {
        finishBroadcastWithError(NSError(domain: "iPhoneMirror", code: 1, userInfo: [NSLocalizedDescriptionKey: text]))
    }

    // MARK: - Statistics

    private struct Counters {
        var captured = 0
        var dropped = 0
        var encoded = 0
        var bytes = 0
    }

    private var counters = Counters()

    private func count(_ change: (inout Counters) -> Void) {
        statsLock.lock()
        change(&counters)
        statsLock.unlock()
    }

    private func report(to client: StreamServer.Client) {
        let now = CFAbsoluteTimeGetCurrent()
        statsLock.lock()
        let seconds = now - statsStart
        guard seconds >= 2 else {
            statsLock.unlock()
            return
        }
        let snapshot = counters
        counters = Counters()
        statsStart = now
        statsLock.unlock()
        let report: [String: Any] = [
            "seconds": seconds,
            "captured": snapshot.captured,
            "dropped": snapshot.dropped,
            "encoded": snapshot.encoded,
            "bytes": snapshot.bytes,
            "backlog": client.backlog,
            "available_mb": Double(os_proc_available_memory()) / 1_048_576,
        ]
        if let json = try? JSONSerialization.data(withJSONObject: report) {
            client.send(Wire.packet(Wire.stats, json))
        }
    }

    // MARK: - Device facts

    private static func hello() -> Data {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let info: [String: Any] = [
            "version": 1,
            "model": model,
            "system": UIDevice.current.systemVersion,
            "name": UIDevice.current.name,
        ]
        return (try? JSONSerialization.data(withJSONObject: info)) ?? Data("{}".utf8)
    }

    /// ReplayKit delivers upright portrait buffers and says how to turn them.
    private static func orientation(of sample: CMSampleBuffer) -> UInt8 {
        guard let number = CMGetAttachment(
            sample,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber,
            let value = CGImagePropertyOrientation(rawValue: number.uint32Value)
        else {
            return 1
        }
        switch value {
        case .up, .upMirrored:
            return 1
        case .down, .downMirrored:
            return 2
        // `.left` pictures need a quarter turn clockwise, like an interface
        // with the home edge on the left.
        case .left, .leftMirrored:
            return 4
        case .right, .rightMirrored:
            return 3
        @unknown default:
            return 1
        }
    }
}
