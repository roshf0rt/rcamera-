import AVFoundation
import CoreImage
import ImageIO
import LumaCore

/// Confined to Camera.frames. Retain at most one camera buffer, never a video file.
final class OpticalCapture {
    private let queue: DispatchQueue
    init(queue: DispatchQueue) {self.queue = queue}
    private var detector = LightPulse()
    private var winner: CVPixelBuffer?
    private var finish: ((CVPixelBuffer?,Double)->Void)?
    private var onReady: ((Int,Int)->Void)?
    private var ignoreUntil = 0.0

    func start(onReady: @escaping (Int,Int)->Void, finish: @escaping (CVPixelBuffer?,Double)->Void) {
        detector = LightPulse()
        winner = nil
        ignoreUntil = host()+0.35
        self.finish = finish
        self.onReady = onReady
    }
    func stop() {
        winner = nil
        finish = nil
        onReady = nil
    }
    func complete() {
        let callback = finish
        let image = winner
        stop()
        callback?(image,detector.maxRise)
    }
    func accept(_ buffer: CMSampleBuffer, time: Double) {
        guard finish != nil, time > ignoreUntil, let pixel = CMSampleBufferGetImageBuffer(buffer),
              let levels = Self.levels(pixel) else {return}
        switch detector.process(levels,at:time) {
        case .ready:
            onReady?(CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel))
            onReady = nil
        case .retain:
            let first = winner == nil
            winner = pixel
            if first {
                let current = ignoreUntil
                // The stream may stall immediately after the illuminated frame.
                queue.asyncAfter(deadline:.now()+0.18) { [weak self] in
                    self?.flush(current)
                }
            }
        case .finish: complete()
        case .ignore, .waiting: break
        }
    }
    private func flush(_ current: Double) {
        if current == ignoreUntil && winner != nil {complete()}
    }

    private static func levels(_ pixel: CVPixelBuffer) -> [Double]? {
        let format = CVPixelBufferGetPixelFormatType(pixel)
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                     format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let bgra = format == kCVPixelFormatType_32BGRA
        guard bgra || tenBit || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {return nil}
        guard CVPixelBufferLockBaseAddress(pixel,.readOnly) == kCVReturnSuccess else {return nil}
        defer {CVPixelBufferUnlockBaseAddress(pixel,.readOnly)}
        guard let base = bgra ? CVPixelBufferGetBaseAddress(pixel) : CVPixelBufferGetBaseAddressOfPlane(pixel,0) else {return nil}
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        let stride = bgra ? CVPixelBufferGetBytesPerRow(pixel) : CVPixelBufferGetBytesPerRowOfPlane(pixel,0)
        let bytes = base.assumingMemoryBound(to:UInt8.self)
        var grid = [Double](repeating:0,count:16*12)
        for y in 0..<48 {
            let row = ((2*y+1)*height/96)*stride
            for x in 0..<64 {
                let col = (2*x+1)*width/128
                let luma: Double
                if bgra {
                    let i = row+4*col
                    luma = (Double(bytes[i])+2*Double(bytes[i+1])+Double(bytes[i+2]))/4
                } else {
                    luma = Double(bytes[row+(tenBit ? col*2+1 : col)])
                }
                grid[y/4*16+x/4] += luma/16
            }
        }
        return grid
    }

    static func store(_ pixel: CVPixelBuffer) throws -> RollItem {
        let source = CIImage(cvPixelBuffer:pixel)
        let image = source.extent.width > source.extent.height ? source.oriented(.right) : source
        let context = CIContext(options:[.cacheIntermediates:false])
        let quality = CIImageRepresentationOption(rawValue:kCGImageDestinationLossyCompressionQuality as String)
        guard let space = CGColorSpace(name:CGColorSpace.sRGB),
              let data = context.jpegRepresentation(of:image,colorSpace:space,options:[quality:0.98]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try RollItem.store(data,ext:"jpg")
    }
}
