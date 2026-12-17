// Re-encodes a recorded stream ([u32 len][Annex-B AU]...) at 72 fps with the streamer's encoder settings, for decoder
// tests at different bitrates. Usage: transcode in.bin out.bin mbit [frames] [capFactor]
//   capFactor > 0 also sets a per-frame size cap of capFactor x the average frame size (DataRateLimits)
import CoreMedia
import Foundation
import VideoToolbox

let a = CommandLine.arguments
let input = try! Data(contentsOf: URL(fileURLWithPath: a[1]), options: .alwaysMapped)
let bitrate = Int(a[3])! * 1_000_000
let maxFrames = a.count > 4 ? Int(a[4])! : Int.max
let capFactor = a.count > 5 ? Double(a[5])! : 0
let hz = 72.0

var aus = [Data]()
var off = 0
while off + 4 <= input.count && aus.count < maxFrames {
    let len = Int(input[off]) | Int(input[off + 1]) << 8 | Int(input[off + 2]) << 16 | Int(input[off + 3]) << 24
    off += 4
    guard off + len <= input.count else { break }
    aus.append(input.subdata(in: off..<(off + len)))
    off += len
}

// Annex-B NAL units of an access unit
func nals(_ d: Data) -> [Data] {
    var out = [Data](), starts = [(Int, Int)]()
    let b = [UInt8](d)
    var i = 0
    while i + 3 <= b.count { if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 { starts.append((i, i + 3)); i += 3 } else { i += 1 } }
    for (k, s) in starts.enumerated() {
        var end = k + 1 < starts.count ? starts[k + 1].0 : b.count
        while end > s.1 && b[end - 1] == 0 { end -= 1 }
        out.append(Data(b[s.1..<end]))
    }
    return out
}

// decoder from the first keyframe's parameter sets
let ps = nals(aus[0]).filter { (($0[0] >> 1) & 0x3f) >= 32 && (($0[0] >> 1) & 0x3f) <= 34 }
var fmt: CMVideoFormatDescription?
let pointers = ps.map { d -> UnsafeMutablePointer<UInt8> in let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count); d.copyBytes(to: p, count: d.count); return p }
let sizes = ps.map { $0.count }
pointers.map { UnsafePointer($0) }.withUnsafeBufferPointer { pp in
    _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ps.count, parameterSetPointers: pp.baseAddress!,
                                                            parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
}
let dims = CMVideoFormatDescriptionGetDimensions(fmt!)
let W = Int(dims.width), H = Int(dims.height)
var dec: VTDecompressionSession?
let dattrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:]]
VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt!, decoderSpecification: nil, imageBufferAttributes: dattrs as CFDictionary,
                             outputCallback: nil, decompressionSessionOut: &dec)

// encoder: same settings as MacVRCore.makeEncoder
var enc: VTCompressionSession?
VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: kCMVideoCodecType_HEVC,
                           encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
                           imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
var props: [CFString: Any] = [
    kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
    kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel, kVTCompressionPropertyKey_AverageBitRate: bitrate,
    kVTCompressionPropertyKey_ExpectedFrameRate: hz, kVTCompressionPropertyKey_MaxKeyFrameInterval: 100_000,
    kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true, kVTCompressionPropertyKey_MaximizePowerEfficiency: false,
]
if capFactor > 0 { props[kVTCompressionPropertyKey_DataRateLimits] = [Double(bitrate) / 8 / hz * capFactor, 1 / hz] as CFArray }
for (k, v) in props { let st = VTSessionSetProperty(enc!, key: k, value: v as CFTypeRef); if st != noErr { print("rejected \(k): \(st)") } }
VTCompressionSessionPrepareToEncodeFrames(enc!)

FileManager.default.createFile(atPath: a[2], contents: nil)
let outH = FileHandle(forWritingAtPath: a[2])!
var sizesOut = [Int]()
let sc: [UInt8] = [0, 0, 0, 1]
for (i, au) in aus.enumerated() {
    // decode (length-prefixed for VT)
    var avcc = Data()
    for n in nals(au) where !((n[0] >> 1) & 0x3f >= 32 && (n[0] >> 1) & 0x3f <= 34) { var l = UInt32(n.count).bigEndian; avcc.append(Data(bytes: &l, count: 4)); avcc.append(n) }
    var bb: CMBlockBuffer?
    let mem = UnsafeMutableRawPointer.allocate(byteCount: avcc.count, alignment: 16)
    avcc.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), count: avcc.count)
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: mem, blockLength: avcc.count, blockAllocator: kCFAllocatorMalloc, customBlockSource: nil,
                                       offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &bb)
    var sb: CMSampleBuffer?
    var sz = avcc.count
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                              sampleSizeEntryCount: 1, sampleSizeArray: &sz, sampleBufferOut: &sb)
    var image: CVImageBuffer?
    let sem = DispatchSemaphore(value: 0)
    VTDecompressionSessionDecodeFrame(dec!, sampleBuffer: sb!, flags: [], infoFlagsOut: nil) { _, _, img, _, _ in image = img; sem.signal() }
    sem.wait()
    guard let image else { print("decode failed at \(i)"); continue }
    // encode
    let props: CFDictionary? = i == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    VTCompressionSessionEncodeFrame(enc!, imageBuffer: image, presentationTimeStamp: CMTime(value: Int64(i), timescale: 72), duration: CMTime(value: 1, timescale: 72),
                                    frameProperties: props, infoFlagsOut: nil) { _, _, out in
        guard let out, let block = CMSampleBufferGetDataBuffer(out) else { sem.signal(); return }
        var annexB = Data()
        let attachments = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: false) as? [[CFString: Any]]
        let key = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if key, let f = CMSampleBufferGetFormatDescription(out) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for k in 0..<count {
                var p: UnsafePointer<UInt8>?; var n = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: k, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                annexB.append(contentsOf: sc); annexB.append(p!, count: n)
            }
        }
        var total = 0; var ptr: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr)
        var o = 0
        while o + 4 <= total {
            let raw = UnsafeRawPointer(ptr! + o)
            let n = Int(UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self)))
            annexB.append(contentsOf: sc); annexB.append(UnsafeRawPointer(ptr! + o + 4).assumingMemoryBound(to: UInt8.self), count: n)
            o += 4 + n
        }
        var l = UInt32(annexB.count).littleEndian
        outH.write(Data(bytes: &l, count: 4)); outH.write(annexB)
        sizesOut.append(annexB.count)
        sem.signal()
    }
    sem.wait()
}
let s = sizesOut.dropFirst().sorted()
print(String(format: "transcode: %d frames, %.0f Mbit/s at 72 fps, frame KB median %.0f p95 %.0f max %.0f", sizesOut.count,
             Double(sizesOut.reduce(0, +)) * 8 / (Double(sizesOut.count) / hz) / 1e6, Double(s[s.count / 2]) / 1024, Double(s[Int(Double(s.count) * 0.95)]) / 1024, Double(s.last!) / 1024))
