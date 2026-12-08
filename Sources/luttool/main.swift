import CameraCore
import Foundation

// luttool convert <in.cube|in.lut> <out.lut>
// luttool compose <target LUT> <LUT whose neutral curve is applied first> <out.lut>
// luttool curve <LUT>
// luttool profile <LUT>...   prints the look's tags, metrics and reference colors as JSON lines

func load(_ path: String) throws -> LUT3D {
    let url = URL(fileURLWithPath: path)
    return try LUT3D.parse(data: Data(contentsOf: url), fileExtension: url.pathExtension)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first {
    case "rwater" where arguments.count == 3:
        let source = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let destination = URL(fileURLWithPath: arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        func shipped(_ name: String) throws -> LUT3D? {
            for ext in ["lut", "cube"] {
                let url = source.appendingPathComponent(name).appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: url.path) { return try load(url.path) }
            }
            return nil
        }
        for look in UnderwaterProfile.looks {
            guard let log = try shipped(look.id + ".applelog") else { fail("missing Log LUT: \(look.id)") }
            let photo = try shipped(look.id)
            let video = try shipped(look.id + ".video") ?? photo ?? AppleLog.forRec709(log)
            try log.binaryLUTData().write(to: destination.appendingPathComponent(look.id + ".applelog.lut"))
            try video.binaryLUTData().write(to: destination.appendingPathComponent(look.id + ".video.lut"))
            if let photo { try photo.binaryLUTData().write(to: destination.appendingPathComponent(look.id + ".lut")) }
            print("\(look.name): SDR + Apple Log")
        }
    case "convert" where arguments.count == 3:
        let lut = try load(arguments[1])
        try lut.binaryLUTData().write(to: URL(fileURLWithPath: arguments[2]))
        print("\(arguments[2]): \(lut.size)^3")
    case "compose" where arguments.count == 4:
        let target = try load(arguments[1])
        let curve = try load(arguments[2]).neutralCurve()
        let composed = try target.composing(preCurve: curve)
        try composed.binaryLUTData().write(to: URL(fileURLWithPath: arguments[3]))
        print("\(arguments[3]): \(composed.size)^3, curve of \(curve.count) points")
    case "curve" where arguments.count == 2:
        let curve = try load(arguments[1]).neutralCurve()
        print(curve.map { String(format: "%.3f", $0) }.joined(separator: " "))
    case "profile" where arguments.count >= 2:
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for path in arguments.dropFirst() {
            let profile = LUTProfile(lut: try load(path))
            let json = String(decoding: try encoder.encode(profile), as: UTF8.self)
            print("{\"file\":\"\(URL(fileURLWithPath: path).lastPathComponent)\",\"profile\":\(json)}")
        }
    default:
        fail("usage: luttool convert <in> <out.lut> | compose <target> <curve source> <out.lut> | curve <lut> | profile <lut>... | rwater <source LUT folder> <output folder>")
    }
} catch {
    fail("error: \(error)")
}
