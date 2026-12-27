import CoreTransferable
import Foundation
import UniformTypeIdentifiers

struct RAWPhotoTransfer: Transferable, Sendable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .rawImage) { file in
            RAWPhotoTransfer(data: try Data(contentsOf: file.file))
        }
    }
}

enum RAWPhotoImportError: LocalizedError {
    case unsupported
    case unavailableInPhotos

    var errorDescription: String? {
        switch self {
        case .unsupported: "This RAW file could not be decoded by iOS."
        case .unavailableInPhotos: "Photos did not provide a RAW original. Choose the original RAW file in Files."
        }
    }
}

/// The Photos picker URL is valid only inside the transfer closure.
struct MovieTransfer: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            try temporaryCopy(of: file.file)
        }
    }

    static func temporaryCopy(of source: URL) throws -> MovieTransfer {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension)
        try FileManager.default.copyItem(at: source, to: url)
        return MovieTransfer(url: url)
    }
}
