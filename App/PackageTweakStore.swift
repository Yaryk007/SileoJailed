import Combine
import Foundation

/// A `.deb` package that was converted into a JavaScriptCore tweak and saved
/// in the app's Documents directory. The saved `.js` is generated from the
/// package's JavaScript entry point (and optional `jailed-tweak.json`).
struct PackageTweak: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var version: String
    var author: String
    var summary: String
    var sourceName: String
    var entryPath: String
    var scriptFile: String
    var convertedAt: Date

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }

    var subtitle: String {
        var parts: [String] = []
        if !version.isEmpty { parts.append("v\(version)") }
        if !author.isEmpty { parts.append(author) }
        return parts.joined(separator: " · ")
    }
}

enum PackageTweakError: LocalizedError {
    case nativePayloadUnsupported([String])
    case noJavaScriptPayload
    case ambiguousEntry([String])
    case missingEntry(String)
    case invalidManifest(String)
    case invalidScript(String)
    case readFailed(String)
    case storageFailed(String)
    case missingScript(String)
    case runtimeUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .nativePayloadUnsupported(let paths):
            let examples = paths.prefix(3).joined(separator: ", ")
            let more = paths.count > 3 ? " (+\(paths.count - 3) more)" : ""
            return "This .deb contains a native tweak payload (\(examples)\(more)). Native dylibs/Mach-O code require SPTM/AMFI/code-injection bypass and cannot be converted to JavaScript. Only packages that ship JavaScript tweak sources for SileoJailed can run."
        case .noJavaScriptPayload:
            return "No JavaScript tweak payload was found. A convertible .deb must contain a .js entry point (for example Library/JailedTweaks/main.js), optionally selected by jailed-tweak.json. Native dylib packages cannot be converted."
        case .ambiguousEntry(let paths):
            let list = paths.prefix(6).joined(separator: ", ")
            let more = paths.count > 6 ? " (+\(paths.count - 6) more)" : ""
            return "The package has several JavaScript files but no entry point. Add a jailed-tweak.json with an \"entry\" field. Files: \(list)\(more)."
        case .missingEntry(let path):
            return "The manifest entry \"\(path)\" does not match a .js file in the package."
        case .invalidManifest(let detail):
            return "Invalid jailed-tweak.json: \(detail)"
        case .invalidScript(let path):
            return "JavaScript file is not valid UTF-8: \(path)"
        case .readFailed(let detail):
            return "Could not read the .deb file: \(detail)"
        case .storageFailed(let detail):
            return "Could not save the converted tweak: \(detail)"
        case .missingScript(let detail):
            return "The converted JavaScript file is missing: \(detail)"
        case .runtimeUnavailable(let detail):
            return detail
        }
    }
}

/// Converts JavaScript-capable `.deb` packages into `.js` tweaks under
/// `Documents/JailedTweaks`, keeps their metadata in `index.json`, and applies
/// them through `JailedTweakEngine`.
///
/// This is deliberately not a general native-tweak loader. Packages carrying
/// dylibs/MobileSubstrate payloads are rejected with a clear explanation.
final class PackageTweakStore: ObservableObject {
    static let shared = PackageTweakStore()
    static let didChangeNotification = Notification.Name("SileoJailedPackageTweaksChanged")

    @Published private(set) var tweaks: [PackageTweak] = []

    private let lock = NSRecursiveLock()
    private var records: [PackageTweak] = []
    private let directoryURL: URL
    private let indexURL: URL

    private init() {
        let fileManager = FileManager.default
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Documents", isDirectory: true)
        let directory = documents.appendingPathComponent("JailedTweaks", isDirectory: true)
        self.directoryURL = directory
        self.indexURL = directory.appendingPathComponent("index.json")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        self.records = Self.loadRecords(from: indexURL)
        self.tweaks = Self.sorted(records)
    }

    // MARK: - Public API

    /// Imports a `.deb` from disk. Call from any queue. Completion/state
    /// publication happens on the main queue. The original file is deleted
    /// only when `removeSource` is true and conversion succeeds.
    @discardableResult
    func importDeb(from url: URL, removeSource: Bool = false, announce: Bool = true) throws -> PackageTweak {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PackageTweakError.readFailed(error.localizedDescription)
        }
        let tweak = try convert(data: data, sourceName: url.lastPathComponent, announce: announce)
        if removeSource {
            try? FileManager.default.removeItem(at: url)
        }
        return tweak
    }

    /// Converts package bytes into a saved `.js` tweak. Call from any queue.
    @discardableResult
    func convert(data: Data, sourceName: String, announce: Bool = true) throws -> PackageTweak {
        let archive = try DebArchive.parse(data: data, sourceName: sourceName)

        if !archive.nativePaths.isEmpty {
            throw PackageTweakError.nativePayloadUnsupported(archive.nativePaths)
        }

        let manifest = try parseManifest(from: archive)
        let jsFiles = archive.payloadFiles.filter { $0.key.lowercased().hasSuffix(".js") }
        guard !jsFiles.isEmpty else {
            throw PackageTweakError.noJavaScriptPayload
        }

        var decodedScripts: [String: String] = [:]
        for (path, data) in jsFiles {
            guard let text = String(data: data, encoding: .utf8) else {
                throw PackageTweakError.invalidScript(path)
            }
            decodedScripts[path] = text
        }

        let entryPath: String
        if let requested = manifest?.entry, !requested.isEmpty {
            guard let resolved = resolveEntry(requested, in: decodedScripts) else {
                throw PackageTweakError.missingEntry(requested)
            }
            entryPath = resolved
        } else if let resolved = chooseDefaultEntry(in: decodedScripts) {
            entryPath = resolved
        } else {
            throw PackageTweakError.ambiguousEntry(decodedScripts.keys.sorted())
        }

        let entryScript = decodedScripts[entryPath] ?? ""

        let packageID = archive.packageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let manifestName = manifest?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String
        if let manifestName = manifestName, !manifestName.isEmpty {
            displayName = manifestName
        } else {
            displayName = archive.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let version = manifest?.version?.nilIfEmpty ?? archive.version
        let author = manifest?.author?.nilIfEmpty ?? archive.author
        let summary = manifest?.description?.nilIfEmpty ?? archive.summary

        let finalScript = Self.buildFinalScript(archive: archive,
                                                packageID: packageID,
                                                displayName: displayName,
                                                version: version,
                                                author: author,
                                                summary: summary,
                                                entryPath: entryPath,
                                                entryScript: entryScript)

        let fileManager = FileManager.default
        let directory = directoryURL
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw PackageTweakError.storageFailed(error.localizedDescription)
        }

        let safeID = Self.safeFilename(packageID)
        let scriptFile = "\(safeID).js"
        let scriptURL = directory.appendingPathComponent(scriptFile)
        do {
            try finalScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        } catch {
            throw PackageTweakError.storageFailed(error.localizedDescription)
        }

        let record = PackageTweak(id: packageID,
                                  name: displayName,
                                  version: version,
                                  author: author,
                                  summary: summary,
                                  sourceName: sourceName,
                                  entryPath: entryPath,
                                  scriptFile: scriptFile,
                                  convertedAt: Date())

        lock.lock()
        var updated = records
        // Remove the old generated file if the same package previously used a
        // different safe filename (normally identical, but package IDs can
        // change punctuation/case).
        if let old = updated.first(where: { $0.id == packageID }), old.scriptFile != scriptFile {
            try? fileManager.removeItem(at: directory.appendingPathComponent((old.scriptFile as NSString).lastPathComponent))
        }
        updated.removeAll { $0.id == packageID }
        updated.append(record)
        do {
            try Self.saveRecords(updated, to: indexURL)
        } catch {
            lock.unlock()
            throw PackageTweakError.storageFailed(error.localizedDescription)
        }
        records = updated
        lock.unlock()

        publish(updated, announce: announce, message: "Converted \(record.displayName) to \(scriptFile)")
        return record
    }

    func script(for tweak: PackageTweak) throws -> String {
        let url = directoryURL.appendingPathComponent((tweak.scriptFile as NSString).lastPathComponent)
        guard let script = try? String(contentsOf: url, encoding: .utf8), !script.isEmpty else {
            throw PackageTweakError.missingScript(url.lastPathComponent)
        }
        return script
    }

    func scriptURL(for tweak: PackageTweak) -> URL {
        directoryURL.appendingPathComponent((tweak.scriptFile as NSString).lastPathComponent)
    }

    /// Applies a converted tweak asynchronously. `completion` is called on the
    /// main queue.
    func apply(_ tweak: PackageTweak, completion: @escaping (Bool, String) -> Void) {
        guard AccessController.shared.isReady else {
            let message = "Terminus access is still preparing. Wait for the Access ready status, then apply again."
            DispatchQueue.main.async { completion(false, message) }
            return
        }
        let script: String
        do {
            script = try self.script(for: tweak)
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { completion(false, message) }
            return
        }
        JailedTweakEngineRun(tweak.id, tweak.displayName, script) { ok, message in
            completion(ok, message)
        }
    }

    /// Synchronous apply for background queues (download install queue).
    @discardableResult
    func applySync(_ tweak: PackageTweak) throws -> String {
        guard AccessController.shared.isReady else {
            throw PackageTweakError.runtimeUnavailable("Terminus access is not ready yet. Open the Tweaks tab, wait for Access ready, then apply the converted package tweak from Package Tweaks.")
        }
        let script = try self.script(for: tweak)
        var message: NSString?
        let ok = JailedTweakEngineRunSync(tweak.id, tweak.displayName, script, &message)
        if !ok {
            throw PackageTweakError.runtimeUnavailable((message as String?) ?? "Tweak execution failed")
        }
        return (message as String?) ?? "Applied"
    }

    func stop(_ tweak: PackageTweak) {
        JailedTweakEngineStop(tweak.id)
    }

    func remove(_ tweak: PackageTweak, announce: Bool = true) {
        JailedTweakEngineStop(tweak.id)
        let fileManager = FileManager.default
        let scriptURL = directoryURL.appendingPathComponent((tweak.scriptFile as NSString).lastPathComponent)

        lock.lock()
        let updated = records.filter { $0.id != tweak.id }
        try? fileManager.removeItem(at: scriptURL)
        try? Self.saveRecords(updated, to: indexURL)
        records = updated
        lock.unlock()

        publish(updated, announce: announce, message: "Removed \(tweak.displayName)")
    }

    // MARK: - Conversion helpers

    private struct Manifest {
        var entry: String?
        var name: String?
        var version: String?
        var author: String?
        var description: String?
    }

    private func parseManifest(from archive: DebPackageArchive) throws -> Manifest? {
        let candidates = archive.payloadFiles.keys
            .filter { Self.isManifestPath($0) }
            .sorted { Self.manifestPriority($0) < Self.manifestPriority($1) }
        for path in candidates {
            guard let data = archive.payloadFiles[path] else { continue }
            let rawObject = try? JSONSerialization.jsonObject(with: data)
            guard let object = rawObject as? [String: Any] else {
                if Self.isStrongManifestPath(path) {
                    throw PackageTweakError.invalidManifest("\(path) is not a JSON object")
                }
                continue
            }
            let entry = Self.manifestString(object, keys: ["entry", "main"])
            let name = Self.manifestString(object, keys: ["name", "title"])
            let version = Self.manifestString(object, keys: ["version"])
            let author = Self.manifestString(object, keys: ["author", "maintainer"])
            let description = Self.manifestString(object, keys: ["description", "summary"])
            let hasEntry = !(entry ?? "").isEmpty
            // A generic manifest.json is ignored unless it actually declares
            // an entry point. jailed-tweak.json / tweak.json are explicit.
            if !hasEntry && !Self.isStrongManifestPath(path) && name == nil {
                continue
            }
            return Manifest(entry: entry, name: name, version: version,
                            author: author, description: description)
        }
        return nil
    }

    private static func manifestString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func isStrongManifestPath(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return name == "jailed-tweak.json" || name == "tweak.json"
    }

    private static func isManifestPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        return isStrongManifestPath(lower) ||
            name == "manifest.json" && (lower == "manifest.json" || lower.contains("jailedtweaks"))
    }

    private static func manifestPriority(_ path: String) -> Int {
        let lower = path.lowercased()
        if lower.contains("jailedtweaks") && lower.hasSuffix("jailed-tweak.json") { return 0 }
        if lower.hasSuffix("jailed-tweak.json") { return 1 }
        if lower.contains("jailedtweaks") && lower.hasSuffix("tweak.json") { return 2 }
        if lower.hasSuffix("tweak.json") { return 3 }
        if lower.contains("jailedtweaks") { return 4 }
        return 5
    }

    private func resolveEntry(_ requested: String, in scripts: [String: String]) -> String? {
        let normalized = Self.normalizeArchivePath(requested)
        guard !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()
        if let exact = scripts.keys.first(where: { $0.lowercased() == lower }) {
            return exact
        }
        let suffixMatches = scripts.keys.filter { $0.lowercased().hasSuffix("/" + lower) }
        if suffixMatches.count == 1 { return suffixMatches.first }
        return nil
    }

    private func chooseDefaultEntry(in scripts: [String: String]) -> String? {
        let preferredNames = ["main.js", "tweak.js", "index.js", "jailed.js", "jailedtweak.js"]
        let preferred = scripts.keys.filter { path in
            preferredNames.contains((path as NSString).lastPathComponent.lowercased())
        }
        if preferred.count == 1 { return preferred.first }
        if preferred.count > 1 {
            let jailed = preferred.filter { $0.lowercased().contains("jailedtweak") }
            if jailed.count == 1 { return jailed.first }
            let shortest = jailed.isEmpty ? preferred : jailed
            return shortest.sorted { $0.count < $1.count }.first
        }
        if scripts.count == 1 { return scripts.keys.first }
        return nil
    }

    private static func normalizeArchivePath(_ path: String) -> String {
        let parts = path
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." }
        guard !parts.contains("..") else { return "" }
        return parts.joined(separator: "/")
    }

    private static func buildFinalScript(archive: DebPackageArchive,
                                         packageID: String,
                                         displayName: String,
                                         version: String,
                                         author: String,
                                         summary: String,
                                         entryPath: String,
                                         entryScript: String) -> String {
        let metadata: [String: Any] = [
            "id": packageID,
            "name": displayName,
            "version": version,
            "author": author,
            "description": summary,
            "entry": entryPath,
            "source": archive.sourceName
        ]
        let metaData = (try? JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])) ?? Data("{}".utf8)
        let metaJSON = String(data: metaData, encoding: .utf8) ?? "{}"
        let params = Self.parameterDeclarations(from: entryScript)
        let header = """
        // Generated by SileoJailed from \(archive.sourceName)
        // Debian package: \(packageID) \(version)
        // Entry: \(entryPath)
        // This is a converted JavaScript/RemoteCall tweak, not a native dylib.
        (function () {
        var tweak = \(metaJSON);
        var console = {
          log: function () { log(Array.prototype.slice.call(arguments).map(String).join(" ")); },
          warn: function () { log("WARN: " + Array.prototype.slice.call(arguments).map(String).join(" ")); },
          error: function () { log("ERROR: " + Array.prototype.slice.call(arguments).map(String).join(" ")); }
        };
        """
        var pieces = [header]
        if !params.isEmpty {
            pieces.append("// @param defaults (overridable through r_pref_* settings)")
            pieces.append(params.joined(separator: "\n"))
        }
        pieces.append("// --- package JavaScript entry ---")
        pieces.append(entryScript)
        pieces.append("})();")
        pieces.append("//# sourceURL=jailedtweak://\(packageID)/\(entryPath)")
        return pieces.joined(separator: "\n") + "\n"
    }

    /// Parses Cyanide/RepoTweaks-style `// @param: type | name | label | default`
    /// comments and injects safe `var` declarations. QuickLoader-style scripts
    /// can additionally use the host `r_pref_num/str/bool` helpers.
    private static func parameterDeclarations(from script: String) -> [String] {
        var declarations: [String] = []
        var seen = Set<String>()
        for rawLine in script.components(separatedBy: .newlines) {
            guard rawLine.contains("@param:") else { continue }
            let parts = rawLine.components(separatedBy: "|").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count >= 4,
                  let typeRange = parts[0].range(of: "@param:") else { continue }
            let type = parts[0][typeRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let name = parts[1]
            let defaultValue = parts[3]
            guard isValidIdentifier(name), !seen.contains(name) else { continue }

            let literal: String
            switch type {
            case "switch":
                let lower = defaultValue.lowercased()
                literal = (lower == "true" || lower == "yes" || lower == "1") ? "true" : "false"
            case "slider", "number":
                if let number = Double(defaultValue), number.isFinite {
                    literal = String(number)
                } else {
                    literal = "0"
                }
            case "text", "color":
                literal = jsStringLiteral(defaultValue)
            default:
                continue
            }
            seen.insert(name)
            declarations.append("var \(name) = \(literal);")
        }
        return declarations
    }

    private static func isValidIdentifier(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z_$][A-Za-z0-9_$]*$", options: .regularExpression) != nil
    }

    private static func jsStringLiteral(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        result += "\""
        return result
    }

    // MARK: - Persistence

    private static func safeFilename(_ value: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var result = ""
        for character in value {
            result.append(allowed.contains(character) ? character : "_")
        }
        while result.hasPrefix(".") { result.removeFirst() }
        if result.isEmpty { result = "tweak" }
        if result.count > 120 { result = String(result.prefix(120)) }
        return result
    }

    private static func loadRecords(from url: URL) -> [PackageTweak] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PackageTweak].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveRecords(_ records: [PackageTweak], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records)
        try data.write(to: url, options: .atomic)
    }

    private static func sorted(_ records: [PackageTweak]) -> [PackageTweak] {
        records.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private func publish(_ records: [PackageTweak], announce: Bool, message: String) {
        let sorted = Self.sorted(records)
        if Thread.isMainThread {
            self.tweaks = sorted
            if announce { L1ghtLog.shared.append("Package Tweaks: \(message)") }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.tweaks = sorted
                if announce { L1ghtLog.shared.append("Package Tweaks: \(message)") }
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
