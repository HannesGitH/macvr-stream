// libmacvr: the Mac side of the stream as a library for Vivecraft (called through Java FFM).
// The game calls macvr_wait_tracking() at the start of a frame and macvr_submit() with the
// rendered side-by-side image at the end; this library runs the TCP server, converts to NV12,
// encodes HEVC with VideoToolbox and sends the frames. Protocol: ../protocol/protocol.h
import Accelerate
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

enum Msg: UInt32 { case hello = 1, tracking, video, idrRequest, stats, haptic, audio, feedback }
private let trackingSize = 272
private let viewsOffset = 24  // Tracking.views starts after seq, sampleTime, targetTime

private func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

private struct Writer {
    var d = [UInt8]()
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d += $0 } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d += $0 } }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
}

private func le32(_ b: [UInt8], _ o: Int) -> UInt32 { b.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: UInt32.self)) } }
private func le64(_ b: [UInt8], _ o: Int) -> UInt64 { b.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: UInt64.self)) } }

private func writeAll(_ fd: Int32, _ b: UnsafeRawBufferPointer) -> Bool {
    var off = 0
    while off < b.count {
        let n = Darwin.send(fd, b.baseAddress! + off, b.count - off, 0)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        off += n
    }
    return true
}

private func readExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: count)
    var off = 0
    while off < count {
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + off, count - off, 0) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return nil }
        off += n
    }
    return buf
}

private func annexB(_ sb: CMSampleBuffer, keyframe: Bool) -> [UInt8] {
    var out = [UInt8]()
    let sc: [UInt8] = [0, 0, 0, 1]
    var nalLen: Int32 = 4
    if let fmt = CMSampleBufferGetFormatDescription(sb) {
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                           parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLen)
        if keyframe {
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                                                                   parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let ptr { out += sc; out += UnsafeBufferPointer(start: ptr, count: size) }
            }
        }
    }
    guard let bb = CMSampleBufferGetDataBuffer(sb) else { return out }
    let total = CMBlockBufferGetDataLength(bb)
    var data = [UInt8](repeating: 0, count: total)
    _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: total, destination: $0.baseAddress!) }
    var o = 0
    let L = Int(nalLen)
    while o + L <= total {
        var n = 0
        for i in 0..<L { n = (n << 8) | Int(data[o + i]) }
        o += L
        guard n > 0, o + n <= total else { break }
        out += sc
        out += data[o..<(o + n)]
        o += n
    }
    return out
}

final class MacVRServer {
    static var shared: MacVRServer?

    let port: UInt16
    // adaptive bitrate: maxBitrate is the ceiling from the settings, targetBitrate follows the link and the headset's decoder
    let maxBitrate: Int
    let minBitrate = 10_000_000
    var targetBitrate: Int
    var appliedBitrate = 0          // last AverageBitRate given to the encoder
    var rateCorrection = 1.0        // compensates the encoder over/undershooting its average
    var netHistory = [Double]()     // recent transfer times from the headset, the minimum is the link's baseline
    var lastDecrease: UInt64 = 0
    var lastReason = ""
    var abrDropped = 0
    var netAvg = 0.0, decodeAvg = 0.0   // smoothed over ~0.3 s
    var queueStrikes = 0, netStrikes = 0, lastUnsent = 0
    var linkBitrate = Int.max   // what the link carried when the send queue last backed up

    let lock = NSCondition()
    // connection
    var fd: Int32 = -1
    var connected = false
    let sendLock = NSLock()
    // headset info
    var eyeW = 0, eyeH = 0
    var hz: Float = 72
    // tracking
    var latest: [UInt8]?
    var latestSeq: UInt64 = 0
    var handedOutSeq: UInt64 = 0
    // encoder
    var encoder: VTCompressionSession?
    var encW = 0, encH = 0
    var forceKey = true
    var inFlight = 0
    // when each tracking message arrived, to report the whole time spent on the Mac
    var trackingArrival = [(UInt64, UInt64)](repeating: (0, 0), count: 256)
    var statGame = 0.0
    var frameId = UInt64(Date().timeIntervalSince1970 * 1000) * 100
    var convInfo = vImage_ARGBToYpCbCr()
    // stats
    var questStats = ""
    var statFrames = 0, statBytes = 0, statConvert = 0.0, statEncode = 0.0, statDropped = 0, statStart = nowNs()
    var macStats = ""

    init(port: UInt16, bitrateMbps: Int) {
        self.port = port
        self.maxBitrate = bitrateMbps * 1_000_000
        self.targetBitrate = min(maxBitrate, 100_000_000)
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &convInfo, kvImageARGB8888, kvImage420Yp8_CbCr8, 0)
    }

    // listening socket; wireless = listen on all interfaces and answer discovery broadcasts, else only localhost (USB via adb reverse)
    var listenFd: Int32 = -1
    var listenGen = 0
    var wireless = false
    var discoveryStarted = false

    func start() -> Bool {
        signal(SIGPIPE, SIG_IGN)
        if let env = ProcessInfo.processInfo.environment["MACVR_LISTEN"], env != "127.0.0.1" { wireless = true }
        guard openListener() else { return false }
        if wireless { startDiscovery() }
        Thread { self.adbLoop() }.start()
        return true
    }

    func openListener() -> Bool {
        let lfd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, wireless ? "0.0.0.0" : "127.0.0.1", &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0, listen(lfd, 4) == 0 else { close(lfd); return false }
        lock.lock()
        listenGen += 1
        let gen = listenGen
        listenFd = lfd
        lock.unlock()
        Thread { self.acceptLoop(lfd, gen) }.start()
        return true
    }

    /// switches between USB only and USB + Wi-Fi, while running
    func setWireless(_ on: Bool) -> Bool {
        lock.lock()
        if wireless == on { lock.unlock(); return true }
        wireless = on
        let old = listenFd
        listenGen += 1
        listenFd = -1
        // drop the current connection, the headset reconnects within a second over whatever is allowed now
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        if old >= 0 { Darwin.shutdown(old, SHUT_RDWR); close(old) }
        if on { startDiscovery() }
        return openListener()
    }

    /// answers "MACVR?" UDP broadcasts from headsets on the local network with "MACVR!" + port, while wireless is on
    func startDiscovery() {
        lock.lock()
        if discoveryStarted { lock.unlock(); return }
        discoveryStarted = true
        lock.unlock()
        Thread {
            let u = socket(AF_INET, SOCK_DGRAM, 0)
            var yes: Int32 = 1
            setsockopt(u, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = self.port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(u, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard ok == 0 else { close(u); return }
            var buf = [UInt8](repeating: 0, count: 64)
            while true {
                var from = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(u, &buf, buf.count, 0, $0, &fromLen) } }
                if n < 0 { usleep(100_000); continue }
                self.lock.lock(); let on = self.wireless; self.lock.unlock()
                guard on, n >= 6, Array(buf[0..<6]) == Array("MACVR?".utf8) else { continue }
                var reply = Array("MACVR!".utf8)
                reply += [UInt8(self.port & 0xff), UInt8(self.port >> 8)]
                _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(u, reply, reply.count, 0, $0, fromLen) } }
            }
        }.start()
    }

    // keeps "adb reverse" in place so the headset can reach us over USB, also after replugging the cable
    func adbLoop() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [ProcessInfo.processInfo.environment["MACVR_ADB"], home + "/Library/Android/sdk/platform-tools/adb",
                          "/opt/homebrew/bin/adb", "/usr/local/bin/adb"].compactMap { $0 }
        guard let adb = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        while true {
            lock.lock(); let c = connected; lock.unlock()
            if !c {
                // set up the tunnel on every attached device, so a phone plugged in next to the headset doesn't take it
                for serial in adbDevices(adb) {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: adb)
                    p.arguments = ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"]
                    p.standardOutput = FileHandle.nullDevice
                    p.standardError = FileHandle.nullDevice
                    try? p.run()
                    p.waitUntilExit()
                }
            }
            sleep(2)
        }
    }

    func adbDevices(_ adb: String) -> [String] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["devices"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            return f.count >= 2 && f[1] == "device" ? String(f[0]) : nil
        }
    }

    func acceptLoop(_ lfd: Int32, _ gen: Int) {
        while true {
            let cfd = accept(lfd, nil, nil)
            lock.lock(); let current = listenGen == gen; lock.unlock()
            if !current { if cfd >= 0 { close(cfd) }; return }
            if cfd < 0 { usleep(10_000); continue }
            var one: Int32 = 1, sndbuf: Int32 = 4 << 20
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
            fd = cfd
            lock.unlock()
            Thread { self.readLoop(cfd) }.start()
        }
    }

    func readLoop(_ cfd: Int32) {
        while true {
            guard let h = readExact(cfd, 8) else { break }
            let type = le32(h, 0), len = Int(le32(h, 4))
            guard len < 64 << 20, let p = readExact(cfd, len) else { break }
            switch Msg(rawValue: type) {
            case .hello where p.count >= 16:
                lock.lock()
                eyeW = Int(le32(p, 4)); eyeH = Int(le32(p, 8)); hz = Float(bitPattern: le32(p, 12))
                connected = true
                forceKey = true
                resetAdaptive()
                lock.broadcast()
                lock.unlock()
            case .tracking where p.count >= trackingSize:
                lock.lock()
                latest = Array(p[0..<trackingSize]); latestSeq = le64(p, 0)
                trackingArrival[Int(latestSeq % 256)] = (latestSeq, nowNs())
                lock.broadcast()
                lock.unlock()
            case .idrRequest:
                lock.lock(); forceKey = true; lock.unlock()
            case .feedback where p.count >= 16:
                onFeedback(decode: Double(Float(bitPattern: le32(p, 0))), network: Double(Float(bitPattern: le32(p, 4))),
                           frames: Int(le32(p, 8)), lost: Int(le32(p, 12)))
            case .stats:
                lock.lock(); questStats = String(decoding: p, as: UTF8.self); lock.unlock()
            default: break
            }
        }
        lock.lock()
        if fd == cfd { fd = -1; connected = false; latest = nil }
        lock.broadcast()
        lock.unlock()
        close(cfd)
    }

    /// what the encoder should be asked for, lock held or not needed
    func effectiveBitrate() -> Int {
        let b = Int(Double(targetBitrate) * rateCorrection)
        // only change the encoder for differences above 3 %, it resets parts of its rate control each time
        return appliedBitrate > 0 && abs(b - appliedBitrate) < appliedBitrate / 33 ? appliedBitrate : b
    }

    /// bytes queued in the socket but not sent yet
    func unsentBytes() -> Int {
        lock.lock(); let cfd = fd; lock.unlock()
        guard cfd >= 0 else { return 0 }
        var v: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(cfd, SOL_SOCKET, SO_NWRITE, &v, &len) == 0 ? Int(v) : 0
    }

    /// adaptive bitrate, ~10 times a second. Lowers it when the headset decodes too slowly, a backlog builds up in the
    /// send queue, frames get lost, or the transfer time stays well above the link's baseline; otherwise slowly back up
    /// to the maximum. Wi-Fi has a higher and jumpier transfer time than USB at any bitrate, so single spikes and a steady
    /// higher delay don't count, only a sustained rise or a backlog that stays.
    func onFeedback(decode: Double, network: Double, frames: Int, lost: Int) {
        let unsent = unsentBytes()
        lock.lock(); defer { lock.unlock() }
        let now = nowNs()
        if frames > 0 {
            if network > 0 {
                netHistory.append(network)
                if netHistory.count > 100 { netHistory.removeFirst() }
                netAvg = netAvg == 0 ? network : netAvg * 0.7 + network * 0.3
            }
            decodeAvg = decodeAvg == 0 ? decode : decodeAvg * 0.7 + decode * 0.3
        }
        let base = netHistory.min() ?? network
        let avgFrameBytes = Double(targetBitrate) / 8 / Double(max(hz, 30))
        // a few frames waiting in the socket are normal on Wi-Fi; one that stays means the link carries less than we send
        // (and only while it doesn't drain: after a decrease the old backlog takes a moment to go out)
        queueStrikes = Double(unsent) > max(avgFrameBytes * 4, 300_000) && Double(unsent) > Double(lastUnsent) * 0.9 ? queueStrikes + 1 : 0
        lastUnsent = unsent
        netStrikes = netHistory.count >= 20 && netAvg > base + max(8, base) ? netStrikes + 1 : 0
        var reason = "", factor = 0.8, linkLimited = false
        if frames > 0 && decodeAvg > 12.5 { reason = String(format: "decode %.1f ms", decodeAvg) }
        else if queueStrikes >= 4 { reason = "send queue \(unsent / 1024) KB"; linkLimited = true }
        else if lost > 2 { reason = "\(lost) frames lost on the headset" }
        else if abrDropped > 2 { reason = "encoder busy" }
        // delay alone never pushes the bitrate below 30 % of the maximum: a lower bitrate doesn't make Wi-Fi faster
        else if netStrikes >= 8 && targetBitrate > maxBitrate * 3 / 10 {
            reason = String(format: "network %.1f ms (base %.1f)", netAvg, base); factor = 0.9
        }
        abrDropped = 0
        if !reason.isEmpty {
            if now - lastDecrease > 300_000_000 {
                targetBitrate = max(minBitrate, Int(Double(targetBitrate) * factor))
                lastDecrease = now
                lastReason = reason
                queueStrikes = 0; netStrikes = 0
                if linkLimited { linkBitrate = targetBitrate }
            }
        } else if now - lastDecrease > 2_000_000_000 {
            // quickly back to what the link carried, then probe above it slowly (~3 % of the maximum per second)
            let step = targetBitrate < linkBitrate * 9 / 10 ? maxBitrate / 50 : maxBitrate / 300
            targetBitrate = min(maxBitrate, targetBitrate + step)
            linkBitrate = max(linkBitrate, targetBitrate)
        }
    }

    /// a new connection may be a different link (USB or Wi-Fi): forget what was learnt about the old one
    func resetAdaptive() {
        netHistory.removeAll(); netAvg = 0; decodeAvg = 0; queueStrikes = 0; netStrikes = 0; lastUnsent = 0
        linkBitrate = maxBitrate
        targetBitrate = min(maxBitrate, 100_000_000)
        lastDecrease = 0
    }

    func send(_ type: Msg, _ payload: [UInt8]) {
        var w = Writer()
        w.u32(type.rawValue); w.u32(UInt32(payload.count)); w.d += payload
        lock.lock(); let cfd = fd; lock.unlock()
        guard cfd >= 0 else { return }
        sendLock.lock(); defer { sendLock.unlock() }
        if !w.d.withUnsafeBytes({ writeAll(cfd, $0) }) { Darwin.shutdown(cfd, SHUT_RDWR) }
    }

    func waitTracking(_ out: UnsafeMutableRawPointer, timeoutMs: Int) -> Int32 {
        let deadline = Date(timeIntervalSinceNow: Double(timeoutMs) / 1000)
        lock.lock(); defer { lock.unlock() }
        while connected && latestSeq <= handedOutSeq {
            if !lock.wait(until: deadline) { break }
        }
        guard let t = latest else { return -1 }
        t.withUnsafeBytes { out.copyMemory(from: $0.baseAddress!, byteCount: trackingSize) }
        if latestSeq > handedOutSeq { handedOutSeq = latestSeq; return 1 }
        return 0
    }

    func makeEncoder(_ w: Int, _ h: Int) -> VTCompressionSession? {
        let src: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var s: VTCompressionSession?
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_HEVC,
                                         encoderSpecification: spec as CFDictionary, imageBufferAttributes: src as CFDictionary,
                                         compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr,
              let enc = s else { return nil }
        lock.lock()
        let startBitrate = Int(Double(targetBitrate) * rateCorrection)
        appliedBitrate = startBitrate
        lock.unlock()
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: startBitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: hz,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 100_000,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_MaximizePowerEfficiency: false,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (k, v) in props { VTSessionSetProperty(enc, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(enc)
        return enc
    }

    /// pixels: BGRA, side by side (left eye | right eye). Returns 1 if queued, 0 if dropped, -1 if not connected.
    func submit(_ pixels: UnsafeRawPointer, _ w: Int, _ h: Int, _ rowBytes: Int, _ tracking: UnsafeRawPointer, _ flags: UInt32) -> Int32 {
        lock.lock()
        guard connected else { lock.unlock(); return -1 }
        if inFlight >= 2 { statDropped += 1; abrDropped += 1; lock.unlock(); return 0 }
        let newBitrate = effectiveBitrate() != appliedBitrate ? effectiveBitrate() : 0
        let key = forceKey
        forceKey = false
        inFlight += 1
        lock.unlock()

        if encoder == nil || encW != w || encH != h {
            if let e = encoder { VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(e) }
            encoder = makeEncoder(w, h)
            encW = w; encH = h
        }
        guard let enc = encoder, let pool = VTCompressionSessionGetPixelBufferPool(enc) else { finish(0, 0, 0); return 0 }
        if newBitrate > 0 {
            VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: newBitrate as CFNumber)
            lock.lock(); appliedBitrate = newBitrate; lock.unlock()
        }
        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        guard let pb = pbOut else { finish(0, 0, 0); return 0 }

        let t0 = nowNs()
        CVPixelBufferLockBaseAddress(pb, [])
        var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: pixels), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
        var yb = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(pb, 0), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
        var cb = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(pb, 1), height: vImagePixelCount(h / 2), width: vImagePixelCount(w / 2), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pb, 1))
        var perm: [UInt8] = [3, 2, 1, 0]  // BGRA in memory -> ARGB
        vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &yb, &cb, &convInfo, &perm, vImage_Flags(kvImageNoFlags))
        CVPixelBufferUnlockBaseAddress(pb, [])
        let t1 = nowNs()

        var header = Writer()
        let fid = frameId
        frameId += 1
        let trackingBytes = [UInt8](UnsafeRawBufferPointer(start: tracking, count: trackingSize))
        let seq = le64(trackingBytes, 0)
        lock.lock()
        let arrival = trackingArrival[Int(seq % 256)]
        lock.unlock()
        // tracking arrived -> image handed to us: waiting for the game, rendering, readback
        let tArr = arrival.0 == seq && arrival.1 > 0 && arrival.1 < t0 ? arrival.1 : t0
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(enc, imageBuffer: pb, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                                 duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [self] status, _, sb in
            let t2 = nowNs()
            guard status == noErr, let sb else { finish(0, 0, 0); return }
            let notSync = ((CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            let bits = annexB(sb, keyframe: !notSync)
            header.u64(fid)
            header.u64(le64(trackingBytes, 0))
            header.u32((notSync ? 0 : 1) | (flags & ~1))
            header.u32(UInt32((t0 - tArr) / 1000))       // macRenderUs: game wait + render + readback
            header.u32(UInt32((t2 - t1) / 1000))         // macEncodeUs
            header.u32(UInt32((nowNs() - tArr) / 1000))  // macTotalUs: tracking arrived -> sent
            header.d += trackingBytes[viewsOffset..<(viewsOffset + 88)]
            header.u32(UInt32(w)); header.u32(UInt32(h))
            header.d += bits
            send(.video, header.d)
            finish(bits.count, Double(t1 - t0) / 1e6, Double(t2 - t1) / 1e6, Double(t0 - tArr) / 1e6)
        }
        if st != noErr { finish(0, 0, 0); return 0 }
        return 1
    }

    func finish(_ size: Int, _ convert: Double, _ encode: Double, _ game: Double = 0) {
        lock.lock()
        inFlight -= 1
        if size > 0 { statFrames += 1; statBytes += size; statConvert += convert; statEncode += encode; statGame += game }
        let now = nowNs()
        if now - statStart >= 1_000_000_000 {
            let secs = Double(now - statStart) / 1e9, n = Double(max(statFrames, 1))
            let actual = Double(statBytes) * 8 / secs
            // the encoder doesn't hit its average exactly (far off at low frame rates): steer it towards the target
            if statFrames > 10 && actual > 0 && appliedBitrate > 0 {
                rateCorrection = min(1.5, max(0.3, rateCorrection * (Double(targetBitrate) / actual).squareRoot()))
            }
            let recent = now - lastDecrease < 3_000_000_000 ? " (lowered: \(lastReason))" : ""
            macStats = String(format: "mac: %.0f fps sent, %d dropped | %.0f Mbit/s, target %d of max %d%@ | game %.1f ms | convert %.1f ms | encode %.1f ms",
                              Double(statFrames) / secs, statDropped, actual / 1e6, targetBitrate / 1_000_000, maxBitrate / 1_000_000, recent as NSString,
                              statGame / n, statConvert / n, statEncode / n)
            statFrames = 0; statBytes = 0; statConvert = 0; statEncode = 0; statGame = 0; statDropped = 0; statStart = now
        }
        lock.broadcast()
        lock.unlock()
    }

    func haptic(_ hand: Int32, _ duration: Float, _ freq: Float, _ amp: Float) {
        var w = Writer()
        w.u32(UInt32(bitPattern: hand)); w.f32(duration); w.f32(freq); w.f32(amp)
        send(.haptic, w.d)
    }
}

// ------------------------------------------------------------------ C API
@_cdecl("macvr_start")
public func macvr_start(_ port: Int32, _ bitrateMbps: Int32) -> Int32 {
    if MacVRServer.shared != nil { return 1 }
    let s = MacVRServer(port: UInt16(port), bitrateMbps: Int(bitrateMbps))
    guard s.start() else { return 0 }
    MacVRServer.shared = s
    return 1
}

@_cdecl("macvr_set_wireless")
public func macvr_set_wireless(_ on: Int32) -> Int32 {
    guard let s = MacVRServer.shared else { return 0 }
    return s.setWireless(on != 0) ? 1 : 0
}

/// sends interleaved 48 kHz stereo 16 bit PCM to the headset (AUDIO message), dropped when none is connected
@_cdecl("macvr_audio")
public func macvr_audio(_ pcm: UnsafePointer<Int16>, _ frames: Int32) {
    guard let s = MacVRServer.shared, frames > 0 else { return }
    s.lock.lock(); let c = s.connected; s.lock.unlock()
    guard c else { return }
    var w = Writer()
    w.u32(48000); w.u32(2); w.u32(UInt32(frames))
    w.d += UnsafeRawBufferPointer(start: pcm, count: Int(frames) * 4)
    s.send(.audio, w.d)
}

/// out[0] = connected, out[1] = eye width, out[2] = eye height, out[3] = refresh rate * 100
@_cdecl("macvr_status")
public func macvr_status(_ out: UnsafeMutablePointer<Int32>) {
    guard let s = MacVRServer.shared else { out[0] = 0; return }
    s.lock.lock(); defer { s.lock.unlock() }
    out[0] = s.connected ? 1 : 0
    out[1] = Int32(s.eyeW); out[2] = Int32(s.eyeH); out[3] = Int32(s.hz * 100)
}

/// copies the newest Tracking message (272 bytes); 1 = new, 0 = no new one before the timeout (old copied), -1 = none
@_cdecl("macvr_wait_tracking")
public func macvr_wait_tracking(_ out: UnsafeMutableRawPointer, _ timeoutMs: Int32) -> Int32 {
    MacVRServer.shared?.waitTracking(out, timeoutMs: Int(timeoutMs)) ?? -1
}

@_cdecl("macvr_submit")
public func macvr_submit(_ pixels: UnsafeRawPointer, _ w: Int32, _ h: Int32, _ rowBytes: Int32, _ tracking: UnsafeRawPointer, _ flags: UInt32) -> Int32 {
    MacVRServer.shared?.submit(pixels, Int(w), Int(h), Int(rowBytes), tracking, flags) ?? -1
}

@_cdecl("macvr_haptic")
public func macvr_haptic(_ hand: Int32, _ duration: Float, _ freq: Float, _ amp: Float) {
    MacVRServer.shared?.haptic(hand, duration, freq, amp)
}

/// writes "mac stats\nquest stats" as UTF-8 into out (NUL terminated)
@_cdecl("macvr_stats")
public func macvr_stats(_ out: UnsafeMutablePointer<CChar>, _ len: Int32) {
    guard let s = MacVRServer.shared, len > 0 else { return }
    s.lock.lock(); let text = s.macStats + "\n" + s.questStats; s.lock.unlock()
    let bytes = Array(text.utf8.prefix(Int(len) - 1))
    for (i, b) in bytes.enumerated() { out[i] = CChar(bitPattern: b) }
    out[bytes.count] = 0
}
