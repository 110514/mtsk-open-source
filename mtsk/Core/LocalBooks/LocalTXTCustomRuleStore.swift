import Combine
import Foundation

struct LocalTXTCustomChapterRule: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var pattern: String
    var replacement: String
    var example: String?
    var isEnabled: Bool

    init(
        id: String = "custom.\(UUID().uuidString)",
        name: String,
        pattern: String,
        replacement: String = "",
        example: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.replacement = replacement
        self.example = example
        self.isEnabled = isEnabled
    }

    var toChapterRule: LocalTXTChapterRule {
        LocalTXTChapterRule(
            id: id,
            name: name,
            example: example ?? pattern,
            pattern: pattern,
            replacement: replacement,
            priority: 0.92,
            isAutoDetectable: isEnabled
        )
    }
}

@MainActor
final class LocalTXTCustomRuleStore: ObservableObject {
    static let shared = LocalTXTCustomRuleStore()
    nonisolated static let storageKey = "local.txt.customChapterRules.v1"

    private let defaults: UserDefaults
    @Published private(set) var rules: [LocalTXTCustomChapterRule]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.rules = Self.loadStoredRules(from: defaults)
    }

    nonisolated static func loadStoredRules(from defaults: UserDefaults = .standard) -> [LocalTXTCustomChapterRule] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([LocalTXTCustomChapterRule].self, from: data) else {
            return []
        }
        return decoded
    }

    nonisolated static func effectiveRuleCatalog(
        customRules: [LocalTXTCustomChapterRule]? = nil,
        defaults: UserDefaults = .standard
    ) -> [LocalTXTChapterRule] {
        let source = customRules ?? loadStoredRules(from: defaults)
        var seen = Set<String>()
        var catalog: [LocalTXTChapterRule] = []

        for rule in source where rule.isEnabled {
            let trimmed = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  rule.pattern.utf16.count <= 1024,
                  rule.replacement.utf16.count <= 1024 else {
                continue
            }
            let key = "\(rule.pattern)\u{0}\(rule.replacement)"
            if seen.insert(key).inserted {
                catalog.append(rule.toChapterRule)
            }
        }

        for preset in LocalTXTChapterRuleSet.presets {
            let key = "\(preset.pattern)\u{0}\(preset.replacement)"
            if seen.insert(key).inserted {
                catalog.append(preset)
            }
        }
        return catalog
    }

    func matchingRule(pattern: String, replacement: String = "") -> LocalTXTCustomChapterRule? {
        rules.first { $0.pattern == pattern && $0.replacement == replacement }
    }

    @discardableResult
    func save(
        name: String,
        pattern: String,
        replacement: String = "",
        example: String? = nil
    ) throws -> LocalTXTCustomChapterRule {
        guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              pattern.utf16.count <= 1024 else {
            throw LocalBookImportError.invalid("请输入不超过 1024 字符的章节标题正则表达式。")
        }
        guard replacement.utf16.count <= 1024 else {
            throw LocalBookImportError.invalid("章节标题替换需不超过 1024 字符。")
        }
        do {
            _ = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        } catch {
            throw LocalBookImportError.invalid("章节规则无效：\(error.localizedDescription)")
        }

        let saved = upsertValidated(name: name, pattern: pattern, replacement: replacement, example: example)
        persist()
        return saved
    }

    @discardableResult
    func importRules(_ imported: [LocalTXTChapterRuleImport.Rule]) -> Int {
        var savedCount = 0
        for item in imported where !item.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = upsertValidated(
                name: item.name,
                pattern: item.pattern,
                replacement: item.replacement,
                example: item.example
            )
            savedCount += 1
        }
        if savedCount > 0 { persist() }
        return savedCount
    }

    private func upsertValidated(
        name: String,
        pattern: String,
        replacement: String,
        example: String?
    ) -> LocalTXTCustomChapterRule {
        let cleanedName = name.nonEmptySingleLine ?? "自定义规则 \(rules.count + 1)"
        let cleanedExample = example?.nonEmptySingleLine

        if let index = rules.firstIndex(where: { $0.pattern == pattern && $0.replacement == replacement }) {
            rules[index].name = cleanedName
            rules[index].example = cleanedExample ?? rules[index].example
            rules[index].isEnabled = true
            return rules[index]
        }

        let created = LocalTXTCustomChapterRule(
            name: cleanedName,
            pattern: pattern,
            replacement: replacement,
            example: cleanedExample,
            isEnabled: true
        )
        rules.insert(created, at: 0)
        return created
    }

    func setEnabled(id: String, isEnabled: Bool) {
        guard let index = rules.firstIndex(where: { $0.id == id }),
              rules[index].isEnabled != isEnabled else { return }
        rules[index].isEnabled = isEnabled
        persist()
    }

    func remove(id: String) {
        let before = rules.count
        rules.removeAll { $0.id == id }
        if rules.count != before { persist() }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
