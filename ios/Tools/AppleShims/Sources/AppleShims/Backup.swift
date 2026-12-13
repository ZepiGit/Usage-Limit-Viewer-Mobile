import Foundation

#if os(Linux)
// Declarations for the app type-check only. SwiftPM has no file picker on Linux.
public struct UTType: Sendable { public static let data = UTType() }

public struct FileWrapper {
    public var regularFileContents: Data?
    public init(regularFileWithContents data: Data) { regularFileContents = data }
}

public struct FileDocumentReadConfiguration { public let file: FileWrapper }
public struct FileDocumentWriteConfiguration {}

public protocol FileDocument: Sendable {
    typealias ReadConfiguration = FileDocumentReadConfiguration
    typealias WriteConfiguration = FileDocumentWriteConfiguration
    static var readableContentTypes: [UTType] { get }
    init(configuration: ReadConfiguration) throws
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper
}

extension View {
    public func fileExporter<Document: FileDocument>(isPresented: Binding<Bool>, document: Document?,
        contentType: UTType, defaultFilename: String?, onCompletion: @escaping (Result<URL, Error>) -> Void) -> Self { self }

    public func fileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType],
        onCompletion: @escaping (Result<URL, Error>) -> Void) -> Self { self }
}

extension URL {
    public func startAccessingSecurityScopedResource() -> Bool { fatalError("No security-scoped URLs on Linux") }
    public func stopAccessingSecurityScopedResource() { fatalError("No security-scoped URLs on Linux") }
}
#endif
