import SwiftUI
import UniformTypeIdentifiers
import EditorCore

/// A trail file. Opens `.tvr` and GPX, saves `.tvr`. All file access goes
/// through `TrailCodec`, so the app does not depend on how the format is
/// implemented.
final class TrailDocument: ReferenceFileDocument {
    struct Snapshot {
        var network: TrailNetwork
        var options: TVRWriteOptions
    }

    static var readableContentTypes: [UTType] { [.tvr, .gpx] }
    static var writableContentTypes: [UTType] { [.tvr] }

    @Published var network: TrailNetwork
    @Published var writeOptions: TVRWriteOptions
    /// What the file on disk contains (after opening or saving a .tvr).
    @Published var fileInfo: TVRFileInfo?
    /// Set when the document was created from a GPX file.
    @Published var importedFromGPX = false

    let codec: any TrailCodec = TrailCodecs.current

    init() {
        network = TrailNetwork()
        writeOptions = TVRWriteOptions()
    }

    required init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let codec = TrailCodecs.current
        if Self.looksLikeTVR(data) {
            let result = try codec.readTVR(data)
            network = result.network
            writeOptions = result.options
            fileInfo = result.info
        } else {
            network = try codec.importGPX(data, options: GPXImportOptions())
            writeOptions = TVRWriteOptions()
            importedFromGPX = true
        }
    }

    static func looksLikeTVR(_ data: Data) -> Bool {
        data.count >= 4 && data.prefix(4).elementsEqual([0x89, 0x54, 0x56, 0x52])
    }

    func snapshot(contentType: UTType) throws -> Snapshot {
        Snapshot(network: network, options: writeOptions)
    }

    func fileWrapper(snapshot: Snapshot, configuration: WriteConfiguration) throws -> FileWrapper {
        let data = try codec.writeTVR(snapshot.network, options: snapshot.options)
        let info = try? codec.readTVR(data).info
        DispatchQueue.main.async { self.fileInfo = info }
        return FileWrapper(regularFileWithContents: data)
    }

    // MARK: Undoable changes

    /// Applies an edit to a copy of the network. If it throws, nothing changes.
    func edit(_ actionName: String, undoManager: UndoManager?, _ change: (inout TrailNetwork) throws -> Void) throws {
        var copy = network
        try change(&copy)
        replace(with: copy, actionName: actionName, undoManager: undoManager)
    }

    func replace(with new: TrailNetwork, actionName: String, undoManager: UndoManager?) {
        let old = network
        network = new
        undoManager?.registerUndo(withTarget: self) { doc in
            doc.replace(with: old, actionName: actionName, undoManager: undoManager)
        }
        undoManager?.setActionName(actionName)
    }

    func setWriteOptions(_ new: TVRWriteOptions, undoManager: UndoManager?) {
        let old = writeOptions
        guard old != new else { return }
        writeOptions = new
        undoManager?.registerUndo(withTarget: self) { doc in
            doc.setWriteOptions(old, undoManager: undoManager)
        }
        undoManager?.setActionName("Speicher-Einstellungen")
    }

    /// Reads another file (GPX or .tvr) for adding to this one.
    func readForAppending(_ url: URL) throws -> TrailNetwork {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        if Self.looksLikeTVR(data) { return try codec.readTVR(data).network }
        var options = GPXImportOptions()
        options.coordPrecision = writeOptions.coordPrecision
        return try codec.importGPX(data, options: options)
    }
}

/// GPX export through `fileExporter`.
struct GPXFile: FileDocument {
    static var readableContentTypes: [UTType] { [.gpx] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
