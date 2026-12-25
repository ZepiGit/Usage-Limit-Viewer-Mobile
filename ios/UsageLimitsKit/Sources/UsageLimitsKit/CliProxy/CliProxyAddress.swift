import Foundation

public enum CliProxyAddressError: String, Error, Sendable, CaseIterable {
    case empty, invalid, insecure, credentials
}

/// The address of a CLIProxyAPI server, as `shared/test-vectors/cliproxy-address.json` reads it.
///
/// Works on the characters rather than with `URL`, whose parsing differs between Foundation
/// versions and from Android's. A value exists only for an address that passed every rule, so
/// whoever holds one can send to it. Parsing a `base` again gives the same `base`.
public struct CliProxyAddress: Sendable, Hashable {
    /// `https://host[:port][/prefix]`, without a trailing slash.
    public let base: String

    private init(base: String) {
        self.base = base
    }

    public static func parse(_ input: String) -> Result<CliProxyAddress, CliProxyAddressError> {
        // Scalars, not Characters: CR LF is one Character, and a combining mark hides in one.
        var trimmed = input[...].unicodeScalars
        while let first = trimmed.first, isTrimmed(first) { trimmed.removeFirst() }
        while let last = trimmed.last, isTrimmed(last) { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return .failure(.empty) }

        let kept = trimmed.prefix { $0 != "#" && $0 != "?" }
        // The printable ASCII range leaves out whitespace, control characters and all the rest.
        guard !kept.isEmpty, kept.allSatisfy({ ("!"..."~").contains($0) && $0 != "\\" }) else {
            return .failure(.invalid)
        }
        var text = ""
        text.unicodeScalars.append(contentsOf: kept)

        let rest: Substring
        if let separator = text.range(of: "://") {
            switch text[..<separator.lowerBound].lowercased() {
            case "https": rest = text[separator.upperBound...]
            case "http": return .failure(.insecure)
            default: return .failure(.invalid)
            }
        } else {
            let lowered = text.lowercased()
            guard !lowered.hasPrefix("http:"), !lowered.hasPrefix("https:") else {
                return .failure(.invalid)
            }
            rest = text[...]
        }

        let authority = rest.prefix { $0 != "/" }
        guard !authority.contains("@") else { return .failure(.credentials) }
        guard let origin = Self.origin(authority), let prefix = Self.prefix(rest.dropFirst(authority.count)) else {
            return .failure(.invalid)
        }
        return .success(CliProxyAddress(base: "https://" + origin + prefix))
    }

    private static func isTrimmed(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
    }

    // MARK: Host and port

    private static func origin(_ authority: Substring) -> String? {
        let host: String
        let afterHost: Substring
        if authority.hasPrefix("[") {
            guard let end = authority.firstIndex(of: "]") else { return nil }
            let address = authority[..<end].dropFirst().lowercased()
            guard isIPv6(address) else { return nil }
            host = "[" + address + "]"
            afterHost = authority[end...].dropFirst()
        } else {
            let name = authority.prefix { $0 != ":" }
            host = name.lowercased()
            guard isHostName(host) else { return nil }
            afterHost = authority[name.endIndex...]
        }

        guard !afterHost.isEmpty else { return host }
        let digits = afterHost.dropFirst()
        guard afterHost.first == ":", (1...5).contains(digits.count), digits.allSatisfy(isDigit),
              let port = Int(digits), (1...65_535).contains(port)
        else { return nil }
        return port == 443 ? host : "\(host):\(port)"
    }

    private static func isHostName(_ host: String) -> Bool {
        guard host.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy(isLabel), let last = labels.last else { return false }
        // A resolver may read such a name as a number, and so as an address nobody typed.
        guard last.allSatisfy(isDigit) || last.hasPrefix("0x") else { return true }
        return labels.count == 4 && labels.allSatisfy(isIPv4Number)
    }

    private static func isLabel(_ label: Substring) -> Bool {
        (1...63).contains(label.count) && label.first != "-" && label.last != "-"
            && label.allSatisfy { ("a"..."z").contains($0) || isDigit($0) || $0 == "-" }
    }

    private static func isIPv4Number(_ label: Substring) -> Bool {
        guard label.count <= 3, label.allSatisfy(isDigit), let value = Int(label), value <= 255 else { return false }
        return label.count == 1 || label.first != "0"
    }

    private static func isIPv6(_ address: String) -> Bool {
        let sides = address.components(separatedBy: "::")
        let groups = sides.flatMap { side -> [String] in
            side.isEmpty && sides.count > 1 ? [] : side.components(separatedBy: ":")
        }
        let wellFormed = groups.allSatisfy { group in
            (1...4).contains(group.count) && group.allSatisfy { isDigit($0) || ("a"..."f").contains($0) }
        }
        guard wellFormed else { return false }
        switch sides.count {
        case 1: return groups.count == 8
        case 2: return groups.count <= 7
        default: return false
        }
    }

    private static func isDigit(_ character: Character) -> Bool {
        ("0"..."9").contains(character)
    }

    // MARK: Path

    /// What a reverse proxy puts before the management path, or nil if it is not usable.
    private static func prefix(_ path: Substring) -> String? {
        let segments = path.split(separator: "/")
        let lowered = segments.map { $0.lowercased() }
        let cut = lowered.indices.first { index in
            if lowered[index] == "management.html" { return true }
            return (lowered[index] == "v0" || lowered[index] == "v8")
                && index + 1 < lowered.count && lowered[index + 1] == "management"
        }
        let kept = segments[..<(cut ?? segments.endIndex)]
        guard kept.allSatisfy(isPrefixSegment) else { return nil }
        return kept.map { "/\($0)" }.joined()
    }

    private static func isPrefixSegment(_ segment: Substring) -> Bool {
        segment != "." && segment != ".." && segment.allSatisfy { character in
            ("a"..."z").contains(character) || ("A"..."Z").contains(character) || isDigit(character)
                || character == "." || character == "_" || character == "~" || character == "-"
        }
    }
}
