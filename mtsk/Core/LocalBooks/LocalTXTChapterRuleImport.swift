import Foundation

struct LocalTXTChapterRuleImport: Identifiable {
    struct Rule: Identifiable {
        let id = UUID()
        let name: String
        let pattern: String
        let replacement: String
        let example: String?
    }

    let id = UUID()
    let rules: [Rule]
    let skippedCount: Int

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= ReaderFilterURLImporter.maxPayloadBytes else {
            throw LocalBookImportError.invalid("规则文件过大。")
        }
        let json = try JSONSerialization.jsonObject(with: data)
        let items = (json as? [Any]) ?? [json]
        let rules = items.compactMap { item -> Rule? in
            guard let entry = item as? [String: Any], entry["enable"] as? Bool != false else { return nil }
            let rawPattern = (entry["rule"] as? String).flatMap {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
            } ?? (entry["pattern"] as? String)
            guard let pattern = rawPattern, !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  pattern.utf16.count <= 1024,
                  (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])) != nil else { return nil }
            let replacement = entry["replacement"] as? String ?? ""
            guard replacement.utf16.count <= 1024 else { return nil }
            let example = (entry["example"] as? String)?.nonEmptySingleLine
            return Rule(name: (entry["name"] as? String)?.nonEmptySingleLine ?? pattern,
                        pattern: pattern, replacement: replacement, example: example)
        }
        guard !rules.isEmpty else { throw LocalBookImportError.invalid("文件中没有可用的 Legado TXT 目录规则。") }
        return Self(rules: rules, skippedCount: items.count - rules.count)
    }
}
