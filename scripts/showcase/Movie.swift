import Foundation
import AppKit
import ImageIO
@preconcurrency import AVFoundation

let fps = 30
let seconds = 96
let width = 1920, height = 1080
let rgb = CGColorSpace(name:CGColorSpace.sRGB)!
let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

func draw(_ g: CGContext,_ t: Double, poster: Bool = false) {
    g.saveGState()
    g.translateBy(x:0,y:CGFloat(g.height))
    g.scaleBy(x:CGFloat(g.width)/1600,y:-CGFloat(g.height)/900)
    // Match the dotted timpani accents, including the answering pair.
    let beat = (t / 0.4).truncatingRemainder(dividingBy:8)
    let attack = [0.0,1.5,3,4.5,6,7].last(where: { $0 <= beat + 0.00001 }) ?? 0
    let screen = Screen(g:g,t:t,hit:exp(-3.2*(beat-attack)))
    if poster { screen.poster(true) } else { screen.frame() }
    g.restoreGState()
}
func still(_ time:Double,_ w:Int,_ poster:Bool = false) -> CGImage {
    let ctx = CGContext(data:nil,width:w,height:w*9/16,bitsPerComponent:8,bytesPerRow:0,space:rgb,bitmapInfo:bitmap)!
    draw(ctx,time,poster:poster)
    return ctx.makeImage()!
}
func save(_ img:CGImage,_ url:URL) {
    let dst = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil)!
    CGImageDestinationAddImage(dst,img,nil)
    precondition(CGImageDestinationFinalize(dst))
}
func preview(_ dir:URL) {
    save(still(3,1600,true),dir.appendingPathComponent("aime-showcase.png"))
    let ctx = CGContext(data:nil,width:1600,height:1350,bitsPerComponent:8,bytesPerRow:0,space:rgb,bitmapInfo:bitmap)!
    for i in 0..<24 {
        let img = still(Double(i)*4+2.64,800)
        ctx.draw(img,in:CGRect(x:i%4*400,y:(5-i/4)*225,width:400,height:225))
    }
    save(ctx.makeImage()!,dir.appendingPathComponent("preview.png"))
}

func movie(_ dir:URL) async throws {
    let score = AVURLAsset(url:dir.appendingPathComponent("score.wav"))
    let duration = try await score.load(.duration)
    precondition(abs(duration.seconds-Double(seconds)) < 0.001)
    let music = try await score.loadTracks(withMediaType:.audio).first!
    let reader = try AVAssetReader(asset:score)
    let samples = AVAssetReaderTrackOutput(track:music,outputSettings:[
        AVFormatIDKey:kAudioFormatLinearPCM, AVLinearPCMBitDepthKey:16, AVLinearPCMIsFloatKey:false,
        AVLinearPCMIsBigEndianKey:false, AVLinearPCMIsNonInterleaved:false])
    let source = reader.outputProvider(for:samples)
    let output = dir.appendingPathComponent("aime-showcase.mp4")
    if FileManager.default.fileExists(atPath:output.path) { try FileManager.default.removeItem(at:output) }
    let writer = try AVAssetWriter(url:output,fileType:.mp4)
    writer.shouldOptimizeForNetworkUse = true
    let picture = AVAssetWriterInput(mediaType:.video,outputSettings:[
        AVVideoCodecKey:AVVideoCodecType.h264, AVVideoWidthKey:width, AVVideoHeightKey:height,
        AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:3_200_000,
            AVVideoProfileLevelKey:AVVideoProfileLevelH264HighAutoLevel, AVVideoExpectedSourceFrameRateKey:fps,
            AVVideoMaxKeyFrameIntervalKey:fps*2,AVVideoAllowFrameReorderingKey:false]])
    var attrs = CVPixelBufferCreationAttributes(pixelFormatType:.init(rawValue:kCVPixelFormatType_32BGRA),
                                                 size:.init(width:width,height:height))
    attrs.backing = .ioSurface
    let buffers = writer.inputPixelBufferReceiver(for:picture,pixelBufferAttributes:attrs)
    let audio = AVAssetWriterInput(mediaType:.audio,outputSettings:[AVFormatIDKey:kAudioFormatMPEG4AAC,
        AVSampleRateKey:48000,AVNumberOfChannelsKey:2,AVEncoderBitRateKey:224000])
    let soundtrack = writer.inputReceiver(for:audio)
    try reader.start()
    try writer.start()
    writer.startSession(atSourceTime:.zero)
    // Feed both tracks concurrently. Each receiver paces its producer.
    async let sound: Void = {
        while let sample = try await source.next() { try await soundtrack.append(sample) }
        soundtrack.finish()
    }()
    guard let pool = buffers.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
    let total = seconds*fps
    for index in 0..<total {
        let frame: CVReadOnlyPixelBuffer = try autoreleasepool {
            var frame = try pool.makeMutablePixelBuffer()
            frame.accessUnsafeMutableRawPlaneBytes { planes in
                let ctx = CGContext(data:planes[0].bytes.baseAddress,width:width,height:height,
                                    bitsPerComponent:8,bytesPerRow:planes[0].properties.bytesPerRow,
                                    space:rgb,bitmapInfo:bitmap)!
                draw(ctx,Double(index)/Double(fps))
            }
            return CVReadOnlyPixelBuffer(frame)
        }
        let pts = CMTime(value:Int64(index),timescale:Int32(fps))
        try await buffers.append(frame,with:pts)
        if (index+1) % (8*fps) == 0 { print("Video \(index+1) / \(total)"); fflush(stdout) }
    }
    buffers.finish()
    try await sound
    writer.endSession(atSourceTime:CMTime(value:Int64(seconds),timescale:1))
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}

@main enum Movie {
    static func main() async throws {
        let dir = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        preview(dir)
        if CommandLine.arguments.contains("--preview") { return }
        try await movie(dir)
    }
}
