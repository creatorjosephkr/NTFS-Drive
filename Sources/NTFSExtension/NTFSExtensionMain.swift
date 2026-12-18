import Foundation
import FSKit

@main
@available(macOS 15.4, *)
struct NTFSExtensionMain: UnaryFileSystemExtension {
    var fileSystem: NTFSFileSystem {
        NTFSFileSystem()
    }
}
