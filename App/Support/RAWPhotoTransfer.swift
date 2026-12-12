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
