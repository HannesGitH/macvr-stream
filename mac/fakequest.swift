// fakequest: stands in for the headset on the Mac, for testing the streaming side without a Quest.
// Sends HELLO + TRACKING (a slowly turning head), receives VIDEO, decodes it with VideoToolbox,
// prints stats and saves a few frames as PNG.  usage: fakequest [seconds] [outdir] [port]
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import VideoToolbox

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let seconds = args.count > 1 ? Double(args[1]) ?? 20 : 20
let outDir = args.count > 2 ? args[2] : "/tmp"
let port = UInt16(args.count > 3 ? Int(args[3]) ?? 9944 : 9944)
// optional: save the received video as [u32 length][Annex-B access unit]... for decoder tests
let dumpHandle: FileHandle? = {
    guard args.count > 4 else { return nil }
    FileManager.default.createFile(atPath: args[4], contents: nil)
    return FileHandle(forWritingAtPath: args[4])
}()
let eyeW: UInt32 = 1680, eyeH: UInt32 = 1760

func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
struct W { var d = [UInt8](); mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d += $0 } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d += $0 } }; mutating func f32(_ v: Float) { u32(v.bitPattern) } }
func le32(_ b: [UInt8], _ o: Int) -> UInt32 { b.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: UInt32.self)) } }
func le64(_ b: [UInt8], _ o: Int) -> UInt64 { b.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: UInt64.self)) } }

let fd = socket(AF_INET, SOCK_STREAM, 0)
var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = port.bigEndian; inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
var connected = false
for _ in 0..<600 {
    if withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 { connected = true; break }
    usleep(500_000)
}
guard connected else { print("fakequest: could not connect"); exit(1) }
var one: Int32 = 1
setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
let sendLock = NSLock()
func send(_ type: UInt32, _ p: [UInt8]) { var w = W(); w.u32(type); w.u32(UInt32(p.count)); w.d += p
    sendLock.lock(); _ = w.d.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }; sendLock.unlock() }
func readExact(_ n: Int) -> [UInt8]? { var b = [UInt8](repeating: 0, count: n); var o = 0
    while o < n { let r = b.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + o, n - o, 0) }; if r <= 0 { return nil }; o += r }; return b }

print("fakequest: connected")
var hello = W(); hello.u32(2); hello.u32(eyeW); hello.u32(eyeH); hello.f32(72); send(1, hello.d)

let statLock = NSLock()
var sentAt = [UInt64: UInt64]()
var frames = 0, bytes = 0, latSum = 0.0, keyframes = 0, decoded = 0, decodeErrors = 0, decodedTotal = 0
var lastW = 0, lastH = 0, lastFlags: UInt32 = 0

// tracking at 72 Hz, head turning 20 degrees/s around Y
Thread {
    var seq: UInt64 = 0
    let start = nowNs()
    while true {
        seq += 1
        let t = Float(Double(nowNs() - start) / 1e9)
        let yaw = t * 20 * .pi / 180
        let q = (x: Float(0), y: sin(yaw / 2), z: Float(0), w: cos(yaw / 2))
        var w = W(); w.u64(seq); w.u64(nowNs()); w.u64(nowNs() + 40_000_000)
        for e in 0..<2 {
            let off: Float = e == 0 ? -0.032 : 0.032
            w.f32(q.x); w.f32(q.y); w.f32(q.z); w.f32(q.w)
            w.f32(off * cos(yaw)); w.f32(1.6); w.f32(-off * sin(yaw))
            w.f32(e == 0 ? -0.95 : -0.8); w.f32(e == 0 ? 0.8 : 0.95); w.f32(0.85); w.f32(-0.95)
        }
        w.d += [UInt8](repeating: 0, count: 160)
        statLock.lock(); sentAt[seq] = nowNs(); statLock.unlock()
        send(2, w.d)
        usleep(13_888)
    }
}.start()

var decoder: VTDecompressionSession?
var formatDesc: CMVideoFormatDescription?
var saved = 0
let ciContext = CIContext()

func savePNG(_ pb: CVPixelBuffer, _ name: String) {
    let ci = CIImage(cvPixelBuffer: pb)
    guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
    let url = URL(fileURLWithPath: outDir + "/" + name) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, cg, nil); CGImageDestinationFinalize(dest)
    print("fakequest: saved \(outDir)/\(name)")
}

func nals(_ d: [UInt8]) -> [ArraySlice<UInt8>] {
    var out = [ArraySlice<UInt8>](); var i = 0; var starts = [Int]()
    while i + 3 <= d.count { if d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1 { starts.append(i + 3); i += 3 } else { i += 1 } }
    for (k, s) in starts.enumerated() { var e = k + 1 < starts.count ? starts[k + 1] - 3 : d.count; while e > s && d[e - 1] == 0 { e -= 1 }; out.append(d[s..<e]) }
    return out
}

func decode(_ bits: [UInt8], key: Bool, frameNo: Int) {
    let units = nals(bits)
    if key {
        let ps = units.filter { let t = ($0.first! >> 1) & 0x3f; return t >= 32 && t <= 34 }.map { Array($0) }
        var ptrs = [UnsafePointer<UInt8>](); var sizes = [Int]()
        let bufs = ps.map { UnsafeMutableBufferPointer<UInt8>.allocate(capacity: $0.count) }
        for (b, p) in zip(bufs, ps) { _ = b.initialize(from: p); ptrs.append(UnsafePointer(b.baseAddress!)); sizes.append(p.count) }
        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ps.count, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
        bufs.forEach { $0.deallocate() }
        if let fmt, formatDesc == nil || !CMFormatDescriptionEqual(fmt, otherFormatDescription: formatDesc) {
            formatDesc = fmt
            if let d = decoder { VTDecompressionSessionInvalidate(d) }
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
            VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
                                         outputCallback: nil, decompressionSessionOut: &decoder)
        }
    }
    guard let dec = decoder, let fmt = formatDesc else { return }
    var avcc = [UInt8]()
    for u in units { let t = (u.first! >> 1) & 0x3f; if t >= 32 && t <= 34 { continue }
        let n = UInt32(u.count).bigEndian; withUnsafeBytes(of: n) { avcc += $0 }; avcc += u }
    var bb: CMBlockBuffer?
    let mem = UnsafeMutableRawPointer.allocate(byteCount: avcc.count, alignment: 16)
    avcc.withUnsafeBytes { mem.copyMemory(from: $0.baseAddress!, byteCount: avcc.count) }
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: mem, blockLength: avcc.count, blockAllocator: kCFAllocatorMalloc, customBlockSource: nil,
                                       offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &bb)
    var sb: CMSampleBuffer?
    var size = avcc.count
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                              sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
    guard let sb else { return }
    VTDecompressionSessionDecodeFrame(dec, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
        statLock.lock()
        if status != noErr || image == nil { decodeErrors += 1; statLock.unlock(); return }
        decoded += 1
        decodedTotal += 1
        statLock.unlock()
        if let image, frameNo == 1 || frameNo == 72 || frameNo % 360 == 0 { savePNG(image, "fakequest_frame_\(frameNo).png") }
    }
}

// FEEDBACK like the Quest app, 10 times a second; FAKE_DECODE_MS pretends a slow decoder to exercise the adaptive bitrate
let fakeDecode = Float(ProcessInfo.processInfo.environment["FAKE_DECODE_MS"] ?? "") ?? 6
// FAKE_NET_MS reports a jittery Wi-Fi-like transfer time, FAKE_LINK_MBIT reads no faster than that link would carry
let fakeNet = Float(ProcessInfo.processInfo.environment["FAKE_NET_MS"] ?? "") ?? 0
let fakeLink = Double(ProcessInfo.processInfo.environment["FAKE_LINK_MBIT"] ?? "") ?? 0
var linkClock = Date()
Thread {
    var lastDecoded = 0
    while true {
        usleep(100_000)
        statLock.lock(); let d = decodedTotal; statLock.unlock()
        let net: Float = fakeNet > 0 ? fakeNet * Float.random(in: 0.6...1.4) * (Int.random(in: 0..<10) == 0 ? 2.5 : 1) : 1.5
        var w = W(); w.f32(fakeDecode); w.f32(net); w.u32(UInt32(d - lastDecoded)); w.u32(0)
        lastDecoded = d
        send(8, w.d)
    }
}.start()

// stats printer
Thread {
    while true {
        sleep(1)
        statLock.lock()
        let n = max(frames, 1)
        print(String(format: "fakequest: %d frames/s (%d key), %d decoded, %d decode errors | %.0f Mbit/s | tracking->video %.1f ms | %dx%d flags %d",
                     frames, keyframes, decoded, decodeErrors, Double(bytes) * 8 / 1e6, latSum / Double(n), lastW, lastH, lastFlags))
        frames = 0; bytes = 0; latSum = 0; keyframes = 0; decoded = 0
        statLock.unlock()
    }
}.start()

// audio (AUDIO messages): kept as raw 48 kHz stereo s16le, written at the end
var audioPCM = Data()
var audioMsgs = 0, audioPeak = 0

DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
    statLock.lock()
    print("fakequest: audio \(audioMsgs) messages, \(audioPCM.count / 4) frames (\(String(format: "%.1f", Double(audioPCM.count / 4) / 48000)) s), peak \(audioPeak)")
    try? audioPCM.write(to: URL(fileURLWithPath: outDir + "/fakequest_audio.raw"))
    statLock.unlock()
    print("fakequest: done"); exit(0)
}

var frameNo = 0
send(4, [])
while let h = readExact(8) {
    let type = le32(h, 0), len = Int(le32(h, 4))
    guard let p = readExact(len) else { break }
    if fakeLink > 0 {
        linkClock = max(linkClock, Date(timeIntervalSinceNow: -0.03)).addingTimeInterval(Double(len + 8) * 8 / (fakeLink * 1e6))
        let wait = linkClock.timeIntervalSinceNow
        if wait > 0 { usleep(UInt32(wait * 1e6)) }
    }
    if type == 7 && len >= 12 {
        let frames = Int(le32(p, 8))
        statLock.lock()
        audioMsgs += 1
        audioPCM.append(contentsOf: p[12..<min(len, 12 + frames * 4)])
        var i = 12
        while i + 1 < min(len, 12 + frames * 4) { audioPeak = max(audioPeak, abs(Int(Int16(bitPattern: UInt16(p[i]) | UInt16(p[i + 1]) << 8)))); i += 2 }
        statLock.unlock()
    }
    if type == 3 && len > 128 {
        frameNo += 1
        let seq = le64(p, 8), flags = le32(p, 16)
        let w = Int(le32(p, 120)), hh = Int(le32(p, 124))
        statLock.lock()
        frames += 1; bytes += len
        if flags & 1 != 0 { keyframes += 1 }
        if let s = sentAt[seq] { latSum += Double(nowNs() - s) / 1e6 }
        lastW = w; lastH = hh; lastFlags = flags
        statLock.unlock()
        if let dh = dumpHandle {
            var n = UInt32(len - 128).littleEndian
            dh.write(Data(bytes: &n, count: 4))
            dh.write(Data(p[128...]))
        }
        decode(Array(p[128...]), key: flags & 1 != 0, frameNo: frameNo)
    }
}
print("fakequest: disconnected")
