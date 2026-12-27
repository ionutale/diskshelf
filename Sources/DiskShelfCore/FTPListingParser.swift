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
    public static func parse(_ text: String, now: Date = Date()) -> [FTPListEntry] {
        var entries: [FTPListEntry] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("total ") { continue }
            if lower.hasPrefix("modify=") || (line.contains(";") && line.split(separator: " ", maxSplits: 1).first?.contains("=") == true) {
                if let entry = parseMLSD(line) {
                    if entry.name != "." && entry.name != ".." { entries.append(entry) }
                }
            } else if let entry = parseUnix(line, now: now) ?? parseDOS(line) {
                if entry.name != "." && entry.name != ".." { entries.append(entry) }
            }
        }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func parseMLSD(_ line: String) -> FTPListEntry? {
        guard let spaceIndex = line.firstIndex(of: " ") else { return nil }
        let factsText = String(line[..<spaceIndex])
        var name = String(line[line.index(after: spaceIndex)...])
        guard !name.isEmpty else { return nil }
        var facts: [String: String] = [:]
        for fact in factsText.split(separator: ";") {
            guard let eq = fact.firstIndex(of: "=") else { continue }
            let key = fact[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = String(fact[fact.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            facts[key] = value
        }
        let typeValue = (facts["type"] ?? "file").lowercased()
        var entryType: EntryType = .file
        var symlinkTarget: String?
        if typeValue == "dir" || typeValue == "cdir" || typeValue == "pdir" {
            entryType = .folder
        } else if typeValue.contains("slink") || typeValue.contains("link") {
            entryType = .symlink
            if let colon = typeValue.firstIndex(of: ":") {
                symlinkTarget = String(typeValue[typeValue.index(after: colon)...])
            }
        }
        if let range = name.range(of: " -> ") {
            if symlinkTarget == nil {
                symlinkTarget = String(name[range.upperBound...])
            }
            name = String(name[..<range.lowerBound])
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
        let isDirectory = parts[2].uppercased() == "<DIR>"
        let size = isDirectory ? 0 : (Int64(parts[2]) ?? 0)
        let name = parts[3]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "MM-dd-yy HH:mm"
        let modified = formatter.date(from: "\(parts[0]) \(parts[1])")
        return FTPListEntry(
            name: name,
            entryType: isDirectory ? .folder : .file,
            size: size,
            modifiedAt: modified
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
        } else {
            guard let year = Int(yearOrTime) else { return nil }
            components.year = year < 70 ? 2000 + year : (year < 100 ? 1900 + year : year)
            components.hour = 0
            components.minute = 0
        }
        return calendar.date(from: components)
    }
}
