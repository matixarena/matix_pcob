import Cocoa
import FlutterMacOS
import Network
import CoreMedia
import CoreVideo
import VideoToolbox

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
            flags: kVTDecodeFrame_EnableAsynchronousDecompression,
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
              let videoFormat = newFormat as? CMVideoFormatDescription else {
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

    private struct PendingPacket {
        let isConfiguration: Bool
        let pts: UInt64
        let isKeyFrame: Bool
        let size: Int
    }

    private let queue = DispatchQueue(label: "com.matix.pcob.scrcpy-video", qos: .userInteractive)
    private let statsLock = NSLock()
    private let decoder: MatixVideoToolboxDecoder
    private var connection: NWConnection?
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

    init(texture: MatixVideoTexture) {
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
            decoder.stop()
        }
    }
}

// MARK: - Flutter plugin

public class MatixVideoPlugin: NSObject, FlutterPlugin {
    private let textureRegistry: FlutterTextureRegistry
    private var texture: MatixVideoTexture?
    private var textureId: Int64?
    private var streamClient: MatixScrcpyStreamClient?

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
        NSLog("MATIX VIDEO: Native VideoToolbox plugin registered")
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "startStream":
            guard let arguments = call.arguments as? [String: Any],
                  let host = arguments["host"] as? String,
                  let port = arguments["port"] as? Int else {
                result(FlutterError(code: "BAD_ARGUMENTS", message: "startStream requires host and port", details: nil))
                return
            }
            stopCurrentStream()
            let newTexture = MatixVideoTexture()
            let newTextureId = textureRegistry.register(newTexture)
            guard newTextureId != 0 else {
                result(FlutterError(code: "TEXTURE_FAILED", message: "Flutter texture registration failed", details: nil))
                return
            }
            texture = newTexture
            textureId = newTextureId
            newTexture.onFrameAvailable = { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.textureId == newTextureId else { return }
                    self.textureRegistry.textureFrameAvailable(newTextureId)
                }
            }
            let client = MatixScrcpyStreamClient(texture: newTexture)
            streamClient = client
            client.start(host: host, port: port)
            result(newTextureId)

        case "getMetrics":
            result(streamClient?.metrics() ?? [
                "connected": false,
                "width": 0,
                "height": 0,
                "receivedFPS": 0.0,
                "decodedFPS": 0.0,
                "framesReceived": 0,
                "framesDecoded": 0,
                "bytesReceived": 0,
                "lastFrameAgeMs": -1,
                "decoder": "VideoToolbox",
                "error": "Stream not started"
            ])

        case "stopStream":
            stopCurrentStream()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func stopCurrentStream() {
        streamClient?.stop()
        streamClient = nil
        if let textureId {
            textureRegistry.unregisterTexture(textureId)
        }
        textureId = nil
        texture = nil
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
