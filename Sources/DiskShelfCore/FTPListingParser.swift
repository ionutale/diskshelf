import Foundation

public struct FTPListEntry: Equatable, Sendable, Hashable {
    public var name: String
    public var entryType: EntryType
    public var size: Int64
    public var modifiedAt: Date?
    public var permissions: Int?
    public var symlinkTarget: String?
    public var owner: String?
    public var group: String?

    public init(
        name: String,
        entryType: EntryType,
        size: Int64 = 0,
        modifiedAt: Date? = nil,
        permissions: Int? = nil,
        symlinkTarget: String? = nil,
        owner: String? = nil,
        group: String? = nil
    ) {
        self.name = name
        self.entryType = entryType
        self.size = size
        self.modifiedAt = modifiedAt
        self.permissions = permissions
        self.symlinkTarget = symlinkTarget
        self.owner = owner
        self.group = group
    }
}

public enum FTPListingParser {
    /// Tolerant parser kept for compatibility; use parseStrict for operational listings.
    public static func parse(_ text: String, now: Date = Date()) -> [FTPListEntry] {
        var entries: [FTPListEntry] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !line.isEmpty else { continue }
            if line.lowercased().hasPrefix("total ") { continue }
            guard let entry = parseLine(line, now: now, allowControlEntries: true),
                  isValidEntryName(entry.name) else { continue }
            entries.append(entry)
        }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Parses an FTP listing and throws if any non-header line is malformed or contains an unsafe name.
    public static func parseStrict(_ text: String, now: Date = Date()) throws -> [FTPListEntry] {
        var entries: [FTPListEntry] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !line.isEmpty else { continue }
            if line.lowercased().hasPrefix("total ") { continue }
            if isMLSDControlLine(line) { continue }
            guard let entry = parseLine(line, now: now, allowControlEntries: false) else {
                throw DiskShelfError.ftp("Unparseable FTP listing line: \(line.prefix(120))")
            }
            if entry.name == "." || entry.name == ".." { continue }
            guard isValidEntryName(entry.name) else {
                throw DiskShelfError.ftp("Unsafe FTP entry name in listing: \(entry.name)")
            }
            entries.append(entry)
        }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func isValidEntryName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        for scalar in name.unicodeScalars {
            if scalar.value == 0x2F || scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        return true
    }

    /// Windows/SMB-like FTP servers may treat names as case-insensitive and may normalize Unicode.
    public static func namesCollide(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.precomposedStringWithCanonicalMapping
        let b = rhs.precomposedStringWithCanonicalMapping
        return a.compare(b, options: [.caseInsensitive], range: nil, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    private static func splitMLSDLine(_ line: String) -> (facts: Substring, name: String)? {
        guard let separator = line.range(of: "; ") else { return nil }
        let facts = line[..<separator.lowerBound]
        let name = String(line[separator.upperBound...])
        guard facts.contains("="), !name.isEmpty else { return nil }
        return (facts, name)
    }

    private static func isMLSDControlLine(_ line: String) -> Bool {
        guard let (facts, _) = splitMLSDLine(line) else { return false }
        for fact in facts.split(separator: ";") {
            guard let eq = fact.firstIndex(of: "=") else { continue }
            let key = fact[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard key == "type" else { continue }
            let value = fact[fact.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return value == "cdir" || value == "pdir"
        }
        return false
    }

    private static func parseLine(_ line: String, now: Date, allowControlEntries: Bool) -> FTPListEntry? {
        let lower = line.lowercased()
        if lower.hasPrefix("modify=") || (line.contains(";") && line.split(separator: " ", maxSplits: 1).first?.contains("=") == true) {
            return parseMLSD(line, allowControlEntries: allowControlEntries)
        }
        return parseUnix(line, now: now) ?? parseDOS(line)
    }

    private static func parseMLSD(_ line: String, allowControlEntries: Bool) -> FTPListEntry? {
        guard let (factsSlice, name) = splitMLSDLine(line) else { return nil }
        var facts: [String: String] = [:]
        for fact in factsSlice.split(separator: ";") {
            guard let eq = fact.firstIndex(of: "=") else { continue }
            let key = fact[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = String(fact[fact.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            facts[key] = value
        }
        let rawType = facts["type"] ?? "file"
        let typeValue = rawType.lowercased()
        if typeValue == "cdir" || typeValue == "pdir" {
            return allowControlEntries ? FTPListEntry(name: name, entryType: .folder) : nil
        }
        var entryType: EntryType = .file
        var symlinkTarget: String?
        if typeValue == "dir" {
            entryType = .folder
        } else if typeValue.contains("slink") || typeValue.contains("link") {
            entryType = .symlink
            if let colon = rawType.firstIndex(of: ":") {
                symlinkTarget = String(rawType[rawType.index(after: colon)...])
            }
        }
        var entryName = name
        if entryType == .symlink, let arrow = entryName.range(of: " -> ") {
            let target = String(entryName[arrow.upperBound...])
            if symlinkTarget == nil || symlinkTarget?.isEmpty == true {
                symlinkTarget = target
            }
            entryName = String(entryName[..<arrow.lowerBound])
        }
        let size = Int64(facts["size"] ?? "") ?? 0
        let modified = facts["modify"].flatMap { parseMLSDDate($0) }
        var permissions: Int?
        if let mode = facts["unix.mode"], let value = Int(mode, radix: 8) {
            permissions = value
        }
        let owner = facts["unix.owner"] ?? facts["owner"]
        let group = facts["unix.group"] ?? facts["group"]
        return FTPListEntry(
            name: entryName,
            entryType: entryType,
            size: size,
            modifiedAt: modified,
            permissions: permissions,
            symlinkTarget: symlinkTarget,
            owner: owner,
            group: group
        )
    }

    private static func parseMLSDDate(_ value: String) -> Date? {
        let digits = value.prefix(14)
        guard digits.count == 14, digits.allSatisfy(\.isNumber) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.date(from: String(digits))
    }

    private static func parseUnix(_ line: String, now: Date) -> FTPListEntry? {
        let parts = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 9 else { return nil }
        let permString = parts[0]
        guard let first = permString.first, permString.count >= 10 else { return nil }
        let entryType: EntryType
        switch first {
        case "d": entryType = .folder
        case "l": entryType = .symlink
        case "-": entryType = .file
        default: return nil
        }
        guard let size = Int64(parts[4]) else { return nil }
        let owner = parts[2]
        let group = parts[3]
        let month = parts[5]
        let day = parts[6]
        let yearOrTime = parts[7]
        var name = parts[8]
        var symlinkTarget: String?
        if entryType == .symlink, let range = name.range(of: " -> ") {
            symlinkTarget = String(name[range.upperBound...])
            name = String(name[..<range.lowerBound])
        }
        let modifier = String(permString.dropFirst().prefix(9))
        let permissions = parsePermissionBits(modifier)
        let modified = parseUnixDate(month: month, day: day, yearOrTime: yearOrTime, now: now)
        return FTPListEntry(
            name: name,
            entryType: entryType,
            size: size,
            modifiedAt: modified,
            permissions: permissions,
            symlinkTarget: symlinkTarget,
            owner: owner,
            group: group
        )
    }

    private static func parseDOS(_ line: String) -> FTPListEntry? {
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 4 else { return nil }
        let dateParts = parts[0].split(separator: "-")
        let timeParts = parts[1].split(separator: ":")
        guard dateParts.count == 3, timeParts.count == 2 else { return nil }
        let marker = parts[2].uppercased()
        var name = parts[3].trimmingCharacters(in: .whitespaces)
        var symlinkTarget: String?
        let entryType: EntryType
        var size: Int64 = 0
        if marker == "<DIR>" {
            entryType = .folder
        } else if marker == "<SYMLINK>" || marker == "<JUNCTION>" {
            entryType = .symlink
            if let bracketStart = name.lastIndex(of: "["), name.hasSuffix("]") {
                symlinkTarget = String(name[name.index(after: bracketStart)..<name.index(before: name.endIndex)])
                name = String(name[..<bracketStart]).trimmingCharacters(in: .whitespaces)
            }
        } else {
            guard let parsedSize = Int64(parts[2]) else { return nil }
            entryType = .file
            size = parsedSize
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let normalizedTime = parts[1].uppercased()
        let stampUpper = "\(parts[0]) \(normalizedTime)"
        var modified: Date?
        for format in ["MM-dd-yy hh:mma", "MM-dd-yyyy hh:mma", "MM-dd-yy HH:mm", "MM-dd-yyyy HH:mm"] {
            formatter.dateFormat = format
            if let parsed = formatter.date(from: stampUpper) {
                modified = parsed
                break
            }
        }
        return FTPListEntry(
            name: name,
            entryType: entryType,
            size: size,
            modifiedAt: modified,
            symlinkTarget: symlinkTarget
        )
    }

    private static func parsePermissionBits(_ characters: String) -> Int {
        var mode = 0
        let chars = Array(characters)
        for (index, char) in chars.enumerated() where index < 9 {
            if char == "-" || char == "T" || char == "S" { continue }
            let bit = 8 - index
            mode |= (1 << bit)
        }
        return mode
    }

    private static func parseUnixDate(month: String, day: String, yearOrTime: String, now: Date) -> Date? {
        let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]
        guard let monthNumber = months[String(month.lowercased().prefix(3))], let dayNumber = Int(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        var components = DateComponents()
        components.month = monthNumber
        components.day = dayNumber
        if yearOrTime.contains(":") {
            let timeParts = yearOrTime.split(separator: ":")
            guard timeParts.count == 2, let hour = Int(timeParts[0]), let minute = Int(timeParts[1]) else { return nil }
            let currentYear = calendar.component(.year, from: now)
            components.year = currentYear
            components.hour = hour
            components.minute = minute
            if let parsed = calendar.date(from: components), parsed > now.addingTimeInterval(86_400) {
                components.year = currentYear - 1
            }
        } else {
            guard let year = Int(yearOrTime) else { return nil }
            components.year = year < 70 ? 2000 + year : (year < 100 ? 1900 + year : year)
            components.hour = 0
            components.minute = 0
        }
        return calendar.date(from: components)
    }
}
