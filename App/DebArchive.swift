import Foundation

struct DebControlFields {
    let fields: [String: String]
    let rawText: String
}

struct DebPackageArchive {
    let control: DebControlFields
    /// Only `.js` sources and small manifest candidates are retained.
    let payloadFiles: [String: Data]
    /// Paths of native payload files (dylibs / MobileSubstrate payloads).
    let nativePaths: [String]
    let sourceName: String

    var packageID: String { control.fields["package"] ?? "" }
    var displayName: String { control.fields["name"] ?? packageID }
    var version: String { control.fields["version"] ?? "" }
    var author: String {
        control.fields["author"] ?? control.fields["maintainer"] ?? ""
    }
    var summary: String { control.fields["description"] ?? "" }
}

enum DebArchiveError: LocalizedError {
    case notAnArchive
    case malformedArchive(String)
    case missingMember(String)
    case malformedTar(String)
    case decompressionFailed(String)
    case invalidControl(String)
    case payloadTooLarge(String)
    case invalidScript(String)

    var errorDescription: String? {
        switch self {
        case .notAnArchive:
            return "Not a Debian archive (missing ar magic)."
        case .malformedArchive(let detail):
            return "Malformed .deb archive: \(detail)"
        case .missingMember(let name):
            return "The .deb is missing \(name)."
        case .malformedTar(let detail):
            return "Malformed tar stream: \(detail)"
        case .decompressionFailed(let detail):
            return "Could not decompress package payload: \(detail)"
        case .invalidControl(let detail):
            return "Invalid Debian control file: \(detail)"
        case .payloadTooLarge(let path):
            return "Payload file is too large to convert: \(path)"
        case .invalidScript(let path):
            return "JavaScript file is not valid UTF-8: \(path)"
        }
    }
}

/// Pure-Swift reader for Debian `.deb` archives. It parses ar + tar in memory
/// and never writes payload paths to disk, so package contents cannot traverse
/// outside the app container. The only retained entries are JavaScript tweak
/// scripts and a small manifest; native payloads are reported as unsupported
/// instead of being executed.
enum DebArchive {
    static let maxJSFileBytes = 2 * 1024 * 1024
    static let maxTotalJSBytes = 8 * 1024 * 1024
    static let maxManifestBytes = 512 * 1024
    static let maxControlBytes = 1024 * 1024
    static let maxTarEntries = 200_000

    private struct ArMember {
        let name: String
        let data: Data
    }

    static func parse(url: URL) throws -> DebPackageArchive {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DebArchiveError.malformedArchive("could not read file: \(error.localizedDescription)")
        }
        return try parse(data: data, sourceName: url.lastPathComponent)
    }

    /// Reads only the control archive, avoiding decompression of a large data
    /// payload when Sileo needs metadata for a local package.
    static func controlFieldsText(url: URL) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DebArchiveError.malformedArchive("could not read file: \(error.localizedDescription)")
        }
        let members = try parseAr(data)
        guard let controlMember = members.first(where: { $0.name == "control.tar" || $0.name.hasPrefix("control.tar.") }) else {
            throw DebArchiveError.missingMember("control.tar")
        }
        let controlTar = try decompressTarMember(controlMember)
        var controlText: String?
        try walkTar(controlTar) { path, size, offset in
            guard controlText == nil, path == "control" || path.hasSuffix("/control") else { return }
            guard size <= maxControlBytes else { throw DebArchiveError.payloadTooLarge(path) }
            let raw = controlTar.subdata(in: offset..<(offset + size))
            controlText = decodeText(raw) ?? String(decoding: raw, as: UTF8.self)
        }
        guard let rawControl = controlText, !rawControl.isEmpty else {
            throw DebArchiveError.invalidControl("control tar has no control file")
        }
        return rawControl
    }

    static func parse(data: Data, sourceName: String) throws -> DebPackageArchive {
        let members = try parseAr(data)
        guard let controlMember = members.first(where: { $0.name == "control.tar" || $0.name.hasPrefix("control.tar.") }) else {
            throw DebArchiveError.missingMember("control.tar")
        }
        guard let dataMember = members.first(where: { $0.name == "data.tar" || $0.name.hasPrefix("data.tar.") }) else {
            throw DebArchiveError.missingMember("data.tar")
        }

        let controlTar = try decompressTarMember(controlMember)
        var controlText: String?
        try walkTar(controlTar) { path, size, offset in
            guard path == "control" || path.hasSuffix("/control") else { return }
            guard size <= maxControlBytes else { throw DebArchiveError.payloadTooLarge(path) }
            if controlText == nil {
                let raw = controlTar.subdata(in: offset..<(offset + size))
                controlText = decodeText(raw) ?? String(decoding: raw, as: UTF8.self)
            }
        }
        guard let rawControl = controlText, !rawControl.isEmpty else {
            throw DebArchiveError.invalidControl("control tar has no control file")
        }
        let fields = parseControl(rawControl)
        guard let package = fields["package"], !package.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DebArchiveError.invalidControl("missing Package field")
        }

        let dataTar = try decompressTarMember(dataMember)
        var payloadFiles: [String: Data] = [:]
        var nativePaths: [String] = []
        var totalJS = 0

        try walkTar(dataTar) { path, size, offset in
            let lower = path.lowercased()

            if lower.hasSuffix(".dylib") ||
                lower.hasSuffix(".so") ||
                lower.contains(".framework/") ||
                lower.contains("/mobilesubstrate/dynamiclibraries/") ||
                lower.contains("/tweakinject/") {
                if nativePaths.count < 128 { nativePaths.append(path) }
                return
            }

            guard isManifestCandidate(lower) || lower.hasSuffix(".js") else { return }
            if lower.hasSuffix(".js") {
                if size > maxJSFileBytes { throw DebArchiveError.payloadTooLarge(path) }
                if totalJS + size > maxTotalJSBytes { throw DebArchiveError.payloadTooLarge(path) }
                totalJS += size
            } else if size > maxManifestBytes {
                // A large unrelated manifest.json should not abort conversion.
                return
            }
            payloadFiles[path] = dataTar.subdata(in: offset..<(offset + size))
        }

        return DebPackageArchive(control: DebControlFields(fields: fields, rawText: rawControl),
                                 payloadFiles: payloadFiles,
                                 nativePaths: nativePaths,
                                 sourceName: sourceName)
    }

    // MARK: - ar container

    private static func parseAr(_ data: Data) throws -> [ArMember] {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, String(bytes: bytes[0..<8], encoding: .ascii) == "!<arch>\n" else {
            throw DebArchiveError.notAnArchive
        }

        var members: [ArMember] = []
        var longNames: [UInt8]?
        var offset = 8

        while offset + 60 <= bytes.count {
            let headerStart = offset
            let headerEnd = offset + 60
            let header = Array(bytes[headerStart..<headerEnd])
            guard header[58] == 0x60, header[59] == 0x0a else {
                throw DebArchiveError.malformedArchive("bad ar member header at byte \(offset)")
            }

            let rawName = asciiString(header[0..<16]).trimmingCharacters(in: .whitespaces)
            let sizeText = asciiString(header[48..<58]).trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText), size >= 0 else {
                throw DebArchiveError.malformedArchive("invalid ar member size for \(rawName)")
            }
            let contentStart = headerEnd
            let contentEnd = contentStart + size
            guard contentEnd <= bytes.count else {
                throw DebArchiveError.malformedArchive("truncated ar member \(rawName)")
            }

            if rawName == "//" {
                longNames = Array(bytes[contentStart..<contentEnd])
                offset = contentEnd + (size % 2)
                continue
            }
            if rawName == "/" || rawName == "/SYM64/" || rawName.isEmpty {
                offset = contentEnd + (size % 2)
                continue
            }

            var name = rawName
            var payloadStart = contentStart

            if rawName.hasPrefix("#1/") {
                // BSD extended filename: the name is stored at the start of the
                // member payload and is included in the member size.
                guard let nameLength = Int(rawName.dropFirst(3)),
                      nameLength > 0,
                      contentStart + nameLength <= contentEnd else {
                    throw DebArchiveError.malformedArchive("invalid BSD long name for \(rawName)")
                }
                let nameBytes = Array(bytes[contentStart..<(contentStart + nameLength)])
                name = String(bytes: nameBytes, encoding: .utf8) ?? String(decoding: nameBytes, as: UTF8.self)
                name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                payloadStart = contentStart + nameLength
            } else if rawName.hasPrefix("/"), rawName.count > 1, let index = Int(rawName.dropFirst()) {
                // GNU ar long-name table reference.
                if let table = longNames, index >= 0, index < table.count {
                    var end = index
                    while end < table.count && table[end] != 0x0a { end += 1 }
                    var nameBytes = Array(table[index..<end])
                    if nameBytes.last == 0x2f { nameBytes.removeLast() } // trailing '/'
                    name = String(bytes: nameBytes, encoding: .utf8) ?? String(decoding: nameBytes, as: UTF8.self)
                    name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                }
            } else if rawName.hasSuffix("/") {
                name = String(rawName.dropLast())
            }

            if payloadStart <= contentEnd {
                members.append(ArMember(name: name, data: Data(bytes[payloadStart..<contentEnd])))
            }
            offset = contentEnd + (size % 2)
        }
        return members
    }

    // MARK: - decompression

    private static func decompressTarMember(_ member: ArMember) throws -> Data {
        let lower = member.name.lowercased()
        var ext = ""
        if let range = lower.range(of: ".tar.") {
            ext = String(lower[range.upperBound...])
        } else if let range = lower.range(of: ".tar") {
            ext = String(lower[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        if ext.isEmpty { return member.data }

        var nsError: NSError?
        let result = AOADebDecompress(member.data, ext, &nsError)
        guard let output = result else {
            throw DebArchiveError.decompressionFailed(nsError?.localizedDescription ?? "unsupported .\(ext) compression")
        }
        return output
    }

    // MARK: - tar stream

    /// Visits regular files in a tar stream. `offset` is relative to `data`.
    /// Paths are normalized and any entry containing `..` is skipped.
    private static func walkTar(_ data: Data, visitor: (String, Int, Int) throws -> Void) throws {
        let bytes = [UInt8](data)
        var offset = 0
        var entryCount = 0
        var pendingLongName: String?
        var pendingPax: [String: String] = [:]

        while offset + 512 <= bytes.count {
            entryCount += 1
            if entryCount > maxTarEntries { throw DebArchiveError.malformedTar("too many entries") }

            let headerStart = offset
            let header = Array(bytes[headerStart..<(headerStart + 512)])
            if header.allSatisfy({ $0 == 0 }) { break }

            let name = cString(header[0..<100])
            let prefix = cString(header[345..<500])
            let typeFlag = header[156]
            let octalSize = parseOctalSize(header[124..<136])

            var paxPath: String?
            var paxSize: Int?
            let pax = pendingPax
            if let paxPathValue = pax["path"], !paxPathValue.isEmpty { paxPath = paxPathValue }
            if let paxSizeValue = pax["size"], let parsed = Int(paxSizeValue), parsed >= 0 { paxSize = parsed }

            let size = paxSize ?? octalSize
            let dataStart = headerStart + 512
            guard size >= 0, dataStart <= bytes.count, size <= bytes.count - dataStart else {
                throw DebArchiveError.malformedTar("entry \(name) extends past end of tar")
            }
            let dataEnd = dataStart + size
            let nextOffset = dataEnd + ((512 - (size % 512)) % 512)
            guard nextOffset <= bytes.count else {
                throw DebArchiveError.malformedTar("truncated entry \(name)")
            }

            switch typeFlag {
            case 0x4c: // 'L' GNU long name
                pendingLongName = cString(Array(bytes[dataStart..<dataEnd]))
                offset = nextOffset
                continue
            case 0x78: // 'x' pax extended header
                pendingPax = parsePax(Array(bytes[dataStart..<dataEnd]))
                offset = nextOffset
                continue
            case 0x67: // 'g' pax global header (not used for path metadata here)
                offset = nextOffset
                continue
            case 0x30, 0x00: // '0' or NUL: regular file
                break
            default:
                pendingLongName = nil
                pendingPax = [:]
                offset = nextOffset
                continue
            }

            let rawPath: String
            if let paxPath = paxPath {
                rawPath = paxPath
            } else if let longName = pendingLongName {
                rawPath = longName
            } else if !prefix.isEmpty {
                rawPath = prefix + "/" + name
            } else {
                rawPath = name
            }

            pendingLongName = nil
            pendingPax = [:]
            offset = nextOffset
            guard let normalized = normalizeTarPath(rawPath) else { continue }
            try visitor(normalized, size, dataStart)
        }
    }

    private static func parsePax(_ bytes: [UInt8]) -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < bytes.count {
            var cursor = index
            while cursor < bytes.count && bytes[cursor] != 0x20 { cursor += 1 }
            guard cursor < bytes.count else { break }
            let lengthBytes = Array(bytes[index..<cursor])
            guard let lengthText = asciiString(lengthBytes).nilIfEmpty,
                  let recordLength = Int(lengthText), recordLength > 0,
                  index + recordLength <= bytes.count else { break }
            let recordStart = cursor + 1
            let recordEnd = index + recordLength - 1 // exclude trailing newline
            if recordEnd >= recordStart {
                let recordBytes = Array(bytes[recordStart..<recordEnd])
                let record = String(bytes: recordBytes, encoding: .utf8) ?? String(decoding: recordBytes, as: UTF8.self)
                if let equals = record.firstIndex(of: "=") {
                    let key = String(record[..<equals])
                    let value = String(record[record.index(after: equals)...])
                    result[key] = value
                }
            }
            index += recordLength
        }
        return result
    }

    private static func normalizeTarPath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        guard !trimmed.isEmpty else { return nil }
        let components = trimmed
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
        guard !components.isEmpty, !components.contains("..") else { return nil }
        return components.joined(separator: "/")
    }

    private static func parseOctalSize(_ slice: ArraySlice<UInt8>) -> Int {
        let array = Array(slice)
        guard let first = array.first else { return 0 }
        if (first & 0x80) != 0 {
            // GNU base-256 encoding, used for very large files.
            var value = 0
            for (index, byte) in array.enumerated() {
                let part = index == 0 ? (byte & 0x7f) : byte
                if value > (Int.max >> 8) { return Int.max }
                value = (value << 8) | Int(part)
            }
            return value
        }
        let text = asciiString(array).trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        guard !text.isEmpty else { return 0 }
        return Int(text, radix: 8) ?? 0
    }

    // MARK: - metadata helpers

    private static func parseControl(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        var currentKey: String?
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let key = currentKey {
                    let continuation = line.trimmingCharacters(in: .whitespaces)
                    fields[key] = (fields[key].map { $0 + "\n" } ?? "") + continuation
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else {
                currentKey = nil
                continue
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                currentKey = nil
                continue
            }
            fields[key] = value
            currentKey = key
        }
        return fields
    }

    private static func isManifestCandidate(_ lowerPath: String) -> Bool {
        lowerPath == "jailed-tweak.json" ||
            lowerPath == "tweak.json" ||
            lowerPath == "manifest.json" ||
            lowerPath == "library/jailedtweaks/manifest.json" ||
            lowerPath == "library/application support/jailedtweaks/manifest.json"
    }

    private static func decodeText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        return nil
    }

    private static func cString(_ slice: ArraySlice<UInt8>) -> String {
        cString(Array(slice))
    }

    private static func cString(_ bytes: [UInt8]) -> String {
        var array = bytes
        if let nul = array.firstIndex(of: 0) { array = Array(array[..<nul]) }
        return String(bytes: array, encoding: .utf8) ?? String(decoding: array, as: UTF8.self)
    }

    private static func asciiString(_ bytes: [UInt8]) -> String {
        String(bytes: bytes, encoding: .ascii) ?? String(decoding: bytes, as: UTF8.self)
    }

    private static func asciiString(_ slice: ArraySlice<UInt8>) -> String {
        asciiString(Array(slice))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
