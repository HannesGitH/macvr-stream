// MacVR streamer: renders a stereo test scene for the pose the Quest sends, encodes it with
// VideoToolbox HEVC and streams it back. Protocol: ../protocol/protocol.h
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Darwin
import Foundation
import VideoToolbox
import simd

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

// ------------------------------------------------------------------ options
var port: UInt16 = 9944
var listenAddr = "127.0.0.1"
var bitrateMbps = 100
do {
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--port": port = UInt16(it.next() ?? "") ?? port
        case "--listen": listenAddr = it.next() ?? listenAddr
        case "--bitrate": bitrateMbps = Int(it.next() ?? "") ?? bitrateMbps
        default:
            print("usage: streamer [--port 9944] [--listen 127.0.0.1|0.0.0.0] [--bitrate 100]")
            exit(1)
        }
    }
}

// ------------------------------------------------------------------ protocol
enum Msg: UInt32 { case hello = 1, tracking, video, idrRequest, stats }

func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

struct ByteReader {
    let d: [UInt8]
    var o = 0
    init(_ d: [UInt8]) { self.d = d }
    mutating func u32() -> UInt32 { let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }; o += 4; return UInt32(littleEndian: v) }
    mutating func u64() -> UInt64 { let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }; o += 8; return UInt64(littleEndian: v) }
    mutating func i64() -> Int64 { Int64(bitPattern: u64()) }
    mutating func f32() -> Float { Float(bitPattern: u32()) }
    mutating func pose() -> (simd_quatf, SIMD3<Float>) {
        let x = f32(), y = f32(), z = f32(), w = f32()
        let p = SIMD3<Float>(f32(), f32(), f32())
        return (simd_quatf(ix: x, iy: y, iz: z, r: w), p)
    }
}

struct ByteWriter {
    var d = [UInt8]()
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d += $0 } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d += $0 } }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func view(_ v: View) {
        f32(v.q.imag.x); f32(v.q.imag.y); f32(v.q.imag.z); f32(v.q.real)
        f32(v.p.x); f32(v.p.y); f32(v.p.z)
        f32(v.fov.x); f32(v.fov.y); f32(v.fov.z); f32(v.fov.w)
    }
}

struct View { var q: simd_quatf; var p: SIMD3<Float>; var fov: SIMD4<Float> }  // fov: left, right, up, down
struct Controller {
    var flags: UInt32 = 0
    var aimQ = simd_quatf(), aimP = SIMD3<Float>(), gripQ = simd_quatf(), gripP = SIMD3<Float>()
    var buttons: UInt32 = 0
    var trigger: Float = 0, squeeze: Float = 0, thumb = SIMD2<Float>()
}
struct Tracking { var seq: UInt64; var views: [View]; var controllers: [Controller]; var recvNs: UInt64 }

func parseTracking(_ p: [UInt8]) -> Tracking {
    var r = ByteReader(p)
    let seq = r.u64(); _ = r.i64(); _ = r.i64()
    var views = [View]()
    for _ in 0..<2 {
        let (q, pos) = r.pose()
        views.append(View(q: q, p: pos, fov: SIMD4(r.f32(), r.f32(), r.f32(), r.f32())))
    }
    var cs = [Controller]()
    for _ in 0..<2 {
        var c = Controller()
        c.flags = r.u32()
        (c.aimQ, c.aimP) = r.pose()
        (c.gripQ, c.gripP) = r.pose()
        c.buttons = r.u32()
        c.trigger = r.f32(); c.squeeze = r.f32(); c.thumb = SIMD2(r.f32(), r.f32())
        cs.append(c)
    }
    return Tracking(seq: seq, views: views, controllers: cs, recvNs: nowNs())
}

// ------------------------------------------------------------------ sockets
func writeAll(_ fd: Int32, _ b: UnsafeRawBufferPointer) -> Bool {
    var off = 0
    while off < b.count {
        let n = Darwin.send(fd, b.baseAddress! + off, b.count - off, 0)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        off += n
    }
    return true
}

func readExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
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

// ------------------------------------------------------------------ test scene
struct Seg { var a: SIMD3<Float>; var b: SIMD3<Float> }

func cube(_ c: SIMD3<Float>, _ s: Float) -> [Seg] {
    let h = s / 2
    let v = (0..<8).map { i in c + SIMD3<Float>(i & 1 == 0 ? -h : h, i & 2 == 0 ? -h : h, i & 4 == 0 ? -h : h) }
    let e = [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]
    return e.map { Seg(a: v[$0.0], b: v[$0.1]) }
}

let sceneGroups: [(CGColor, CGFloat, [Seg])] = {
    var grid = [Seg](), axes = [Seg]()
    for i in -8...8 {
        let x = Float(i) * 0.5
        let segs = [Seg(a: SIMD3(x, 0, -4), b: SIMD3(x, 0, 4)), Seg(a: SIMD3(-4, 0, x), b: SIMD3(4, 0, x))]
        if i == 0 { axes += segs } else { grid += segs }
    }
    var posts = [Seg]()
    for x: Float in [-4, 4] { for z: Float in [-4, 4] { posts.append(Seg(a: SIMD3(x, 0, z), b: SIMD3(x, 2.5, z))) } }
    return [
        (CGColor(srgbRed: 0.35, green: 0.38, blue: 0.45, alpha: 1), 2, grid),
        (CGColor(srgbRed: 0.9, green: 0.3, blue: 0.3, alpha: 1), 3, axes),
        (CGColor(srgbRed: 0.6, green: 0.6, blue: 0.7, alpha: 1), 3, posts),
        (CGColor(srgbRed: 0.3, green: 0.9, blue: 0.4, alpha: 1), 3, cube(SIMD3(0, 0.25, -1.5), 0.5)),
        (CGColor(srgbRed: 1.0, green: 0.6, blue: 0.2, alpha: 1), 3, cube(SIMD3(1.5, 0.5, -1.5), 1.0)),
        (CGColor(srgbRed: 0.9, green: 0.3, blue: 0.9, alpha: 1), 3, cube(SIMD3(-1.2, 1.5, -2.0), 0.3)),
        (CGColor(srgbRed: 0.3, green: 0.7, blue: 1.0, alpha: 1), 3, cube(SIMD3(0, 1.0, 3.0), 2.0)),
    ]
}()

struct Camera {
    let inv: simd_quatf, pos: SIMD3<Float>, tl: Float, tr: Float, tu: Float, td: Float, w: Float, h: Float
    init(_ v: View, _ w: Int, _ h: Int) {
        inv = v.q.inverse; pos = v.p
        tl = tan(v.fov.x); tr = tan(v.fov.y); tu = tan(v.fov.z); td = tan(v.fov.w)
        self.w = Float(w); self.h = Float(h)
    }
    func toView(_ p: SIMD3<Float>) -> SIMD3<Float> { inv.act(p - pos) }
    func screen(_ v: SIMD3<Float>) -> CGPoint {
        let x = v.x / -v.z, y = v.y / -v.z
        return CGPoint(x: CGFloat((x - tl) / (tr - tl) * w), y: CGFloat((tu - y) / (tu - td) * h))
    }
    func add(_ path: CGMutablePath, _ a: SIMD3<Float>, _ b: SIMD3<Float>) {
        var va = toView(a), vb = toView(b)
        let near: Float = -0.05
        if va.z > near && vb.z > near { return }
        if va.z > near { va += (vb - va) * ((near - va.z) / (vb.z - va.z)) }
        else if vb.z > near { vb += (va - vb) * ((near - vb.z) / (va.z - vb.z)) }
        path.move(to: screen(va))
        path.addLine(to: screen(vb))
    }
}

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let hudFont = CTFontCreateWithName("Menlo" as CFString, 22, nil)

func drawText(_ ctx: CGContext, _ s: String, at p: CGPoint, color: CGColor) {
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): hudFont,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    ctx.textPosition = p
    CTLineDraw(line, ctx)
}

func drawFrame(_ pb: CVPixelBuffer, _ t: Tracking, eyeW: Int, eyeH: Int, hud: [String]) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb)
    guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: W, height: H, bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: srgb,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return }
    ctx.translateBy(x: 0, y: CGFloat(H))
    ctx.scaleBy(x: 1, y: -1)  // y down from here on
    ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    ctx.setLineCap(.round)

    // head-locked HUD anchor, 1.5 m in front of the head
    let v0 = t.views[0], head = (t.views[0].p + t.views[1].p) / 2
    let fwd = v0.q.act(SIMD3(0, 0, -1)), up = v0.q.act(SIMD3(0, 1, 0)), right = v0.q.act(SIMD3(1, 0, 0))
    let anchor = head + fwd * 1.5 - up * 0.15 - right * 0.45

    for eye in 0..<2 {
        ctx.saveGState()
        let ox = CGFloat(eye * eyeW)
        ctx.clip(to: CGRect(x: ox, y: 0, width: CGFloat(eyeW), height: CGFloat(eyeH)))
        ctx.translateBy(x: ox, y: 0)
        let cam = Camera(t.views[eye], eyeW, eyeH)
        for (color, width, segs) in sceneGroups {
            let path = CGMutablePath()
            for s in segs { cam.add(path, s.a, s.b) }
            ctx.addPath(path)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.strokePath()
        }
        for (i, c) in t.controllers.enumerated() where c.flags & 1 != 0 {
            let path = CGMutablePath()
            cam.add(path, c.aimP, c.aimP + c.aimQ.act(SIMD3(0, 0, -2)))
            for s in cube(c.aimP, 0.05) { cam.add(path, s.a, s.b) }
            ctx.addPath(path)
            let lit = c.trigger > 0.5 || c.buttons != 0
            ctx.setStrokeColor(i == 0 ? CGColor(srgbRed: 0.2, green: 1, blue: 1, alpha: 1) : CGColor(srgbRed: 1, green: 1, blue: 0.2, alpha: 1))
            ctx.setLineWidth(lit ? 6 : 2)
            ctx.strokePath()
        }
        let av = cam.toView(anchor)
        if av.z < -0.1 {
            let p = cam.screen(av)
            let lines = ["MacVR test scene - \(eye == 0 ? "LEFT" : "RIGHT") eye"] + hud
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.7))
            ctx.fill(CGRect(x: p.x - 10, y: p.y - 26, width: 980, height: CGFloat(lines.count) * 28 + 14))
            for (i, l) in lines.enumerated() {
                drawText(ctx, l, at: CGPoint(x: p.x, y: p.y + CGFloat(i) * 28), color: CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
            }
        }
        ctx.restoreGState()
    }
}

// ------------------------------------------------------------------ encoder
func makeEncoder(width: Int, height: Int, hz: Float) -> VTCompressionSession? {
    let src: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
    ]
    var s: VTCompressionSession?
    for lowLatency in [true, false] {
        var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: src as CFDictionary,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if st == noErr, s != nil { print("encoder: HEVC \(width)x\(height), low-latency rate control \(lowLatency ? "on" : "off")"); break }
        print("encoder: create failed (\(st)) with low-latency=\(lowLatency)")
    }
    guard let enc = s else { return nil }
    let props: [CFString: Any] = [
        kVTCompressionPropertyKey_RealTime: true,
        kVTCompressionPropertyKey_AllowFrameReordering: false,
        kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
        kVTCompressionPropertyKey_AverageBitRate: bitrateMbps * 1_000_000,
        kVTCompressionPropertyKey_ExpectedFrameRate: hz,
        kVTCompressionPropertyKey_MaxKeyFrameInterval: 100_000,
        kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
        kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
        kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
        kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ]
    for (k, v) in props {
        let st = VTSessionSetProperty(enc, key: k, value: v as CFTypeRef)
        if st != noErr { print("encoder: property \(k) not accepted (\(st))") }
    }
    VTCompressionSessionPrepareToEncodeFrames(enc)
    return enc
}

func annexB(_ sb: CMSampleBuffer, keyframe: Bool) -> [UInt8] {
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

// ------------------------------------------------------------------ client session
final class Client {
    let fd: Int32
    let sendLock = NSLock()
    let cond = NSCondition()
    var alive = true, hello = false
    var eyeW = 0, eyeH = 0, hz: Float = 72
    var latest: Tracking?
    var lastSeq: UInt64 = 0
    var forceKey = true
    var inFlight = 0
    var encoder: VTCompressionSession?
    var frameId = UInt64(Date().timeIntervalSince1970 * 1000) * 100  // keeps increasing across sessions
    var questStats = "waiting for headset stats"
    // Mac-side stats, guarded by cond
    var frames = 0, bytes = 0, renderMs = 0.0, encodeMs = 0.0, statsStart = nowNs()
    var macLine = ""

    init(fd: Int32) { self.fd = fd }

    func shutdownSocket() { Darwin.shutdown(fd, SHUT_RDWR) }

    func send(_ type: Msg, _ payload: [UInt8]) -> Bool {
        var w = ByteWriter()
        w.u32(type.rawValue)
        w.u32(UInt32(payload.count))
        w.d += payload
        sendLock.lock(); defer { sendLock.unlock() }
        return w.d.withUnsafeBytes { writeAll(fd, $0) }
    }

    func run() {
        Thread { self.readLoop() }.start()
        renderLoop()
        if let enc = encoder {
            VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(enc)
        }
        close(fd)
        print("client disconnected")
    }

    func readLoop() {
        while true {
            guard let h = readExact(fd, 8) else { break }
            var r = ByteReader(h)
            let type = r.u32(), len = Int(r.u32())
            guard len < 64 << 20, let p = readExact(fd, len) else { break }
            switch Msg(rawValue: type) {
            case .hello:
                var hr = ByteReader(p)
                let version = hr.u32(), w = Int(hr.u32()), hh = Int(hr.u32()), hz = hr.f32()
                print("headset: protocol v\(version), \(w)x\(hh) per eye, \(hz) Hz")
                cond.lock(); eyeW = w; eyeH = hh; self.hz = hz; hello = true; cond.broadcast(); cond.unlock()
            case .tracking:
                let t = parseTracking(p)
                cond.lock(); latest = t; cond.broadcast(); cond.unlock()
            case .idrRequest:
                cond.lock(); forceKey = true; cond.unlock()
            case .stats:
                let s = String(decoding: p, as: UTF8.self)
                print(s)
                cond.lock(); questStats = s; cond.unlock()
            default:
                break
            }
        }
        cond.lock(); alive = false; cond.broadcast(); cond.unlock()
    }

    func renderLoop() {
        while true {
            cond.lock()
            while alive && (!hello || latest == nil || latest!.seq <= lastSeq || inFlight >= 2) { cond.wait() }
            if !alive { cond.unlock(); return }
            let t = latest!
            lastSeq = t.seq
            let key = forceKey
            forceKey = false
            inFlight += 1
            let (w, h) = (eyeW, eyeH)
            let hud = [macLine] + questStats.components(separatedBy: " | ")
            cond.unlock()

            if encoder == nil {
                encoder = makeEncoder(width: w * 2, height: h, hz: hz)
                if encoder == nil { print("could not create an HEVC encoder"); shutdownSocket(); return }
            }
            encode(t, keyframe: key, eyeW: w, eyeH: h, hud: hud)
        }
    }

    func encode(_ t: Tracking, keyframe: Bool, eyeW: Int, eyeH: Int, hud: [String]) {
        guard let enc = encoder, let pool = VTCompressionSessionGetPixelBufferPool(enc) else { finishFrame(0, 0, 0); return }
        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        guard let pb = pbOut else { finishFrame(0, 0, 0); return }
        let t0 = nowNs()
        let fid = frameId
        frameId += 1
        drawFrame(pb, t, eyeW: eyeW, eyeH: eyeH, hud: ["frame \(fid)  seq \(t.seq)"] + hud)
        let t1 = nowNs()
        let props: CFDictionary? = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(enc, imageBuffer: pb, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                                 duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [self] status, _, sb in
            let t2 = nowNs()
            guard status == noErr, let sb else { print("encode error \(status)"); finishFrame(0, 0, 0); return }
            let notSync = ((CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            let bits = annexB(sb, keyframe: !notSync)
            var w = ByteWriter()
            w.u64(fid)
            w.u64(t.seq)
            w.u32(notSync ? 0 : 1)
            w.u32(UInt32((t1 - t0) / 1000))
            w.u32(UInt32((t2 - t1) / 1000))
            w.u32(UInt32((nowNs() - t.recvNs) / 1000))
            for v in t.views { w.view(v) }
            w.u32(UInt32(eyeW * 2)); w.u32(UInt32(eyeH))
            w.d += bits
            if !send(.video, w.d) { shutdownSocket() }
            finishFrame(bits.count, Double(t1 - t0) / 1e6, Double(t2 - t1) / 1e6)
        }
        if st != noErr { print("VTCompressionSessionEncodeFrame failed: \(st)"); finishFrame(0, 0, 0) }
    }

    func finishFrame(_ size: Int, _ render: Double, _ encode: Double) {
        cond.lock()
        inFlight -= 1
        if size > 0 { frames += 1; bytes += size; renderMs += render; encodeMs += encode }
        let now = nowNs()
        if now - statsStart >= 1_000_000_000 {
            let secs = Double(now - statsStart) / 1e9, n = Double(max(frames, 1))
            macLine = String(format: "mac: %.0f fps | %.0f Mbit/s | render %.1f ms | encode %.1f ms",
                             Double(frames) / secs, Double(bytes) * 8 / 1e6 / secs, renderMs / n, encodeMs / n)
            print(macLine)
            frames = 0; bytes = 0; renderMs = 0; encodeMs = 0; statsStart = now
        }
        cond.broadcast()
        cond.unlock()
    }
}

// ------------------------------------------------------------------ server
let lfd = socket(AF_INET, SOCK_STREAM, 0)
var yes: Int32 = 1
setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
var addr = sockaddr_in()
addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = port.bigEndian
inet_pton(AF_INET, listenAddr, &addr.sin_addr)
let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
guard bound == 0, listen(lfd, 4) == 0 else { print("cannot listen on \(listenAddr):\(port): \(String(cString: strerror(errno)))"); exit(1) }
print("streamer listening on \(listenAddr):\(port), \(bitrateMbps) Mbit/s")

var current: Client?
while true {
    let cfd = accept(lfd, nil, nil)
    if cfd < 0 { continue }
    var one: Int32 = 1, sndbuf: Int32 = 4 << 20
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout<Int32>.size))
    print("client connected")
    current?.shutdownSocket()
    let c = Client(fd: cfd)
    current = c
    Thread { c.run() }.start()
}
