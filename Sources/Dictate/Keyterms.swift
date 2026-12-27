import Foundation
import NaturalLanguage

struct Keyterms {
    private static let token = try! NSRegularExpression(pattern: #"[\p{L}][\p{L}\p{M}0-9]*(?:[-_.][\p{L}0-9]+)*"#)
    private static let sensitive = try! NSRegularExpression(
        pattern: #"(?i)(password|passphrase|secret|api[ _-]?key|bearer|access[ _-]?token|authorization|private[ _-]?key|sk[-_]|gh[pousr]_|github_pat_|https?://|@|[a-f0-9]{16,})"#
    )
    private static let common = Set("""
        a all an and app apps are as at back be button by cancel chat click close code copy create
        date default delete desktop dictation document done download edit email empty enter error export
        file files find folder for format from general get go help here history home how i if image import
        in input insert is it its last left library line link list mac menu message more name new next no
        not now of off on one open or other out page paste preferences preview previous project recent
        reply right save screen search select send settings share show sign space start status stop system
        tab text that the their there these this time title to tools type untitled up use user view we
        what when where which will window with workspace write you your
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private var scores: [String: (spelling: String, rank: Int)] = [:]
    private var personal = [String]()
    private var reserved = Set<String>()
    private var remainingBytes = 1000
    private(set) var skipped = 0

    init(dictionary: String = "") {
        for line in dictionary.split(whereSeparator: \.isNewline) {
            let term = line.trimmingCharacters(in: .whitespaces)
            guard !term.isEmpty, reserved.insert(term.lowercased()).inserted else { continue }
            guard personal.count < 50, term.count <= 36, term.utf8.count <= remainingBytes else {
                skipped += 1
                continue
            }
            personal.append(term)
            remainingBytes -= term.utf8.count
        }
    }

    mutating func add(_ raw: String) {
        // Never submit full window text. Skip entire lines with common credential markers.
        let clean = raw.prefix(24000).split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let string = String(line)
            let range = NSRange(string.startIndex..., in: string)
            return Self.sensitive.firstMatch(in: string, range: range) == nil ? string : nil
        }.joined(separator: "\n")
        guard !clean.isEmpty else { return }

        let content = clean as NSString
        for match in Self.token.matches(in: clean, range: NSRange(location: 0, length: content.length)) {
            let word = content.substring(with: match.range)
            let lower = word.lowercased()
            guard (2...32).contains(word.count), !Self.common.contains(lower),
                  word.filter(\.isNumber).count <= 4 else { continue }
            let capitals = word.filter(\.isUppercase).count
            let compound = word.contains(where: { "_-.".contains($0) || $0.isNumber })
            guard word.count <= 20 || capitals < 5 else { continue }
            if compound || capitals >= 2 || word.dropFirst().contains(where: \.isUppercase) {
                put(word, 9)
            } else if capitals == 1 || lower.unicodeScalars.contains(where: { !$0.isASCII }) {
                put(word, 5)
            } else if word.count >= 10 {
                put(word, 2)
            }
        }

        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = clean
        tagger.enumerateTags(in: clean.startIndex..<clean.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, range in
            if tag == .personalName || tag == .organizationName || tag == .placeName {
                let name = String(clean[range])
                if (3...36).contains(name.count), name.split(separator: " ").count <= 4,
                   name.allSatisfy({ $0.isLetter || " -'".contains($0) }),
                   !Self.common.contains(name.lowercased()) {
                    put(name, 10)
                }
            }
            return true
        }
    }

    private mutating func put(_ word: String, _ rank: Int) {
        let key = word.lowercased()
        if let previous = scores[key], previous.rank >= rank { return }
        scores[key] = (word, rank)
    }

    mutating func merge(_ other: Self) {
        for term in other.scores.values { put(term.spelling, term.rank) }
    }

    var list: [String] {
        let sorted = scores.values.sorted {
            if $0.rank != $1.rank { return $0.rank > $1.rank }
            return $0.spelling < $1.spelling
        }
        var result = [String]()
        var budget = remainingBytes
        for candidate in sorted where candidate.spelling.utf8.count <= budget {
            if result.count + personal.count == 50 { break }
            guard !reserved.contains(candidate.spelling.lowercased()) else { continue }
            result.append(candidate.spelling)
            budget -= candidate.spelling.utf8.count
        }
        return result + personal
    }
}
