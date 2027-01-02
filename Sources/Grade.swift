import UIKit
import CoreImage
import ImageIO

struct Grade: Codable {
    var strength: Double = 1
    var crossover: Double = 0
    var exposure: Double = 0
    var contrast: Double = 1
}

enum Issue: LocalizedError {
    case image, table
    var errorDescription: String? {
        switch self {
        case .image: return "Не удалось открыть кадр. Выберите один JPEG или HEIC."
        case .table: return "В расширении отсутствуют таблицы yCam."
        }
    }
}

// Use sRGB code values for the baked cubes. Let Core Image manage input profiles.
final class Pipeline {
    static let srgb = CGColorSpace(name:CGColorSpace.sRGB)!
    private let context = CIContext(options:[.workingColorSpace:srgb, .outputColorSpace:srgb, .cacheIntermediates:false])
    private var tables = [String:Data]()
    private func cube(_ name: String, on image: CIImage) throws -> CIImage {
        if tables[name] == nil {
            guard let url = Bundle.main.url(forResource:name,withExtension:"rgba"),
                  let bytes = try? Data(contentsOf:url), bytes.count == 64*64*64*4 else {throw Issue.table}
            let values = bytes.map {Float($0)/255}
            tables[name] = values.withUnsafeBytes {Data($0)}
        }
        return image.applyingFilter("CIColorCube",parameters:["inputCubeDimension":64,"inputCubeData":tables[name]!])
    }
    private func blend(_ a: CIImage, _ b: CIImage, _ t: Double) -> CIImage {
        if t <= 0 {return a}
        if t >= 1 {return b}
        return a.applyingFilter("CIDissolveTransition",parameters:["inputTargetImage":b,"inputTime":t])
    }
    private func apply(_ g: Grade, to original: CIImage) throws -> CIImage {
        var input = original
        if g.exposure != 0 {
            input = original.applyingFilter("CISRGBToneCurveToLinear")
                .applyingFilter("CIExposureAdjust",parameters:["inputEV":g.exposure])
                .applyingFilter("CILinearToSRGBToneCurve")
        }
        var result = input
        if g.strength > 0 {
            let normal = try cube("Normal",on:input)
            let reverse = try cube("Reverse",on:input)
            result = blend(input,blend(reverse,normal,(g.crossover+1)/2),g.strength)
        }
        if g.contrast != 1 {
            result = result.applyingFilter("CIColorControls",parameters:["inputContrast":g.contrast])
        }
        return result.cropped(to:original.extent)
    }
    func preview(_ g: Grade, source: CGImage) throws -> UIImage {
        let ci = try apply(g,to:CIImage(cgImage:source))
        guard let cg = context.createCGImage(ci,from:ci.extent,format:.RGBA8,colorSpace:Self.srgb) else {throw Issue.image}
        return UIImage(cgImage:cg)
    }
    func export(_ g: Grade, source: URL, orientation: Int32?, to url: URL) throws {
        guard var ci = CIImage(contentsOf:source,options:[.applyOrientationProperty:orientation == nil]) else {throw Issue.image}
        if let orientation, (1...8).contains(orientation) {ci = ci.oriented(forExifOrientation:orientation)}
        let image = try apply(g,to:ci)
        let quality = CIImageRepresentationOption(rawValue:kCGImageDestinationLossyCompressionQuality as String)
        try context.writeJPEGRepresentation(of:image,to:url,colorSpace:Self.srgb,options:[quality:0.97])
    }
}
