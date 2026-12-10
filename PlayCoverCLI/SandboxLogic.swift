import Foundation

enum SandboxValidationError: Error, Equatable {
    case empty
    case reservedDefault
    case invalidCharacters(String)

    var message: String {
        switch self {
        case .empty:
            return "Sandbox name cannot be empty."
        case .reservedDefault:
            return "Sandbox name 'default' is reserved for addressing the unsandboxed primary app instance."
        case .invalidCharacters(let raw):
            return "Invalid sandbox name '\(raw)'. Expected ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ without '..' or path separators."
        }
    }
}

protocol SessionRecordMatchable {
    var pid: Int32 { get }
    var bundleId: String { get }
    var sandbox: String? { get }
}

enum SandboxValidation {
    static let profileSegment = ".pcprofile."

    static func canonicalizeName(
        _ raw: String,
        allowReservedDefault: Bool = false
    ) -> Result<String, SandboxValidationError> {
        guard !raw.isEmpty else {
            return .failure(.empty)
        }
        let canonical = raw.lowercased()
        if !allowReservedDefault && canonical == "default" {
            return .failure(.reservedDefault)
        }
        guard !canonical.contains(".."),
              canonical.count <= 64,
              let first = canonical.unicodeScalars.first,
              isASCIIAlphaNum(first) else {
            return .failure(.invalidCharacters(raw))
        }
        for scalar in canonical.unicodeScalars {
            if isASCIIAlphaNum(scalar) || scalar == "." || scalar == "_" || scalar == "-" {
                continue
            }
            return .failure(.invalidCharacters(raw))
        }
        return .success(canonical)
    }

    static func isValidBundleId(_ bundleId: String) -> Bool {
        guard !bundleId.isEmpty,
              bundleId.count <= 255,
              bundleId != ".",
              bundleId != "..",
              !bundleId.hasPrefix("."),
              !bundleId.hasSuffix("."),
              !bundleId.contains(".."),
              !bundleId.contains("/"),
              !bundleId.contains("\\") else {
            return false
        }
        var hasAlphaNum = false
        for scalar in bundleId.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 0x41 && v <= 0x5A
            let isLower = v >= 0x61 && v <= 0x7A
            let isDigit = v >= 0x30 && v <= 0x39
            if isUpper || isLower || isDigit {
                hasAlphaNum = true
                continue
            }
            if scalar == "." || scalar == "_" || scalar == "-" {
                continue
            }
            return false
        }
        return hasAlphaNum
    }

    static func cloneBundleId(original: String, canonicalName: String) -> String {
        "\(original)\(profileSegment)\(canonicalName)"
    }

    static func validateContainerPath(
        containerURL: URL,
        containersRoot: URL,
        expectedCloneBundleId: String
    ) -> Bool {
        guard isValidBundleId(expectedCloneBundleId),
              expectedCloneBundleId.contains(profileSegment) else {
            return false
        }
        let stdContainer = containerURL.standardizedFileURL
        let stdRoot = containersRoot.standardizedFileURL
        guard stdContainer.deletingLastPathComponent().path == stdRoot.path,
              stdContainer.lastPathComponent == expectedCloneBundleId else {
            return false
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: stdContainer.path) {
            let values = try? stdContainer.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                return false
            }
            let dataURL = stdContainer.appendingPathComponent("Data", isDirectory: true)
            if fm.fileExists(atPath: dataURL.path) {
                let dataValues = try? dataURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                if dataValues?.isSymbolicLink == true {
                    return false
                }
            }
        }
        return true
    }

    static func isExecutablePathInsideApp(executablePath: String, appPrefix: String) -> Bool {
        guard !executablePath.isEmpty, !appPrefix.isEmpty else { return false }
        let resolvedExec = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPrefix = URL(fileURLWithPath: appPrefix).resolvingSymlinksInPath().standardizedFileURL.path
        let boundedPrefix = resolvedPrefix.hasSuffix("/") ? resolvedPrefix : resolvedPrefix + "/"
        return resolvedExec.hasPrefix(boundedPrefix) || resolvedExec == resolvedPrefix
    }

    private static func isASCIIAlphaNum(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39) ||
            (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }
}

struct SandboxMeta: Codable, Equatable {
    var schemaVersion: Int
    var name: String
    var bundleId: String
    var cloneBundleId: String
    var idfvUUID: String
    var spoofBundleId: Bool
    var baseAppFingerprint: String
    var createdAt: String
    var lastLaunchedAt: String

    func toDictionary() -> [String: Any] {
        [
            "schemaVersion": schemaVersion,
            "name": name,
            "bundleId": bundleId,
            "cloneBundleId": cloneBundleId,
            "idfvUUID": idfvUUID,
            "spoofBundleId": spoofBundleId,
            "baseAppFingerprint": baseAppFingerprint,
            "createdAt": createdAt,
            "lastLaunchedAt": lastLaunchedAt
        ]
    }
}

enum SessionFilter {
    static func parseFilterSandbox(_ raw: String?) -> Result<String?, SandboxValidationError> {
        guard let raw, !raw.isEmpty else {
            return .success(nil)
        }
        switch SandboxValidation.canonicalizeName(raw, allowReservedDefault: true) {
        case .success(let canonical):
            return .success(canonical)
        case .failure(let error):
            return .failure(error)
        }
    }

    static func filter<T: SessionRecordMatchable>(
        records: [T],
        bundleId: String?,
        sandbox: String?,
        pid: Int32?
    ) -> [T] {
        var result = records
        if let pid {
            result = result.filter { $0.pid == pid }
        }
        if let bundleId, !bundleId.isEmpty {
            result = result.filter { $0.bundleId == bundleId }
        }
        if let sandbox, !sandbox.isEmpty {
            let canonical = sandbox.lowercased()
            if canonical == "default" {
                result = result.filter { ($0.sandbox ?? "").isEmpty }
            } else {
                result = result.filter { $0.sandbox?.lowercased() == canonical }
            }
        }
        return result
    }
}
