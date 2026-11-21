import Cocoa
import FlutterMacOS
import Network
import CoreMedia
import CoreVideo
import VideoToolbox
import AVFoundation
import Vision

// MARK: - Flutter texture

final class MatixVideoTexture: NSObject, FlutterTexture {
    private let lock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    var onFrameAvailable: (() -> Void)?

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        lock.lock()
        let pixelBuffer = latestPixelBuffer
        lock.unlock()
        guard let pixelBuffer else { return nil }
        return Unmanaged.passRetained(pixelBuffer)
    }

    func publish(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        latestPixelBuffer = pixelBuffer
        lock.unlock()
        onFrameAvailable?()
    }
}
// MARK: - BGMI spectator map detector

private final class MatixBgmiMapDetector {
    private let queue = DispatchQueue(
        label: "com.matix.pcob.bgmi-map-detector",
        qos: .utility
    )

    private let lock = NSLock()

    private var enabled = false
    private var inspectionQueued = false
    private var lastInspection: TimeInterval = 0

    private var mapOpen = false
    private var positiveCount = 0
    private var negativeCount = 0

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mapOpen
    }

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value

        if !value {
            mapOpen = false
            positiveCount = 0
            negativeCount = 0
        }

        lock.unlock()
    }

    func inspect(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()

        let now = Date().timeIntervalSinceReferenceDate

        guard enabled,
              !inspectionQueued,
              now - lastInspection >= 0.65 else {
            lock.unlock()
            return
        }

        inspectionQueued = true
        lastInspection = now

        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }

            defer {
                self.lock.lock()
                self.inspectionQueued = false
                self.lock.unlock()
            }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.008

            do {
                let handler = VNImageRequestHandler(
                    cvPixelBuffer: pixelBuffer,
                    options: [:]
                )

                try handler.perform([request])

                let recognizedText = (request.results ?? [])
                    .compactMap {
                        $0.topCandidates(1).first?.string.lowercased()
                    }
NSLog(
    "MATIX MAP OCR: %@",
    recognizedText.joined(separator: " | ")
)
                let hasNearby = recognizedText.contains {
                    $0.contains("nearby")
                }

                let hasOverall = recognizedText.contains {
                    $0.contains("overall")
                }

                let hasMapControl = recognizedText.contains {
                    $0.contains("size") || $0.contains("route")
                }

                self.updateMapState(
                    hasNearby && hasOverall && hasMapControl
                )
            } catch {
                NSLog(
                    "MATIX MAP: Detection error: %@",
                    error.localizedDescription
                )

                self.updateMapState(false)
            }
        }
    }

    private func updateMapState(_ detected: Bool) {
        lock.lock()
        defer { lock.unlock() }

        if detected {
            positiveCount += 1
            negativeCount = 0

            if positiveCount >= 1 {
                mapOpen = true
            }
        } else {
            negativeCount += 1
            positiveCount = 0

            if negativeCount >= 2 {
                mapOpen = false
            }
        }
    }
}

// MARK: - VideoToolbox H.264 decoder

private func matixVideoToolboxOutputCallback(
    _ decompressionOutputRefCon: UnsafeMutableRawPointer?,
    _ sourceFrameRefCon: UnsafeMutableRawPointer?,
    _ status: OSStatus,
    _ infoFlags: VTDecodeInfoFlags,
    _ imageBuffer: CVImageBuffer?,
    _ presentationTimeStamp: CMTime,
    _ presentationDuration: CMTime
) {
    guard let decompressionOutputRefCon else { return }
    let decoder = Unmanaged<MatixVideoToolboxDecoder>
        .fromOpaque(decompressionOutputRefCon)
        .takeUnretainedValue()
    decoder.output(status: status, imageBuffer: imageBuffer)
}

final class MatixVideoToolboxDecoder {
    private weak var texture: MatixVideoTexture?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: Data?
    private var pps: Data?
    private var hasReceivedKeyFrame = false
    private let statsLock = NSLock()
    private var decodedFrameCount: Int64 = 0
    private var lastDecodedAt: TimeInterval = 0
    private(set) var decoderLabel = "VideoToolbox"
    private let mapDetector = MatixBgmiMapDetector()

var isMapOpen: Bool {
    mapDetector.isOpen
}

func setMapDetectionEnabled(_ enabled: Bool) {
    mapDetector.setEnabled(enabled)
}

    init(texture: MatixVideoTexture) {
        self.texture = texture
    }

    var decodedFrames: Int64 {
        statsLock.lock()
        defer { statsLock.unlock() }
        return decodedFrameCount
    }

    var lastFrameTime: TimeInterval {
        statsLock.lock()
        defer { statsLock.unlock() }
        return lastDecodedAt
    }

    func resetForNewSession() {
        if let session {
            // Do not invalidate a decoder while asynchronous frames are still in flight.
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        sps = nil
        pps = nil
        hasReceivedKeyFrame = false
    }

    func consume(
        _ packet: Data,
        isConfiguration: Bool,
        isKeyFrame: Bool,
        ptsMicroseconds: UInt64
    ) {
        let nalUnits = Self.splitNALUnits(packet)
        guard !nalUnits.isEmpty else { return }

        for nal in nalUnits {
            guard let first = nal.first else { continue }
            let type = Int(first & 0x1F)
            if type == 7 { sps = nal }
            if type == 8 { pps = nal }
        }

        if isConfiguration {
            rebuildDecoderIfPossible()
            return
        }

        guard rebuildDecoderIfPossible(), let session, let formatDescription else {
            return
        }

        // H.264 inter-frames are not independently decodable. Wait for the first
        // IDR/keyframe after startup or a capture-session restart.
        if isKeyFrame {
            hasReceivedKeyFrame = true
        }
        guard hasReceivedKeyFrame else { return }

        // SPS/PPS are supplied through CMVideoFormatDescription. AUD NAL units
        // are not needed in an individual VideoToolbox access unit.
        let frameNALs = nalUnits.filter { nal in
            guard let first = nal.first else { return false }
            let type = Int(first & 0x1F)
            return type != 7 && type != 8 && type != 9
        }
        guard !frameNALs.isEmpty else { return }

        var lengthPrefixed = Data()
        for nal in frameNALs {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { lengthPrefixed.append(contentsOf: $0) }
            lengthPrefixed.append(nal)
        }
        guard !lengthPrefixed.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: lengthPrefixed.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: lengthPrefixed.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            NSLog("MATIX VIDEO: CMBlockBuffer create failed: %d", blockStatus)
            return
        }

        let copyStatus = lengthPrefixed.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: lengthPrefixed.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            NSLog("MATIX VIDEO: CMBlockBuffer copy failed: %d", copyStatus)
            return
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            // scrcpy forwards MediaCodec.BufferInfo.presentationTimeUs.
            presentationTimeStamp: CMTime(value: Int64(ptsMicroseconds), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = lengthPrefixed.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            NSLog("MATIX VIDEO: CMSampleBuffer create failed: %d", sampleStatus)
            return
        }

        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            // Keep TCP reception independent from the hardware decoder. VideoToolbox
            // invokes the output callback asynchronously; the texture only retains
            // the newest decoded frame, avoiding a growing UI frame queue.
            flags: ._EnableAsynchronousDecompression,
            frameRefcon: nil,
            infoFlagsOut: &infoFlags
        )
        if decodeStatus != noErr {
            NSLog("MATIX VIDEO: VideoToolbox decode failed: %d", decodeStatus)
        }
    }

    @discardableResult
    private func rebuildDecoderIfPossible() -> Bool {
        guard let sps, let pps else { return false }

        if formatDescription != nil && session != nil {
            return true
        }

        var newFormat: CMFormatDescription?
        let formatStatus = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                guard let spsBase = spsBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsBase = ppsBytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pointerBuffer.baseAddress!,
                            parameterSetSizes: sizeBuffer.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &newFormat
                        )
                    }
                }
            }
        }

        guard formatStatus == noErr,
              let videoFormat = newFormat else {
            NSLog("MATIX VIDEO: H.264 SPS/PPS format failed: %d", formatStatus)
            return false
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(dimensions.width),
            kCVPixelBufferHeightKey as String: Int(dimensions.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: matixVideoToolboxOutputCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?

        // Ask VideoToolbox for hardware decode first. If this Mac/codec profile
        // cannot provide it, retry with VideoToolbox's normal decoder selection.
        let hardwareSpec: [String: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true
        ]
        var sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: videoFormat,
            decoderSpecification: hardwareSpec as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &newSession
        )

        if sessionStatus != noErr {
            sessionStatus = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: videoFormat,
                decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary,
                outputCallback: &callbackRecord,
                decompressionSessionOut: &newSession
            )
            decoderLabel = "VideoToolbox fallback"
        } else {
            decoderLabel = "VideoToolbox hardware"
        }

        guard sessionStatus == noErr, let newSession else {
            NSLog("MATIX VIDEO: decoder session create failed: %d", sessionStatus)
            return false
        }

        VTSessionSetProperty(
            newSession,
            key: kVTDecompressionPropertyKey_RealTime,
            value: kCFBooleanTrue
        )

        if let oldSession = session {
            VTDecompressionSessionInvalidate(oldSession)
        }
        session = newSession
        formatDescription = videoFormat
        NSLog("MATIX VIDEO: Decoder ready %dx%d (%@)", dimensions.width, dimensions.height, decoderLabel)
        return true
    }

    func output(status: OSStatus, imageBuffer: CVImageBuffer?) {
        guard status == noErr, let imageBuffer else { return }
        let pixelBuffer = imageBuffer as CVPixelBuffer
        mapDetector.inspect(pixelBuffer)
        statsLock.lock()
        decodedFrameCount += 1
        lastDecodedAt = Date().timeIntervalSince1970
        statsLock.unlock()
        texture?.publish(pixelBuffer)
    }

    func stop() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        hasReceivedKeyFrame = false
    }

    private static func splitNALUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return [] }

        var starts: [(Int, Int)] = []
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 1 {
                starts.append((index, 3))
                index += 3
            } else if index + 4 < bytes.count && bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 0 && bytes[index + 3] == 1 {
                starts.append((index, 4))
                index += 4
            } else {
                index += 1
            }
        }

        if !starts.isEmpty {
            var result: [Data] = []
            for i in starts.indices {
                let start = starts[i].0 + starts[i].1
                var end = i + 1 < starts.count ? starts[i + 1].0 : bytes.count
                while end > start && bytes[end - 1] == 0 { end -= 1 }
                if end > start { result.append(Data(bytes[start..<end])) }
            }
            return result
        }

        // Some MediaCodec implementations emit four-byte length-prefixed NALs.
        var lengthPrefixed: [Data] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = (Int(bytes[offset]) << 24) |
                (Int(bytes[offset + 1]) << 16) |
                (Int(bytes[offset + 2]) << 8) |
                Int(bytes[offset + 3])
            offset += 4
            if length <= 0 || length > bytes.count - offset {
                lengthPrefixed.removeAll()
                break
            }
            lengthPrefixed.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        if !lengthPrefixed.isEmpty && offset == bytes.count {
            return lengthPrefixed
        }
        return [data]
    }
}

// MARK: - Scrcpy v5 framed video stream receiver

final class MatixScrcpyStreamClient {
    private enum ReadPhase {
        case dummyByte
        case deviceMetadata
        case codecId
        case initialSession
        case packets
    }
    func setMapDetectionEnabled(_ enabled: Bool) {
    decoder.setMapDetectionEnabled(enabled)
}

    private struct PendingPacket {
        let isConfiguration: Bool
        let pts: UInt64
        let isKeyFrame: Bool
        let size: Int
    }

    private let queue = DispatchQueue(label: "com.matix.pcob.scrcpy-video", qos: .userInteractive)
    private let statsLock = NSLock()
    private let decoder: MatixVideoToolboxDecoder
    private let sessionId: String
    private var connection: NWConnection?
    private var audioClient: MatixScrcpyAudioClient?
    private var buffer = Data()
    private var phase: ReadPhase = .dummyByte
    private var pendingPacket: PendingPacket?
    private var retryCount = 0
    private var stopped = false
    private var connected = false
    private var deviceName = ""
    private var width = 0
    private var height = 0
    private var receivedFrames: Int64 = 0
    private var receivedBytes: Int64 = 0
    private var lastMetricTime = Date().timeIntervalSince1970
    private var lastReceivedForFPS: Int64 = 0
    private var lastDecodedForFPS: Int64 = 0
    private var receivedFPS: Double = 0
    private var decodedFPS: Double = 0
    private var streamError: String?
    

    init(texture: MatixVideoTexture, sessionId: String) {
    self.sessionId = sessionId
    decoder = MatixVideoToolboxDecoder(texture: texture)
}

    func start(host: String, port: Int) {
        queue.async { [weak self] in
            self?.connect(host: host, port: port)
        }
    }

    private func connect(host: String, port: Int) {
        guard !stopped else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            setError("Invalid forwarded TCP port: \(port)")
            return
        }

        let parameters = NWParameters.tcp
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let newConnection = NWConnection(to: endpoint, using: parameters)
        connection = newConnection
        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self, let newConnection, !self.stopped else { return }
            switch state {
            case .ready:
                self.statsLock.lock()
                self.connected = true
                self.streamError = nil
                self.statsLock.unlock()
                NSLog("MATIX VIDEO: TCP connected to %@:%d", host, port)

// Open the second scrcpy socket only after the video socket connects.
// This preserves the server's expected video-then-audio connection order.
if self.audioClient == nil {
let audio = MatixScrcpyAudioClient(sessionId: self.sessionId)
    self.audioClient = audio
    audio.start(host: host, port: port)
}

self.receiveNext(on: newConnection)
            case .failed(let error):
                self.statsLock.lock()
                self.connected = false
                self.streamError = error.localizedDescription
                self.statsLock.unlock()
                newConnection.cancel()
                if self.retryCount < 8 {
                    self.retryCount += 1
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                        self.resetParser()
                        self.connect(host: host, port: port)
                    }
                }
            case .cancelled:
                self.statsLock.lock()
                self.connected = false
                self.statsLock.unlock()
            default:
                break
            }
        }
        newConnection.start(queue: queue)
    }

    private func receiveNext(on connection: NWConnection) {
        guard !stopped else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.statsLock.lock()
                self.receivedBytes += Int64(data.count)
                self.statsLock.unlock()
                self.buffer.append(data)
                self.parseAvailableData()
            }
            if let error {
                self.setError("Video socket receive failed: \(error.localizedDescription)")
                return
            }
            if isComplete {
                self.setError("Android video socket closed")
                return
            }
            self.receiveNext(on: connection)
        }
    }

    private func parseAvailableData() {
        while true {
            switch phase {
            case .dummyByte:
                guard take(1) != nil else { return }
                phase = .deviceMetadata

            case .deviceMetadata:
                guard let metadata = take(64) else { return }
                let nameBytes = metadata.prefix { $0 != 0 }
                deviceName = String(bytes: nameBytes, encoding: .utf8) ?? "Android device"
                phase = .codecId

            case .codecId:
                guard let codec = take(4) else { return }
                let codecName = String(data: codec, encoding: .ascii) ?? "unknown"
                guard codecName == "h264" else {
                    setError("Unsupported scrcpy codec: \(codecName). Expected h264.")
                    return
                }
                phase = .initialSession

            case .initialSession:
                guard let sessionHeader = take(12) else { return }
                guard applySessionHeader(sessionHeader) else {
                    setError("Invalid initial scrcpy video session header")
                    return
                }
                phase = .packets

            case .packets:
                if let pendingPacket {
                    guard let payload = take(pendingPacket.size) else { return }
                    if !pendingPacket.isConfiguration {
                        statsLock.lock()
                        receivedFrames += 1
                        statsLock.unlock()
                    }
                    decoder.consume(
                        payload,
                        isConfiguration: pendingPacket.isConfiguration,
                        isKeyFrame: pendingPacket.isKeyFrame,
                        ptsMicroseconds: pendingPacket.pts
                    )
                    self.pendingPacket = nil
                    continue
                }

                guard let header = take(12) else { return }
                if header[0] & 0x80 != 0 {
                    guard applySessionHeader(header) else {
                        setError("Invalid scrcpy video session header")
                        return
                    }
                    decoder.resetForNewSession()
                    continue
                }

                let ptsAndFlags = readUInt64BE(header, offset: 0)
                let isConfiguration = (ptsAndFlags & (UInt64(1) << 62)) != 0
                let pts = ptsAndFlags & ((UInt64(1) << 61) - 1)
                let size = Int(readUInt32BE(header, offset: 8))
                guard size > 0 && size <= 16 * 1024 * 1024 else {
                    setError("Invalid H.264 packet size: \(size)")
                    return
                }
                pendingPacket = PendingPacket(
                    isConfiguration: isConfiguration,
                    pts: pts,
                    isKeyFrame: (ptsAndFlags & (UInt64(1) << 61)) != 0,
                    size: size
                )
            }
        }
    }

    private func applySessionHeader(_ data: Data) -> Bool {
        guard data.count == 12, data[0] & 0x80 != 0 else { return false }
        let newWidth = Int(readUInt32BE(data, offset: 4))
        let newHeight = Int(readUInt32BE(data, offset: 8))
        guard newWidth > 0 && newHeight > 0 && newWidth <= 8192 && newHeight <= 8192 else { return false }
        statsLock.lock()
        width = newWidth
        height = newHeight
        statsLock.unlock()
        NSLog("MATIX VIDEO: Scrcpy session %dx%d", newWidth, newHeight)
        return true
    }

    private func take(_ count: Int) -> Data? {
        guard count >= 0, buffer.count >= count else { return nil }
        let output = buffer.subdata(in: 0..<count)
        buffer.removeSubrange(0..<count)
        return output
    }

    private func resetParser() {
        buffer.removeAll(keepingCapacity: true)
        phase = .dummyByte
        pendingPacket = nil
    }

    private func setError(_ message: String) {
        statsLock.lock()
        connected = false
        streamError = message
        statsLock.unlock()
        NSLog("MATIX VIDEO ERROR: %@", message)
    }

    func metrics() -> [String: Any] {
        let now = Date().timeIntervalSince1970
        let decoded = decoder.decodedFrames
        statsLock.lock()
        let elapsed = max(0.001, now - lastMetricTime)
        receivedFPS = Double(receivedFrames - lastReceivedForFPS) / elapsed
        decodedFPS = Double(decoded - lastDecodedForFPS) / elapsed
        lastMetricTime = now
        lastReceivedForFPS = receivedFrames
        lastDecodedForFPS = decoded
        let result: [String: Any] = [
            "connected": connected,
            "deviceName": deviceName,
            "mapOpen": decoder.isMapOpen,
            "width": width,
            "height": height,
            "receivedFPS": receivedFPS,
            "decodedFPS": decodedFPS,
            "framesReceived": receivedFrames,
            "framesDecoded": decoded,
            "bytesReceived": receivedBytes,
            "lastFrameAgeMs": decoder.lastFrameTime > 0 ? max(0, (now - decoder.lastFrameTime) * 1000) : -1,
            "decoder": decoder.decoderLabel,
            "error": streamError ?? ""
        ]
        statsLock.unlock()
        return result
    }

    func stop() {
        // Capture self strongly until teardown finishes. The plugin releases its
        // reference immediately after calling stop().
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            connection?.stateUpdateHandler = nil
            connection?.cancel()
connection = nil

audioClient?.stop()
audioClient = nil

decoder.stop()
        }
    }
}

// MARK: - Shared low-latency audio output

final class MatixAudioOutput {
    static let shared = MatixAudioOutput()

    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        standardFormatWithSampleRate: 48_000,
        channels: 2
    )!

    private var activeSessionId: String?

    private init() {
        engine.attach(player)
        engine.connect(
            player,
            to: engine.mainMixerNode,
            format: format
        )

        do {
            try engine.start()
            NSLog("MATIX AUDIO: Audio engine started")
        } catch {
            NSLog(
                "MATIX AUDIO ERROR: Audio engine failed: %@",
                error.localizedDescription
            )
        }
    }

    func setActiveSession(_ sessionId: String?) {
        lock.lock()
        defer { lock.unlock() }

        guard activeSessionId != sessionId else { return }

        activeSessionId = sessionId

        // Discard any queued audio from the previous phone.
        player.stop()

        if sessionId != nil {
            do {
                if !engine.isRunning {
                    try engine.start()
                }
                player.play()
            } catch {
                NSLog(
                    "MATIX AUDIO ERROR: Playback start failed: %@",
                    error.localizedDescription
                )
            }
        }

        NSLog(
            "MATIX AUDIO: Active source = %@",
            sessionId ?? "NONE"
        )
    }

    func enqueue(_ data: Data, sessionId: String) {
        lock.lock()
        defer { lock.unlock() }

        guard activeSessionId == sessionId else { return }

        // 16-bit stereo PCM = 4 bytes per audio frame.
        let frameCount = data.count / 4
        guard frameCount > 0 else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)

        guard let channels = buffer.floatChannelData else {
            return
        }

        data.withUnsafeBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)

            guard samples.count >= frameCount * 2 else { return }

            for frame in 0..<frameCount {
                let left = Int16(littleEndian: samples[frame * 2])
                let right = Int16(littleEndian: samples[frame * 2 + 1])

                channels[0][frame] = Float(left) / 32768.0
                channels[1][frame] = Float(right) / 32768.0
            }
        }

        player.scheduleBuffer(buffer)

        if !player.isPlaying {
            player.play()
        }
    }

    func stopSession(_ sessionId: String) {
        lock.lock()
        let shouldStop = activeSessionId == sessionId
        lock.unlock()

        if shouldStop {
            setActiveSession(nil)
        }
    }
}

// MARK: - Scrcpy raw audio stream receiver (diagnostic stage)

final class MatixScrcpyAudioClient {
    private enum ReadPhase {
        case codecId
        case packets
    }

    private let queue = DispatchQueue(
        label: "com.matix.pcob.scrcpy-audio",
        qos: .userInteractive
    )
private let sessionId: String

    private var connection: NWConnection?
    private var buffer = Data()
    private var phase: ReadPhase = .codecId
    private var pendingPacketSize: Int?
    private var stopped = false
    private var connected = false
    private var receivedPackets: Int64 = 0
    private var receivedBytes: Int64 = 0
    init(sessionId: String) {
    self.sessionId = sessionId
}

    func start(host: String, port: Int) {
        queue.async { [weak self] in
            self?.connect(host: host, port: port)
        }
    }

    private func connect(host: String, port: Int) {
        guard !stopped else { return }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            NSLog("MATIX AUDIO ERROR: Invalid TCP port %d", port)
            return
        }

        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: nwPort
        )

        let newConnection = NWConnection(
            to: endpoint,
            using: .tcp
        )

        connection = newConnection

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self,
                  let newConnection,
                  !self.stopped else {
                return
            }

            switch state {
            case .ready:
                self.connected = true
                NSLog(
                    "MATIX AUDIO: TCP connected to %@:%d",
                    host,
                    port
                )
                self.receiveNext(on: newConnection)

            case .failed(let error):
                self.connected = false
                NSLog(
                    "MATIX AUDIO ERROR: TCP connection failed: %@",
                    error.localizedDescription
                )

            case .cancelled:
                self.connected = false
                NSLog("MATIX AUDIO: TCP connection cancelled")

            default:
                break
            }
        }

        newConnection.start(queue: queue)
    }

    private func receiveNext(on connection: NWConnection) {
        guard !stopped else { return }

        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 65_536
        ) { [weak self, weak connection] data, _, isComplete, error in

            guard let self,
                  let connection,
                  !self.stopped else {
                return
            }

            if let data, !data.isEmpty {
                self.receivedBytes += Int64(data.count)
                self.buffer.append(data)
                self.parseAvailableData()
            }

            if let error {
                NSLog(
                    "MATIX AUDIO ERROR: Receive failed: %@",
                    error.localizedDescription
                )
                return
            }

            if isComplete {
                NSLog("MATIX AUDIO: Android audio socket closed")
                return
            }

            self.receiveNext(on: connection)
        }
    }

    private func parseAvailableData() {
        while !stopped {
            switch phase {
            case .codecId:
                guard let codec = take(4) else {
                    return
                }

                let codecBytes = [UInt8](codec)

                // Scrcpy sends four zero bytes if audio capture is disabled.
                if codecBytes == [0, 0, 0, 0] {
                    NSLog(
                        "MATIX AUDIO ERROR: Android disabled audio capture"
                    )
                    return
                }

                // Scrcpy RAW codec ID is 0x00726177.
                guard codecBytes == [0, 0x72, 0x61, 0x77] else {
                    NSLog(
                        "MATIX AUDIO ERROR: Unexpected codec bytes: %@",
                        codecBytes.map {
                            String(format: "%02X", $0)
                        }.joined(separator: " ")
                    )
                    return
                }

                NSLog(
                    "MATIX AUDIO: RAW PCM codec confirmed (48 kHz, stereo, 16-bit)"
                )

                phase = .packets

            case .packets:
                if let packetSize = pendingPacketSize {
                    guard let payload = take(packetSize) else {
                        return
                    }

                    receivedPackets += 1
MatixAudioOutput.shared.enqueue(
    payload,
    sessionId: sessionId
)
                    if receivedPackets == 1 || receivedPackets % 100 == 0 {
                        NSLog(
                            "MATIX AUDIO: Packets=%lld, lastPacket=%d bytes, totalBytes=%lld",
                            receivedPackets,
                            payload.count,
                            receivedBytes
                        )
                    }

                    pendingPacketSize = nil
                    continue
                }

                guard let header = take(12) else {
                    return
                }

                let ptsAndFlags = readUInt64BE(header, offset: 0)
                let isConfiguration =
                    (ptsAndFlags & (UInt64(1) << 62)) != 0

                let packetSize = Int(
                    readUInt32BE(header, offset: 8)
                )

                guard packetSize > 0 && packetSize <= 1_048_576 else {
                    NSLog(
                        "MATIX AUDIO ERROR: Invalid packet size: %d",
                        packetSize
                    )
                    return
                }

                if isConfiguration {
                    NSLog(
                        "MATIX AUDIO: Unexpected RAW PCM configuration packet"
                    )
                }

                pendingPacketSize = packetSize
            }
        }
    }

    private func take(_ count: Int) -> Data? {
        guard count >= 0, buffer.count >= count else {
            return nil
        }

        let output = buffer.subdata(in: 0..<count)
        buffer.removeSubrange(0..<count)
        return output
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }

            stopped = true
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            connection = nil

            buffer.removeAll()
            NSLog("MATIX AUDIO: Receiver stopped")
        }
    }
}

// MARK: - Flutter plugin


public class MatixVideoPlugin: NSObject, FlutterPlugin {
    private struct StreamSession {
        let texture: MatixVideoTexture
        let textureId: Int64
        let client: MatixScrcpyStreamClient
    }

    private let textureRegistry: FlutterTextureRegistry
    private var sessions: [String: StreamSession] = [:]

    private init(textureRegistry: FlutterTextureRegistry) {
        self.textureRegistry = textureRegistry
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = MatixVideoPlugin(textureRegistry: registrar.textures)
        let channel = FlutterMethodChannel(
            name: "matix_pcob/video",
            binaryMessenger: registrar.messenger
        )
        registrar.addMethodCallDelegate(instance, channel: channel)
        NSLog("MATIX VIDEO: Multi-session VideoToolbox plugin registered")
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
            case "setAudioSource":
    guard let arguments = call.arguments as? [String: Any],
          let sessionId = arguments["sessionId"] as? String else {
        result(FlutterError(
            code: "BAD_ARGUMENTS",
            message: "setAudioSource requires sessionId",
            details: nil
        ))
        return
    }

    MatixAudioOutput.shared.setActiveSession(
        sessionId.isEmpty ? nil : sessionId
    )

    result(nil)
        case "startStream":
            guard let arguments = call.arguments as? [String: Any],
                  let sessionId = arguments["sessionId"] as? String,
                  !sessionId.isEmpty,
                  let host = arguments["host"] as? String,
                  let port = arguments["port"] as? Int else {
                result(FlutterError(
                    code: "BAD_ARGUMENTS",
                    message: "startStream requires sessionId, host and port",
                    details: nil
                ))
                return
            }

            // Restarting one phone must not affect any other phone.
            stopSession(sessionId)

            let newTexture = MatixVideoTexture()
            let newTextureId = textureRegistry.register(newTexture)

            guard newTextureId != 0 else {
                result(FlutterError(
                    code: "TEXTURE_FAILED",
                    message: "Flutter texture registration failed",
                    details: nil
                ))
                return
            }

            newTexture.onFrameAvailable = { [weak self] in
                DispatchQueue.main.async {
                    guard let self,
                          self.sessions[sessionId]?.textureId == newTextureId else {
                        return
                    }
                    self.textureRegistry.textureFrameAvailable(newTextureId)
                }
            }

let client = MatixScrcpyStreamClient(
    texture: newTexture,
    sessionId: sessionId
)
            sessions[sessionId] = StreamSession(
                texture: newTexture,
                textureId: newTextureId,
                client: client
            )

            client.start(host: host, port: port)

            NSLog("MATIX VIDEO: Started session %@ with texture %lld", sessionId, newTextureId)
            result(newTextureId)
            case "setMapDetectionEnabled":
    guard let arguments = call.arguments as? [String: Any],
          let sessionId = arguments["sessionId"] as? String,
          let enabled = arguments["enabled"] as? Bool else {
        result(FlutterError(
            code: "BAD_ARGUMENTS",
            message: "setMapDetectionEnabled requires sessionId and enabled",
            details: nil
        ))
        return
    }

    guard let session = sessions[sessionId] else {
        result(FlutterError(
            code: "SESSION_NOT_FOUND",
            message: "Video session not found",
            details: nil
        ))
        return
    }

    NSLog(
        "MATIX MAP: Native detection %@ for %@",
        enabled ? "ENABLED" : "DISABLED",
        sessionId
    )

    session.client.setMapDetectionEnabled(enabled)
    result(nil)
        case "getMetrics":
            guard let arguments = call.arguments as? [String: Any],
                  let sessionId = arguments["sessionId"] as? String else {
                result(FlutterError(
                    code: "BAD_ARGUMENTS",
                    message: "getMetrics requires sessionId",
                    details: nil
                ))
                return
            }

            result(sessions[sessionId]?.client.metrics() ?? [
                "connected": false,
                "mapOpen": false,
                "width": 0,
                "height": 0,
                "receivedFPS": 0.0,
                "decodedFPS": 0.0,
                "framesReceived": 0,
                "framesDecoded": 0,
                "bytesReceived": 0,
                "lastFrameAgeMs": -1,
                "decoder": "VideoToolbox",
                "error": "Stream session not found"
            ])

        case "stopStream":
            guard let arguments = call.arguments as? [String: Any],
                  let sessionId = arguments["sessionId"] as? String else {
                result(FlutterError(
                    code: "BAD_ARGUMENTS",
                    message: "stopStream requires sessionId",
                    details: nil
                ))
                return
            }

            stopSession(sessionId)
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func stopSession(_ sessionId: String) {
        guard let session = sessions.removeValue(forKey: sessionId) else {
            return
        }
MatixAudioOutput.shared.stopSession(sessionId)
        session.client.stop()
        textureRegistry.unregisterTexture(session.textureId)

        NSLog("MATIX VIDEO: Stopped session %@", sessionId)
    }
}

private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
    return (UInt32(data[offset]) << 24) |
        (UInt32(data[offset + 1]) << 16) |
        (UInt32(data[offset + 2]) << 8) |
        UInt32(data[offset + 3])
}

private func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
    var value: UInt64 = 0
    for index in 0..<8 {
        value = (value << 8) | UInt64(data[offset + index])
    }
    return value
}
