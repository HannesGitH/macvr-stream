// Exercises libmacvr like the game does, without Minecraft: decodes a few frames of a recorded stream to BGRA and submits
// them at the pace of the incoming tracking. Usage: abrtest libmacvr.dylib stream.bin port seconds
import CoreMedia
import Foundation
import VideoToolbox

let a = CommandLine.arguments
let lib = dlopen(a[1], RTLD_NOW)!
typealias StartF = @convention(c) (Int32, Int32) -> Int32
typealias WaitF = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
typealias SubmitF = @convention(c) (UnsafeRawPointer, Int32, Int32, Int32, UnsafeRawPointer, Int32) -> Int32
typealias StatsF = @convention(c) (UnsafeMutablePointer<CChar>, Int32) -> Void
let start = unsafeBitCast(dlsym(lib, "macvr_start"), to: StartF.self)
let wait = unsafeBitCast(dlsym(lib, "macvr_wait_tracking"), to: WaitF.self)
let submit = unsafeBitCast(dlsym(lib, "macvr_submit"), to: SubmitF.self)
let stats = unsafeBitCast(dlsym(lib, "macvr_stats"), to: StatsF.self)

// decode the first frames of the recording to BGRA
let input = try! Data(contentsOf: URL(fileURLWithPath: a[2]), options: .alwaysMapped)
func nals(_ b: [UInt8]) -> [[UInt8]] {
    var s = [(Int, Int)](); var i = 0
    while i + 3 <= b.count { if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 { s.append((i, i + 3)); i += 3 } else { i += 1 } }
    return s.enumerated().map { k, x in var e = k + 1 < s.count ? s[k + 1].0 : b.count; while e > x.1 && b[e - 1] == 0 { e -= 1 }; return Array(b[x.1..<e]) }
}
var frames = [CVPixelBuffer]()
var off = 0
var fmt: CMVideoFormatDescription?
var dec: VTDecompressionSession?
while frames.count < 30 && off + 4 <= input.count {
    let len = Int(input[off]) | Int(input[off + 1]) << 8 | Int(input[off + 2]) << 16 | Int(input[off + 3]) << 24
    let au = [UInt8](input[(off + 4)..<(off + 4 + len)]); off += 4 + len
    let ns = nals(au)
    if fmt == nil {
        let ps = ns.filter { (($0[0] >> 1) & 0x3f) >= 32 && (($0[0] >> 1) & 0x3f) <= 34 }
        let ptrs = ps.map { p -> UnsafePointer<UInt8> in let m = UnsafeMutablePointer<UInt8>.allocate(capacity: p.count); m.initialize(from: p, count: p.count); return UnsafePointer(m) }
        ptrs.withUnsafeBufferPointer { _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ps.count, parameterSetPointers: $0.baseAddress!,
                                                                                               parameterSetSizes: ps.map { $0.count }, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt) }
        VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt!, decoderSpecification: nil,
                                     imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary, outputCallback: nil, decompressionSessionOut: &dec)
    }
    var avcc = [UInt8]()
    for n in ns where !((n[0] >> 1) & 0x3f >= 32 && (n[0] >> 1) & 0x3f <= 34) { let l = UInt32(n.count); avcc += [UInt8(l >> 24), UInt8(l >> 16 & 255), UInt8(l >> 8 & 255), UInt8(l & 255)] + n }
    let mem = UnsafeMutableRawPointer.allocate(byteCount: avcc.count, alignment: 16); mem.copyMemory(from: avcc, byteCount: avcc.count)
    var bb: CMBlockBuffer?; CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: mem, blockLength: avcc.count, blockAllocator: kCFAllocatorMalloc, customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &bb)
    var sb: CMSampleBuffer?; var sz = avcc.count
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sz, sampleBufferOut: &sb)
    let sem = DispatchSemaphore(value: 0)
    VTDecompressionSessionDecodeFrame(dec!, sampleBuffer: sb!, flags: [], infoFlagsOut: nil) { _, _, img, _, _ in if let img { frames.append(img) }; sem.signal() }
    sem.wait()
}
print("abrtest: \(frames.count) frames ready")
for f in frames { CVPixelBufferLockBaseAddress(f, .readOnly) }

guard start(Int32(a[3])!, 150) == 1 else { print("start failed"); exit(1) }
let tracking = UnsafeMutableRawPointer.allocate(byteCount: 272, alignment: 8)
let end = Date().addingTimeInterval(Double(a[4])!)
var i = 0, lastPrint = Date()
let buf = UnsafeMutablePointer<CChar>.allocate(capacity: 1024)
while Date() < end {
    if wait(tracking, 25) < 0 { usleep(10_000); continue }
    let f = frames[i % frames.count]; i += 1
    _ = submit(CVPixelBufferGetBaseAddress(f)!, Int32(CVPixelBufferGetWidth(f)), Int32(CVPixelBufferGetHeight(f)), Int32(CVPixelBufferGetBytesPerRow(f)), tracking, 0)
    if Date().timeIntervalSince(lastPrint) > 2 {
        lastPrint = Date()
        stats(buf, 1024)
        print(String(cString: buf).replacingOccurrences(of: "\n", with: " || "))
    }
}
