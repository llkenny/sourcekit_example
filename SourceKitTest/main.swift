import Darwin
import Foundation

final class SourceKitD {
    typealias Object = UnsafeMutableRawPointer

    private typealias Initialize = @convention(c) () -> Void
    private typealias RequestCreateFromYAML = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Object?
    private typealias RequestRelease = @convention(c) (Object?) -> Void
    private typealias SendRequestSync = @convention(c) (Object?) -> Object?
    private typealias ResponseDispose = @convention(c) (Object?) -> Void
    private typealias ResponseIsError = @convention(c) (Object?) -> Bool
    private typealias ResponseErrorGetDescription = @convention(c) (Object?) -> UnsafePointer<CChar>?
    private typealias ResponseDescriptionCopy = @convention(c) (Object?) -> UnsafeMutablePointer<CChar>?

    private let handle: UnsafeMutableRawPointer
    private let initialize: Initialize
    private let requestCreateFromYAML: RequestCreateFromYAML
    private let requestRelease: RequestRelease
    private let sendRequestSync: SendRequestSync
    private let responseDispose: ResponseDispose
    private let responseIsError: ResponseIsError
    private let responseErrorGetDescription: ResponseErrorGetDescription
    private let responseDescriptionCopy: ResponseDescriptionCopy

    init() throws {
        var loadErrors: [String] = []
        var loadedHandle: UnsafeMutableRawPointer?

        for path in Self.sourceKitDCandidates() {
            if let candidateHandle = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                loadedHandle = candidateHandle
                break
            }

            let message = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            loadErrors.append("\(path): \(message)")
        }

        guard let loadedHandle else {
            throw RuntimeError("Unable to load sourcekitd.framework:\n\(loadErrors.joined(separator: "\n"))")
        }

        handle = loadedHandle
        initialize = try Self.load("sourcekitd_initialize", from: handle)
        requestCreateFromYAML = try Self.load("sourcekitd_request_create_from_yaml", from: handle)
        requestRelease = try Self.load("sourcekitd_request_release", from: handle)
        sendRequestSync = try Self.load("sourcekitd_send_request_sync", from: handle)
        responseDispose = try Self.load("sourcekitd_response_dispose", from: handle)
        responseIsError = try Self.load("sourcekitd_response_is_error", from: handle)
        responseErrorGetDescription = try Self.load("sourcekitd_response_error_get_description", from: handle)
        responseDescriptionCopy = try Self.load("sourcekitd_response_description_copy", from: handle)

        initialize()
    }

    deinit {
        dlclose(handle)
    }

    func open(file: URL, sdkPath: String) throws -> String {
        let yaml = """
        key.request: source.request.editor.open
        key.name: \(yamlQuoted(file.path))
        key.sourcefile: \(yamlQuoted(file.path))
        key.compilerargs:
          - \(yamlQuoted(file.path))
          - "-sdk"
          - \(yamlQuoted(sdkPath))
        """

        var parseError: UnsafeMutablePointer<CChar>?
        guard let request = yaml.withCString({ requestCreateFromYAML($0, &parseError) }) else {
            let message = parseError.map { String(cString: $0) } ?? "unknown YAML parse error"
            if let parseError {
                free(parseError)
            }
            throw RuntimeError("Unable to create SourceKit request for \(file.path): \(message)")
        }

        defer {
            requestRelease(request)
        }

        guard let response = sendRequestSync(request) else {
            throw RuntimeError("SourceKit returned no response for \(file.path)")
        }

        defer {
            responseDispose(response)
        }

        if responseIsError(response) {
            let message = responseErrorGetDescription(response).map { String(cString: $0) } ?? "unknown SourceKit error"
            throw RuntimeError("SourceKit error for \(file.path): \(message)")
        }

        guard let description = responseDescriptionCopy(response) else {
            throw RuntimeError("SourceKit returned an empty response description for \(file.path)")
        }

        defer {
            free(description)
        }

        return String(cString: description)
    }

    private static func load<T>(_ symbol: String, from handle: UnsafeMutableRawPointer) throws -> T {
        guard let pointer = dlsym(handle, symbol) else {
            throw RuntimeError("Missing sourcekitd symbol: \(symbol)")
        }

        return unsafeBitCast(pointer, to: T.self)
    }

    private static func sourceKitDCandidates() -> [String] {
        let frameworkPathInToolchainUsr = "lib/sourcekitd.framework/sourcekitd"
        var candidates: [String] = []

        if let swiftc = commandOutput("/usr/bin/xcrun", ["--find", "swiftc"]) {
            let toolchainUsr = URL(fileURLWithPath: swiftc)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            candidates.append(toolchainUsr.appendingPathComponent(frameworkPathInToolchainUsr).path)
        }

        if let developerDirectory = commandOutput("/usr/bin/xcode-select", ["-p"]) {
            let developer = URL(fileURLWithPath: developerDirectory)
            candidates.append(developer.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/\(frameworkPathInToolchainUsr)").path)
        }

        candidates.append("/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/\(frameworkPathInToolchainUsr)")

        var uniqueCandidates: [String] = []
        for candidate in candidates where !uniqueCandidates.contains(candidate) {
            uniqueCandidates.append(candidate)
        }
        return uniqueCandidates
    }
}

struct RuntimeError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

struct SourceKitFile {
    let url: URL
    let source: String
    let responseDescription: String
}

func yamlQuoted(_ value: String) -> String {
    "\"\(value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
}

func commandOutput(_ executable: String, _ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments

    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return nil
    }

    guard process.terminationStatus == 0 else {
        return nil
    }

    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return output.isEmpty ? nil : output
}

func swiftFiles(in directory: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
    ) else {
        throw RuntimeError("Unable to enumerate \(directory.path)")
    }

    var files: [URL] = []
    for case let file as URL in enumerator where file.pathExtension == "swift" {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey])
        if values.isRegularFile == true {
            files.append(file)
        }
    }

    return files.sorted { $0.path < $1.path }
}

func collectProtocolDeclarations(from responseDescription: String) -> Set<String> {
    let lines = responseDescription.components(separatedBy: .newlines)
    var protocols = Set<String>()

    for index in lines.indices where lines[index].contains("key.kind: source.lang.swift.decl.protocol") {
        for nextIndex in lines.index(after: index)..<min(index + 8, lines.count) {
            guard let name = quotedValue(after: "key.name:", in: lines[nextIndex]) else {
                continue
            }

            protocols.insert(name)
            break
        }
    }

    return protocols
}

func countProtocolUsages(in file: SourceKitFile, protocols: Set<String>, counts: inout [String: Int]) {
    let lines = file.responseDescription.components(separatedBy: .newlines)
    let sourceBytes = Array(file.source.utf8)

    for index in lines.indices where lines[index].contains("key.kind: source.lang.swift.syntaxtype.typeidentifier") {
        let tokenBlockEnd = min(index + 8, lines.count)
        var offset: Int?
        var length: Int?

        for nextIndex in lines.index(after: index)..<tokenBlockEnd {
            let line = lines[nextIndex]
            if offset == nil {
                offset = integerValue(after: "key.offset:", in: line)
            }
            if length == nil {
                length = integerValue(after: "key.length:", in: line)
            }
        }

        guard let offset,
              let length,
              offset >= 0,
              length >= 0,
              offset + length <= sourceBytes.count else {
            continue
        }

        let tokenBytes = sourceBytes[offset..<(offset + length)]
        let tokenText = String(decoding: tokenBytes, as: UTF8.self)
        if protocols.contains(tokenText) {
            counts[tokenText, default: 0] += 1
        }
    }
}

func quotedValue(after key: String, in line: String) -> String? {
    guard let keyRange = line.range(of: key) else {
        return nil
    }

    let remainder = line[keyRange.upperBound...].trimmingCharacters(in: .whitespaces)
    guard remainder.hasPrefix("\""), remainder.hasSuffix("\",") || remainder.hasSuffix("\"") else {
        return nil
    }

    let withoutOpeningQuote = remainder.dropFirst()
    let withoutTrailingComma = withoutOpeningQuote.last == "," ? withoutOpeningQuote.dropLast() : Substring(withoutOpeningQuote)
    return String(withoutTrailingComma.dropLast())
}

func integerValue(after key: String, in line: String) -> Int? {
    guard let keyRange = line.range(of: key) else {
        return nil
    }

    let remainder = line[keyRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    return Int(remainder.trimmingCharacters(in: CharacterSet(charactersIn: ",")))
}

func formattedDictionary(_ counts: [String: Int]) -> String {
    let entries = counts.keys.sorted().map { "\($0): \(counts[$0, default: 0])" }
    return "{ \(entries.joined(separator: ", ")) }"
}

do {
    let exampleData = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("ExampleData")
    let files = try swiftFiles(in: exampleData)

    guard !files.isEmpty else {
        throw RuntimeError("No Swift files found in \(exampleData.path)")
    }

    guard let sdkPath = commandOutput("/usr/bin/xcrun", ["--show-sdk-path", "--sdk", "macosx"]) else {
        throw RuntimeError("Unable to resolve the active macOS SDK path")
    }

    let sourceKit = try SourceKitD()
    let sourceKitFiles = try files.map { file -> SourceKitFile in
        SourceKitFile(
            url: file,
            source: try String(contentsOf: file, encoding: .utf8),
            responseDescription: try sourceKit.open(file: file, sdkPath: sdkPath)
        )
    }

    let declaredProtocols = sourceKitFiles.reduce(into: Set<String>()) { result, file in
        result.formUnion(collectProtocolDeclarations(from: file.responseDescription))
    }

    var usageCounts = Dictionary(uniqueKeysWithValues: declaredProtocols.map { ($0, 0) })
    for file in sourceKitFiles {
        countProtocolUsages(in: file, protocols: declaredProtocols, counts: &usageCounts)
    }

    print(formattedDictionary(usageCounts))
} catch {
    fputs("Error: \(error)\n", stderr)
    exit(1)
}
