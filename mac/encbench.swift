// Encoder benchmark: VideoToolbox latency per frame for codecs, rate control modes and one vs two (per eye) sessions.
// Usage: encbench [frame.png]   (a side-by-side frame; it is shifted every frame so there is motion to encode)
import AppKit
import CoreMedia
import Accelerate
import VideoToolbox

let W = 3360, H = 1760, N = 150
func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

// source: a real frame if given, else a pattern; K shifted NV12 copies to cycle through
func loadBGRA() -> [UInt8] {
    var px = [UInt8](repeating: 0, count: W * H * 4)
    if CommandLine.arguments.count > 1, let img = NSImage(contentsOfFile: CommandLine.arguments[1]),
       let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
    } else {
        for y in 0..<H { for x in 0..<W { let v = UInt8(truncatingIfNeeded: (x / 7) ^ (y / 5) &* 37); px[(y * W + x) * 4] = v; px[(y * W + x) * 4 + 1] = v &+ 50; px[(y * W + x) * 4 + 2] = v &+ 100 } }
    }
    return px
}
let base = loadBGRA()

func nv12(width w: Int, xOff: Int, shift: Int) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    let p = pb!
    var info = vImage_ARGBToYpCbCr()
    var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
    vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &info, kvImageARGB8888, kvImage420Yp8_CbCr8, 0)
    var src = [UInt8](repeating: 0, count: w * H * 4)
    for y in 0..<H { for x in 0..<w { let sx = min(W - 1, xOff + (x + shift) % w); for c in 0..<4 { src[(y * w + x) * 4 + c] = base[(y * W + sx) * 4 + c] } } }
    CVPixelBufferLockBaseAddress(p, [])
    src.withUnsafeMutableBytes { sp in
        var s = vImage_Buffer(data: sp.baseAddress, height: vImagePixelCount(H), width: vImagePixelCount(w), rowBytes: w * 4)
        var yb = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(p, 0), height: vImagePixelCount(H), width: vImagePixelCount(w), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(p, 0))
        var cb = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(p, 1), height: vImagePixelCount(H / 2), width: vImagePixelCount(w / 2), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(p, 1))
        var perm: [UInt8] = [3, 2, 1, 0]
        vImageConvert_ARGB8888To420Yp8_CbCr8(&s, &yb, &cb, &info, &perm, vImage_Flags(kvImageNoFlags))
    }
    CVPixelBufferUnlockBaseAddress(p, [])
    return p
}
let K = 8
let full = (0..<K).map { nv12(width: W, xOff: 0, shift: $0 * 6) }
let leftEye = (0..<K).map { nv12(width: W / 2, xOff: 0, shift: $0 * 6) }
let rightEye = (0..<K).map { nv12(width: W / 2, xOff: W / 2, shift: $0 * 6) }

func session(_ codec: CMVideoCodecType, _ w: Int, lowLatency: Bool, bitrate: Int) -> VTCompressionSession? {
    var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
    var s: VTCompressionSession?
    guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(H), codecType: codec, encoderSpecification: spec as CFDictionary,
                                     imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr,
          let enc = s else { return nil }
    let props: [CFString: Any] = [kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
                                  kVTCompressionPropertyKey_AverageBitRate: bitrate, kVTCompressionPropertyKey_ExpectedFrameRate: 72,
                                  kVTCompressionPropertyKey_MaxKeyFrameInterval: 100000,
                                  kVTCompressionPropertyKey_ProfileLevel: codec == kCMVideoCodecType_HEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
                                  kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true, kVTCompressionPropertyKey_MaximizePowerEfficiency: false]
    for (k, v) in props { VTSessionSetProperty(enc, key: k, value: v as CFTypeRef) }
    VTCompressionSessionPrepareToEncodeFrames(enc)
    return enc
}

// encodes N frames paced at 72 Hz like the real stream; latency = submit -> all parts done
func run(_ name: String, _ codec: CMVideoCodecType, split: Bool, lowLatency: Bool, bitrate: Int = 100_000_000) {
    let parts = split ? [leftEye, rightEye] : [full]
    let sessions = parts.compactMap { _ in session(codec, split ? W / 2 : W, lowLatency: lowLatency, bitrate: bitrate / parts.count) }
    guard sessions.count == parts.count else { print("\(name): create failed"); return }
    var lat = [Double](), bytes = 0
    let lock = NSLock()
    for i in 0..<N {
        let t = now(), g = DispatchGroup()
        for (si, enc) in sessions.enumerated() {
            g.enter()
            VTCompressionSessionEncodeFrame(enc, imageBuffer: parts[si][i % K], presentationTimeStamp: CMTime(value: Int64(i), timescale: 72),
                                            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, sb in
                lock.lock(); if let sb, i >= 10 { bytes += CMSampleBufferGetTotalSampleSize(sb) }; lock.unlock()
                g.leave()
            }
        }
        g.wait()
        if i >= 10 { lat.append(now() - t) }
        let left = 1000.0 / 72 - (now() - t)
        if left > 0 { usleep(useconds_t(left * 1000)) }
    }
    sessions.forEach { VTCompressionSessionInvalidate($0) }
    let l = lat.sorted()
    print(String(format: "%-30@ median %5.1f ms  p95 %5.1f ms  max %5.1f ms  | %.0f Mbit/s actual", name as NSString, l[l.count / 2], l[Int(Double(l.count) * 0.95)], l.last!,
                 Double(bytes) * 8 / (Double(N - 10) / 72) / 1e6))
}

run("HEVC (current)", kCMVideoCodecType_HEVC, split: false, lowLatency: false)
run("HEVC low-latency RC", kCMVideoCodecType_HEVC, split: false, lowLatency: true)
run("HEVC per-eye x2", kCMVideoCodecType_HEVC, split: true, lowLatency: false)
run("H.264", kCMVideoCodecType_H264, split: false, lowLatency: false)
run("H.264 low-latency RC", kCMVideoCodecType_H264, split: false, lowLatency: true)
run("H.264 per-eye x2", kCMVideoCodecType_H264, split: true, lowLatency: false)
run("H.264 per-eye x2 low-lat", kCMVideoCodecType_H264, split: true, lowLatency: true)
run("HEVC @50 Mbit", kCMVideoCodecType_HEVC, split: false, lowLatency: false, bitrate: 50_000_000)
run("H.264 @200 Mbit", kCMVideoCodecType_H264, split: false, lowLatency: false, bitrate: 200_000_000)
