import Foundation
import LumeKit

/// The skill and the docs, built into the command so that every install has them.
enum Guide {
    static let skill = String(decoding: PackageResources.skill_md, as: UTF8.self)
    private static let docs = [PackageResources.recipes_md, PackageResources.review_md].map { String(decoding: $0, as: UTF8.self) }

    struct Section {
        let title: String
        let level: Int
        let text: String
    }

    /// Every heading with the text under it, including smaller headings.
    static let sections: [Section] = docs.flatMap { doc in
        let lines = doc.components(separatedBy: "\n")
        func level(_ line: String) -> Int? { line.hasPrefix("## ") ? 2 : (line.hasPrefix("### ") ? 3 : nil) }
        return lines.indices.compactMap { start -> Section? in
            guard let size = level(lines[start]) else { return nil }
            let end = lines[(start + 1)...].firstIndex { (level($0) ?? 9) <= size } ?? lines.endIndex
            return Section(title: String(lines[start].dropFirst(size + 1)), level: size,
                           text: lines[start..<end].joined(separator: "\n").trimmingCharacters(in: .newlines))
        }
    }

    static func page(_ topic: String?) throws -> String {
        let topics = sections.filter { $0.level == 2 }.map { "- " + $0.title }.joined(separator: "\n")
        guard let topic, !topic.isEmpty else {
            return body(of: skill) + "\n\n## Topics\n\nAny word from a title works, such as `illume guide ducking`.\n\n" + topics
        }
        if topic == "skill" { return skill.trimmingCharacters(in: .newlines) }
        if topic == "all" { return docs.joined(separator: "\n") }
        // Links inside the docs name a topic without its spaces and punctuation.
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let wanted = plain(topic)
        let found = sections.first { plain($0.title) == wanted } ?? sections.first { !wanted.isEmpty && plain($0.title).contains(wanted) }
        if let found { return found.text }
        let mentions = sections.filter { $0.level == 2 && $0.text.localizedCaseInsensitiveContains(topic) }.map { "- " + $0.title }
        throw Failure(mentions.isEmpty ? "No topic named \(topic). Use one of:\n\(topics)"
                                       : "No topic named \(topic). These mention it:\n\(mentions.joined(separator: "\n"))")
    }

    /// The skill without the header that agents use to choose it.
    private static func body(of skill: String) -> String {
        let parts = skill.components(separatedBy: "\n---\n")
        return parts.dropFirst().joined(separator: "\n---\n").trimmingCharacters(in: .newlines)
    }
}
