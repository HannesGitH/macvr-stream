// Encoder benchmark: how long VideoToolbox HEVC takes per frame for different setups.
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import Accelerate

let W = 3360, H = 1760, N = 120
func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

func makeBuffer(_ fmt: OSType) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, W, H, fmt, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    let p = pb!
    CVPixelBufferLockBaseAddress(p, [])
    // noisy-ish content so the encoder has work to do
    for plane in 0..<max(1, CVPixelBufferGetPlaneCount(p)) {
        let isPlanar = CVPixelBufferIsPlanar(p)
        let base = (isPlanar ? CVPixelBufferGetBaseAddressOfPlane(p, plane) : CVPixelBufferGetBaseAddress(p))!.assumingMemoryBound(to: UInt8.self)
        let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(p, plane) : CVPixelBufferGetBytesPerRow(p)
        let h = isPlanar ? CVPixelBufferGetHeightOfPlane(p, plane) : H
        for y in 0..<h { for x in 0..<bpr { base[y * bpr + x] = UInt8(truncatingIfNeeded: (x / 7) ^ (y / 5) &* 37) } }
    }
    CVPixelBufferUnlockBaseAddress(p, [])
    return p
}

func run(_ name: String, fmt: OSType, lowLatency: Bool, speed: Bool) {
    var s: VTCompressionSession?
    var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
    guard VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: kCMVideoCodecType_HEVC,
                                     encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                     outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr, let enc = s
    else { print("\(name): create failed"); return }
    var props: [CFString: Any] = [kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
                                  kVTCompressionPropertyKey_AverageBitRate: 100_000_000, kVTCompressionPropertyKey_ExpectedFrameRate: 90,
                                  kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel]
    if speed { props[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality] = true; props[kVTCompressionPropertyKey_MaximizePowerEfficiency] = false }
    var rejected = [String]()
    for (k, v) in props where VTSessionSetProperty(enc, key: k, value: v as CFTypeRef) != noErr { rejected.append(k as String) }
    VTCompressionSessionPrepareToEncodeFrames(enc)
    let pb = makeBuffer(fmt)
    var lat = [Double]()
    let sem = DispatchSemaphore(value: 0)
    let t0 = now()
    for i in 0..<N {
        let ts = now()
        VTCompressionSessionEncodeFrame(enc, imageBuffer: pb, presentationTimeStamp: CMTime(value: Int64(i), timescale: 90), duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { _, _, _ in lat.append(now() - ts); sem.signal() }
        sem.wait()
    }
    let total = now() - t0
    VTCompressionSessionInvalidate(enc)
    let l = lat.dropFirst(10).sorted()
    print(String(format: "%-34@ median %5.1f ms  p95 %5.1f ms  (%.0f fps sequential)%@", name as NSString, l[l.count / 2], l[Int(Double(l.count) * 0.95)],
                 Double(N) / total * 1000, rejected.isEmpty ? "" : "  rejected: \(rejected.joined(separator: ","))" as NSString))
}

run("BGRA, low-latency", fmt: kCVPixelFormatType_32BGRA, lowLatency: true, speed: false)
run("BGRA, normal", fmt: kCVPixelFormatType_32BGRA, lowLatency: false, speed: false)
run("BGRA, normal+speed", fmt: kCVPixelFormatType_32BGRA, lowLatency: false, speed: true)
run("NV12, low-latency", fmt: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, lowLatency: true, speed: false)
run("NV12, normal", fmt: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, lowLatency: false, speed: false)
run("NV12, normal+speed", fmt: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, lowLatency: false, speed: true)

// cost of converting BGRA -> NV12 on the CPU with vImage, for comparison
do {
    let src = makeBuffer(kCVPixelFormatType_32BGRA), dst = makeBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    var info = vImage_ARGBToYpCbCr()
    var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
    vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &info, kvImageARGB8888, kvImage420Yp8_CbCr8, 0)
    CVPixelBufferLockBaseAddress(src, []); CVPixelBufferLockBaseAddress(dst, [])
    var s = vImage_Buffer(data: CVPixelBufferGetBaseAddress(src), height: vImagePixelCount(H), width: vImagePixelCount(W), rowBytes: CVPixelBufferGetBytesPerRow(src))
    var y = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(dst, 0), height: vImagePixelCount(H), width: vImagePixelCount(W), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(dst, 0))
    var c = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(dst, 1), height: vImagePixelCount(H / 2), width: vImagePixelCount(W / 2), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(dst, 1))
    var perm: [UInt8] = [3, 2, 1, 0]  // BGRA in memory -> ARGB
    var ts = [Double]()
    for _ in 0..<30 { let t = now(); vImageConvert_ARGB8888To420Yp8_CbCr8(&s, &y, &c, &info, &perm, vImage_Flags(kvImageNoFlags)); ts.append(now() - t) }
    print(String(format: "vImage BGRA->NV12 conversion: median %.1f ms", ts.sorted()[15]))
}
