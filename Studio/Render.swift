import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Metal
import Photos

struct Edit: Codable, Equatable {
    var ev = 0.0, shadows = 0.0, lights = 0.0, contrast = 0.0, pivot = 0.5
    var warmth = 0.0, tint = 0.0, saturation = 0.0, crossover = 0.0
    var strength = 1.0, grain = 0.0, halo = 0.0, size = 1.0
    var ratio = 0, rotation = 0
    var zoom = 1.0, x = 0.0, y = 0.0
    static let aspects = ["Original","1:1","4:5","3:2","16:9","9:16"]
    static func read(_ url: URL) -> Edit? {
        guard let data = try? Data(contentsOf:url) else {return nil}
        return try? JSONDecoder().decode(Edit.self,from:data)
    }
    func save(_ url: URL) throws {try JSONEncoder().encode(self).write(to:url,options:.atomic)}
    func crop(_ image: CIImage) -> CIImage {
        let rotated = image.oriented([CGImagePropertyOrientation.up,.right,.down,.left][rotation%4])
        let rect = rotated.extent
        let r = [rect.width/rect.height,1.0,0.8,1.5,16.0/9,9.0/16][ratio]
        let w = min(rect.width,rect.height*r)/zoom
        let h = w/r
        let area = CGRect(x:rect.minX+(rect.width-w)*(1+x)/2,y:rect.minY+(rect.height-h)*(1-y)/2,width:w,height:h).integral.intersection(rect)
        return rotated.cropped(to:area).transformed(by:CGAffineTransform(translationX:-area.minX,y:-area.minY))
    }
}
enum RenderError: LocalizedError {
    case unavailable, invalid, write
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Проверьте доступность Metal и цветовых таблиц."
        case .invalid: return "Не удалось открыть изображение. Проверьте формат RAW или JPEG."
        case .write: return "Не удалось сохранить фото. Проверьте доступ к медиатеке и свободное место."
        }
    }
}
private final class GPU {
    let queue: MTLCommandQueue, ctx: CIContext, pipeline: MTLComputePipelineState
    let a: MTLBuffer, b: MTLBuffer
    let linear = CGColorSpace(name:CGColorSpace.extendedLinearSRGB)!
    let srgb = CGColorSpace(name:CGColorSpace.sRGB)!
    var cache: (URL,CIImage)?
    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let libraryURL = Bundle(for:GPU.self).url(forResource:"Studio",withExtension:"metallib"),
              let lib = try? d.makeLibrary(URL:libraryURL), let f = lib.makeFunction(name:"grade"),
              let pipe = try? d.makeComputePipelineState(function:f) else {return nil}
        func table(_ name: String) -> MTLBuffer? {
            guard let u = Bundle(for:GPU.self).url(forResource:name,withExtension:"bin"),
                  let bytes = try? Data(contentsOf:u), bytes.count == 65*65*65*8 else {return nil}
            return bytes.withUnsafeBytes {d.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared)}
        }
        guard let first = table("PrintA"), let second = table("PrintB") else {return nil}
        queue = q; pipeline = pipe; a = first; b = second
        ctx = CIContext(mtlCommandQueue:q,options:[.cacheIntermediates:false,.workingColorSpace:linear])
    }
    func load(_ url: URL, preview: Bool) throws -> CIImage {
        if preview, let cache, cache.0 == url {return cache.1}
        var source: CIImage?
        if ["dng","nef","arw","cr2","cr3","raf","rw2"].contains(url.pathExtension.lowercased()), let raw = CIRAWFilter(imageURL:url) {
            let native = raw.nativeSize
            raw.scaleFactor = Float(min(1,preview ? 1600/max(native.width,native.height) : sqrt(16000000/(native.width*native.height))))
            source = raw.outputImage
        }
        if source == nil {source = CIImage(contentsOf:url,options:[.applyOrientationProperty:true])}
        guard var im = source, !im.extent.isEmpty, !im.extent.isInfinite else {throw RenderError.invalid}
        let rect = im.extent
        let k = min(1,preview ? 1600/max(rect.width,rect.height) : sqrt(16000000/(rect.width*rect.height)))
        im = im.transformed(by:CGAffineTransform(translationX:-rect.minX,y:-rect.minY)).transformed(by:CGAffineTransform(scaleX:k,y:k))
        if preview {
            guard let c = ctx.createCGImage(im,from:im.extent.integral,format:.RGBAh,colorSpace:linear) else {throw RenderError.invalid}
            im = CIImage(cgImage:c)
            cache = (url,im)
        }
        return im
    }
    func render(_ url: URL, edit: Edit, preview: Bool, before: Bool) throws -> UIImage {
        let im = edit.crop(try load(url,preview:preview))
        let w = Int(im.extent.width), h = Int(im.extent.height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba16Float,width:w,height:h,mipmapped:false)
        desc.usage = [.shaderWrite,.shaderRead,.renderTarget]
        desc.storageMode = .private
        guard let src = queue.device.makeTexture(descriptor:desc), let cmd = queue.makeCommandBuffer() else {throw RenderError.unavailable}
        desc.pixelFormat = .rgba8Unorm
        guard let dst = queue.device.makeTexture(descriptor:desc) else {throw RenderError.unavailable}
        ctx.render(im,to:src,commandBuffer:cmd,bounds:im.extent,colorSpace:linear)
        guard let e = cmd.makeComputeCommandEncoder() else {throw RenderError.unavailable}
        e.setComputePipelineState(pipeline)
        e.setTexture(src,index:0); e.setTexture(dst,index:1)
        e.setBuffer(a,offset:0,index:0); e.setBuffer(b,offset:0,index:1)
        let p = [edit.ev,edit.shadows,edit.lights,edit.contrast,edit.pivot,edit.warmth,edit.tint,edit.saturation,edit.crossover,edit.grain,edit.halo,edit.size,before ? 1.0 : 0.0,edit.strength].map { Float($0) }
        p.withUnsafeBytes { e.setBytes($0.baseAddress!,length:$0.count,index:2) }
        e.dispatchThreadgroups(MTLSize(width:(w+15)/16,height:(h+15)/16,depth:1),threadsPerThreadgroup:MTLSize(width:16,height:16,depth:1))
        e.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed, let img = CIImage(mtlTexture:dst,options:[.colorSpace:srgb]),
              let cg = ctx.createCGImage(img,from:img.extent,format:.RGBA8,colorSpace:srgb) else {throw RenderError.invalid}
        return UIImage(cgImage:cg)
    }
}
actor Studio {
    static let shared = Studio()
    private lazy var gpu = GPU()
    func releasePreview() {gpu?.cache = nil}
    func frame(_ url: URL, edit: Edit, before: Bool) throws -> UIImage {
        try Task.checkCancellation()
        guard let gpu else {throw RenderError.unavailable}
        return try autoreleasepool {try gpu.render(url,edit:edit,preview:true,before:before)}
    }
    func export(_ url:URL, edit: Edit) async throws {
        let auth = await PHPhotoLibrary.requestAuthorization(for:.addOnly)
        guard auth == .authorized || auth == .limited else {throw RenderError.write}
        guard let gpu else {throw RenderError.unavailable}
        let data: Data = try autoreleasepool {
            let result = try gpu.render(url,edit:edit,preview:false,before:false)
            guard let bytes = result.jpegData(compressionQuality:0.98) else {throw RenderError.write}
            return bytes
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with:.photo,data:data,options:nil)
        }
    }
}
