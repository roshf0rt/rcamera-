#if RWATER
import CameraCore
import CoreVideo
import Foundation

enum RGBClipMeter {
    static func sample(_ buffer: CVPixelBuffer, aspect: AspectOption?) -> RGBClipping {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 2, height >= 2, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let crop = aspect?.cropRect(sourceWidth: width, sourceHeight: height)
            ?? CropRect(x: 0, y: 0, width: width, height: height)

        var samples = RGBClipping.Samples()
        if format == kCVPixelFormatType_32BGRA, let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for gy in 0..<18 {
                let row = bytes + (crop.y + (2 * gy + 1) * crop.height / 36) * stride
                for gx in 0..<24 {
                    let pixel = row + (crop.x + (2 * gx + 1) * crop.width / 48) * 4
                    samples.add(SIMD3(Float(pixel[2]), Float(pixel[1]), Float(pixel[0])) / 255)
                }
            }
            return samples.clipped
        }

        let is422 = format == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        let is10Bit = is422 || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let isFullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard (is10Bit || isFullRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
              CVPixelBufferGetPlaneCount(buffer) == 2,
              let luminance = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return [] }

        let matrixName = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let matrix: RGBClipping.Matrix
        if matrixName == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
            matrix = .bt601
        } else if matrixName == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
            matrix = .bt2020
        } else if matrixName == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
            matrix = .bt709
        } else {
            matrix = is10Bit ? .bt2020 : .bt709
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for gy in 0..<18 {
            let y = crop.y + (2 * gy + 1) * crop.height / 36
            let yRow = luminance + y * yStride
            let uvRow = chroma + (is422 ? y : y / 2) * uvStride
            for gx in 0..<24 {
                let x = crop.x + (2 * gx + 1) * crop.width / 48
                let uv = (x / 2) * 2
                if is10Bit {
                    let yWords = yRow.assumingMemoryBound(to: UInt16.self)
                    let uvWords = uvRow.assumingMemoryBound(to: UInt16.self)
                    samples.add(matrix.rgb(luma: (Float(yWords[x] >> 6) - 64) / 876,
                        cb: (Float(uvWords[uv] >> 6) - 512) / 896, cr: (Float(uvWords[uv + 1] >> 6) - 512) / 896))
                } else {
                    let yBytes = yRow.assumingMemoryBound(to: UInt8.self)
                    let uvBytes = uvRow.assumingMemoryBound(to: UInt8.self)
                    let yCode = Float(yBytes[x])
                    let chromaRange: Float = isFullRange ? 255 : 224
                    samples.add(matrix.rgb(luma: isFullRange ? yCode / 255 : (yCode - 16) / 219,
                        cb: (Float(uvBytes[uv]) - 128) / chromaRange, cr: (Float(uvBytes[uv + 1]) - 128) / chromaRange))
                }
            }
        }
        return samples.clipped
    }
}
#endif
