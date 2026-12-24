//
//  VoicePackSchema.swift
//  mtsk
//
//  Unified schema for imported online HTTP TTS voice packs (Legado httpTTS & mtsk-voicepack)
//  and offline local model packs.
//

import CryptoKit
import Foundation

/// Compatible with Android Legado `HttpTTS` entity.
struct LegadoHTTPTTSRule: Codable, Equatable, Sendable {
    var id: Int64
    var name: String
    var url: String
    var contentType: String?
    var concurrentRate: String?
    var header: String?
    var jsLib: String?
    var enabledCookieJar: Bool
    var loginUrl: String?
    var loginUi: String?
    var loginCheckJs: String?
    var lastUpdateTime: Int64

    init(
        id: Int64,
        name: String,
        url: String,
        contentType: String? = nil,
        concurrentRate: String? = "0",
        header: String? = nil,
        jsLib: String? = nil,
        enabledCookieJar: Bool = false,
        loginUrl: String? = nil,
        loginUi: String? = nil,
        loginCheckJs: String? = nil,
        lastUpdateTime: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.contentType = contentType
        self.concurrentRate = concurrentRate
        self.header = header
        self.jsLib = jsLib
        self.enabledCookieJar = enabledCookieJar
        self.loginUrl = loginUrl
        self.loginUi = loginUi
        self.loginCheckJs = loginCheckJs
        self.lastUpdateTime = lastUpdateTime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intID = try? c.decode(Int64.self, forKey: .id) {
            self.id = intID
        } else if let strID = try? c.decode(String.self, forKey: .id), let parsed = Int64(strID) {
            self.id = parsed
        } else {
            self.id = 0
        }
        self.name = try c.decode(String.self, forKey: .name)
        self.url = try c.decode(String.self, forKey: .url)
        self.contentType = try c.decodeIfPresent(String.self, forKey: .contentType)
        if let rateStr = try? c.decodeIfPresent(String.self, forKey: .concurrentRate) {
            self.concurrentRate = rateStr
        } else if let rateInt = try? c.decodeIfPresent(Int64.self, forKey: .concurrentRate) {
            self.concurrentRate = String(rateInt)
        } else {
            self.concurrentRate = nil
        }
        self.header = try c.decodeIfPresent(String.self, forKey: .header)
        self.jsLib = try c.decodeIfPresent(String.self, forKey: .jsLib)
        self.enabledCookieJar = (try? c.decodeIfPresent(Bool.self, forKey: .enabledCookieJar)) ?? false
        self.loginUrl = try c.decodeIfPresent(String.self, forKey: .loginUrl)
        self.loginUi = try c.decodeIfPresent(String.self, forKey: .loginUi)
        self.loginCheckJs = try c.decodeIfPresent(String.self, forKey: .loginCheckJs)
        self.lastUpdateTime = (try? c.decodeIfPresent(Int64.self, forKey: .lastUpdateTime)) ?? 0
    }

    /// True when the rule constructs its request URL dynamically at runtime via Legado JS or
    /// `{{...}}` templates rather than relying solely on a static literal URL.
    var usesDynamicScriptedURL: Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("@js:") {
            return !trimmed.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let start = lowered.range(of: "<js>")?.upperBound,
           let end = lowered.range(of: "</js>", range: start..<lowered.endIndex)?.lowerBound {
            return !trimmed[start..<end].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let start = trimmed.range(of: "{{")?.upperBound,
           let end = trimmed.range(of: "}}", range: start..<trimmed.endIndex)?.lowerBound {
            return !trimmed[start..<end].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    /// Extracts a clean URL suitable for `URL(string:)` and `CloudTTSConsentView` host display
    /// (stripping Legado `,{"method":...}` suffixes, `<js>`/`@js:` blocks, and `{{...}}` template tokens).
    func extractConsentEndpoint() -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let firstHTTP = Self.firstHTTPSubstring(in: trimmed) {
            return firstHTTP
        }
        return ""
    }

    private static func firstHTTPSubstring(in raw: String) -> String? {
        var searchStart = raw.startIndex
        while searchStart < raw.endIndex,
              let httpRange = raw.range(
                  of: #"https?://[^\s,"'<>`]+"#,
                  options: .regularExpression,
                  range: searchStart..<raw.endIndex
              ) {
            if let extracted = sanitizedHTTPURL(from: String(raw[httpRange])) {
                return extracted
            }
            searchStart = httpRange.upperBound
        }
        return nil
    }

    private static func sanitizedHTTPURL(from rawCandidate: String) -> String? {
        var candidate = rawCandidate
        if let templateStart = candidate.range(of: "{{")?.lowerBound {
            candidate = String(candidate[..<templateStart])
        }
        if let braceStart = candidate.firstIndex(of: "{") {
            candidate = String(candidate[..<braceStart])
        }
        if let qIndex = candidate.firstIndex(of: "?") {
            let base = String(candidate[..<qIndex])
            let query = String(candidate[candidate.index(after: qIndex)...])
            let completePairs = query
                .split(separator: "&", omittingEmptySubsequences: true)
                .filter { !$0.hasSuffix("=") }
            candidate = completePairs.isEmpty ? base : "\(base)?\(completePairs.joined(separator: "&"))"
        }
        while candidate.hasSuffix("?") || candidate.hasSuffix("&") {
            candidate.removeLast()
        }
        if let parsed = URL(string: candidate), parsed.host?.isEmpty == false {
            return parsed.absoluteString
        }
        if let schemeRange = candidate.range(of: #"^https?://[^/?#]+"#, options: .regularExpression),
           let parsed = URL(string: String(candidate[schemeRange])),
           parsed.host?.isEmpty == false {
            return parsed.absoluteString
        }
        return nil
    }

    func parseLoginUIFields() -> [LegadoLoginUIRow] {
        guard let loginUi, let rows = try? JSONDecoder().decode([LegadoLoginUIRow].self, from: Data(loginUi.utf8)) else {
            return []
        }
        return rows.filter { trimmedNonEmptyString($0.name) != nil }
    }

    /// True when the rule template/script reads the runtime `voice` variable injected by `HTTPTTSProvider`.
    var supportsVoiceSelection: Bool {
        var fragments = Self.extractDynamicScriptFragments(from: url)
        if let header {
            fragments.append(contentsOf: Self.extractDynamicScriptFragments(from: header))
        }
        if let jsLib, !jsLib.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fragments.append(jsLib)
        }
        if fragments.contains(where: { Self.scriptReferencesRuntimeVoice($0) }) {
            return true
        }
        // Indirect reads: a helper defined in loginUrl/loginCheckJs may
        // be the only place the runtime `voice` is read, but only when
        // the synthesis script actually pulls that helper in (e.g.
        // `eval(source.loginUrl)`). Login scripts run in the login /
        // response-check flow, not synthesis, so merely mentioning
        // `voice` there must not mark a fixed rule as switchable.
        let helpers: [(script: String?, entryPoints: [String])] = [
            (loginUrl, ["loginUrl", "getLoginJs"]),
            (loginCheckJs, ["loginCheckJs"])
        ]
        for helper in helpers {
            guard let script = helper.script,
                  !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  fragments.contains(where: { Self.scriptReferencesAnyIdentifier($0, helper.entryPoints) })
            else { continue }
            if Self.scriptReferencesRuntimeVoice(script) {
                return true
            }
        }
        return false
    }

    /// True when `script` mentions any of `names` as an identifier
    /// outside string literals and comments (property access such as
    /// `source.loginUrl` counts; a quoted "loginUrl" does not).
    private static func scriptReferencesAnyIdentifier(_ script: String, _ names: [String]) -> Bool {
        let wanted = Set(names)
        let chars = Array(script)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" && chars[i] != "\r" { i += 1 }
                continue
            }
            if ch == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(chars.count, i + 2)
                continue
            }
            if ch == "'" || ch == "\"" {
                let quote = ch
                i += 1
                while i < chars.count {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == quote { i += 1; break }
                    i += 1
                }
                continue
            }
            if isJSIdentifierStart(ch) {
                let start = i
                i += 1
                while i < chars.count && isJSIdentifierPart(chars[i]) { i += 1 }
                if wanted.contains(String(chars[start..<i])) {
                    return true
                }
                continue
            }
            i += 1
        }
        return false
    }

    private static func extractDynamicScriptFragments(from raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.lowercased().hasPrefix("@js:") {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 4)
            return [String(trimmed[start...])]
        }

        var fragments: [String] = []
        let chars = Array(trimmed)
        let count = chars.count
        var index = 0

        while index < count {
            if Self.matchesCaseInsensitive("<js>", in: chars, at: index) {
                let bodyStart = index + 4
                var cursor = bodyStart
                var foundEnd = false
                while cursor < count {
                    if Self.matchesCaseInsensitive("</js>", in: chars, at: cursor) {
                        fragments.append(String(chars[bodyStart..<cursor]))
                        index = cursor + 5
                        foundEnd = true
                        break
                    }
                    cursor += 1
                }
                if !foundEnd {
                    fragments.append(String(chars[bodyStart..<count]))
                    break
                }
                continue
            }

            if index + 1 < count, chars[index] == "{", chars[index + 1] == "{" {
                let bodyStart = index + 2
                var cursor = bodyStart
                var foundEnd = false
                while cursor + 1 < count {
                    if chars[cursor] == "}", chars[cursor + 1] == "}" {
                        fragments.append(String(chars[bodyStart..<cursor]))
                        index = cursor + 2
                        foundEnd = true
                        break
                    }
                    cursor += 1
                }
                if !foundEnd {
                    break
                }
                continue
            }

            index += 1
        }
        return fragments
    }

    private static func matchesCaseInsensitive(_ target: String, in chars: [Character], at start: Int) -> Bool {
        let targetChars = Array(target)
        guard start + targetChars.count <= chars.count else { return false }
        for offset in 0..<targetChars.count {
            if chars[start + offset].lowercased() != targetChars[offset].lowercased() {
                return false
            }
        }
        return true
    }

    private static func isJSIdentifierStart(_ ch: Character) -> Bool {
        ch.isLetter || ch == "_" || ch == "$"
    }

    private static func isJSIdentifierPart(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "$"
    }

    /// 模板插值与普通表达式共享作用域，字符串正文和注释不参与音色判断；支持显式 `globalThis` 读取，排除普通对象属性。
    private static func scriptReferencesRuntimeVoice(_ script: String) -> Bool {
        struct Token {
            let text: String
            let isIdentifier: Bool
            let stringLiteral: String?

            init(text: String, isIdentifier: Bool, stringLiteral: String? = nil) {
                self.text = text
                self.isIdentifier = isIdentifier
                self.stringLiteral = stringLiteral
            }
        }
        struct ScopeFrame {
            let isFunction: Bool
            var shadowsVoice: Bool
            var shadowsGlobalThis: Bool
            let isObjectLiteral: Bool
        }

        let chars = Array(script)
        let end = chars.count
        var tokens: [Token] = []
        var inTemplate = false
        var interpolationDepths: [Int] = []
        var braceDepth = 0
        var i = 0

        while i < end {
            let ch = chars[i]
            if ch == "`" {
                inTemplate.toggle()
                i += 1
                continue
            }
            if inTemplate {
                if ch == "\\" { i += 2; continue }
                if ch == "$", i + 1 < end, chars[i + 1] == "{" {
                    interpolationDepths.append(braceDepth)
                    tokens.append(Token(text: "(", isIdentifier: false))
                    inTemplate = false
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if ch == "}", interpolationDepths.last == braceDepth {
                interpolationDepths.removeLast()
                tokens.append(Token(text: ")", isIdentifier: false))
                inTemplate = true
                i += 1
                continue
            }
            if ch == "{" { braceDepth += 1 }
            if ch == "}" { braceDepth -= 1 }
            if ch.isWhitespace { i += 1; continue }
            if ch == "/", i + 1 < end, chars[i + 1] == "/" {
                i += 2
                while i < end, chars[i] != "\n", chars[i] != "\r" { i += 1 }
                continue
            }
            if ch == "/", i + 1 < end, chars[i + 1] == "*" {
                i += 2
                while i + 1 < end, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(end, i + 2)
                continue
            }
            if ch == "'" || ch == "\"" {
                let q = ch; i += 1
                var literalChars: [Character] = []
                while i < end {
                    if chars[i] == "\\" {
                        if i + 1 < end { literalChars.append(chars[i + 1]) }
                        i += 2
                        continue
                    }
                    if chars[i] == q { i += 1; break }
                    literalChars.append(chars[i])
                    i += 1
                }
                tokens.append(Token(text: "\"\"", isIdentifier: false, stringLiteral: String(literalChars)))
                continue
            }
            if isJSIdentifierStart(ch) {
                let s = i; i += 1
                while i < end, isJSIdentifierPart(chars[i]) { i += 1 }
                tokens.append(Token(text: String(chars[s..<i]), isIdentifier: true))
            } else {
                tokens.append(Token(text: String(ch), isIdentifier: false))
                i += 1
            }
        }

        var scopes: [ScopeFrame] = [ScopeFrame(isFunction: true, shadowsVoice: false, shadowsGlobalThis: false, isObjectLiteral: false)]
        var pendingFuncShadow: (voice: Bool, globalThis: Bool)?
        var exprArrowFrames: [(scopeCount: Int, paren: Int, bracket: Int)] = []
        var globalParen = 0
        var globalBracket = 0
        var varKind: String?
        var varDeclDepth = 0
        var expectBinding = false
        var parenDepth = 0
        var bracketDepth = 0
        var ternaryDepth = 0
        // 在读取参数前识别箭头函数，避免把名为 voice 的形参当作外层变量。
        var openParens: [Int] = []
        var arrowAt: [Int: Int] = [:]
        for index in tokens.indices {
            if tokens[index].text == "(" { openParens.append(index) }
            let start = tokens[index].text == ")" ? openParens.popLast() : index
            if let start, index + 2 < tokens.count,
               tokens[index + 1].text == "=", tokens[index + 2].text == ">" {
                arrowAt[start] = index + 2
            }
        }

        func markVarShadow(hoistToFunction: Bool, isGlobalThis: Bool) {
            let targetIdx = hoistToFunction
                ? scopes.lastIndex(where: { $0.isFunction })
                : (scopes.isEmpty ? nil : scopes.count - 1)
            guard let targetIdx else { return }
            if isGlobalThis {
                scopes[targetIdx].shadowsGlobalThis = true
            } else {
                scopes[targetIdx].shadowsVoice = true
            }
        }

        func isShadowed() -> Bool { scopes.contains(where: { $0.shadowsVoice }) }
        func isGlobalThisShadowed() -> Bool { scopes.contains(where: { $0.shadowsGlobalThis }) }

        func isExplicitGlobalObject(at ownerIdx: Int) -> Bool {
            guard ownerIdx >= 0,
                  !isGlobalThisShadowed(),
                  tokens[ownerIdx].isIdentifier,
                  tokens[ownerIdx].text == "globalThis" else {
                return false
            }
            return ownerIdx == 0 || tokens[ownerIdx - 1].text != "."
        }

        func isSimpleAssignment(after valueEndIdx: Int) -> Bool {
            let opIdx = valueEndIdx + 1
            guard opIdx < tokens.count, tokens[opIdx].text == "=" else { return false }
            return opIdx + 1 >= tokens.count || tokens[opIdx + 1].text != "="
        }

        func isGlobalVoiceRead(at pos: Int) -> Bool {
            let token = tokens[pos]
            if token.isIdentifier, token.text == "voice", pos > 0, tokens[pos - 1].text == "." {
                let ownerIdx = (pos >= 3 && tokens[pos - 2].text == "?") ? pos - 3 : pos - 2
                return isExplicitGlobalObject(at: ownerIdx) && !isSimpleAssignment(after: pos)
            }
            if token.stringLiteral == "voice",
               pos > 0, tokens[pos - 1].text == "[",
               pos + 1 < tokens.count, tokens[pos + 1].text == "]" {
                let ownerIdx = (pos >= 4 && tokens[pos - 2].text == "." && tokens[pos - 3].text == "?")
                    ? pos - 4
                    : pos - 2
                return isExplicitGlobalObject(at: ownerIdx) && !isSimpleAssignment(after: pos + 1)
            }
            return false
        }

        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            let prev = idx > 0 ? tokens[idx - 1] : nil
            let next = idx + 1 < tokens.count ? tokens[idx + 1] : nil

            while let top = exprArrowFrames.last,
                  scopes.count == top.scopeCount,
                  globalParen == top.paren,
                  globalBracket == top.bracket,
                  [",", ";", ")", "]", "}"].contains(tok.text) {
                scopes.removeLast()
                exprArrowFrames.removeLast()
            }

            // Function declaration / expression parameter shadowing
            if tok.isIdentifier, tok.text == "function", prev?.text != "." {
                var c = idx + 1
                if c < tokens.count, tokens[c].isIdentifier { c += 1 }
                if c < tokens.count, tokens[c].text == "(" {
                    var pd = 0; var shadowsVoice = false; var shadowsGlobalThis = false
                    while c < tokens.count {
                        let pt = tokens[c]
                        if pt.text == "(" { pd += 1 }
                        else if pt.text == ")" { pd -= 1; if pd == 0 { break } }
                        else if pd == 1, pt.isIdentifier {
                            if pt.text == "voice" { shadowsVoice = true }
                            else if pt.text == "globalThis" { shadowsGlobalThis = true }
                        }
                        c += 1
                    }
                    pendingFuncShadow = (shadowsVoice, shadowsGlobalThis)
                    idx = c + 1
                    continue
                }
            }

            if let arrow = arrowAt[idx] {
                let shadowsVoice = tokens[idx..<arrow].contains { $0.isIdentifier && $0.text == "voice" }
                let shadowsGlobalThis = tokens[idx..<arrow].contains { $0.isIdentifier && $0.text == "globalThis" }
                idx = arrow + 1
                if idx < tokens.count, tokens[idx].text == "{" {
                    pendingFuncShadow = (shadowsVoice, shadowsGlobalThis)
                } else if shadowsVoice || shadowsGlobalThis {
                    // 表达式体同样作为独立函数作用域压栈，使 voice 与 globalThis 遮蔽互不干扰，
                    // 并沿用主循环的对象字面量键、属性读取与嵌套箭头函数判定。
                    scopes.append(ScopeFrame(
                        isFunction: true,
                        shadowsVoice: shadowsVoice,
                        shadowsGlobalThis: shadowsGlobalThis,
                        isObjectLiteral: false
                    ))
                    exprArrowFrames.append((scopeCount: scopes.count, paren: globalParen, bracket: globalBracket))
                }
                continue
            }

            if tok.text == "{" {
                let isFn = pendingFuncShadow != nil
                let isObj = !isFn && (prev == nil || ["=", "(", ",", ":", "?", "return", "["].contains(prev?.text ?? ""))
                scopes.append(ScopeFrame(
                    isFunction: isFn,
                    shadowsVoice: pendingFuncShadow?.voice ?? false,
                    shadowsGlobalThis: pendingFuncShadow?.globalThis ?? false,
                    isObjectLiteral: isObj
                ))
                pendingFuncShadow = nil
                idx += 1
                continue
            }
            if tok.text == "}" {
                if scopes.count > 1 { scopes.removeLast() }
                if varKind != nil, scopes.count < varDeclDepth { varKind = nil; expectBinding = false }
                idx += 1
                continue
            }
            if tok.text == "(" { globalParen += 1 }
            else if tok.text == ")", globalParen > 0 { globalParen -= 1 }
            else if tok.text == "[" { globalBracket += 1 }
            else if tok.text == "]", globalBracket > 0 { globalBracket -= 1 }
            if tok.text == "?", next?.text != ".", next?.text != "?" { ternaryDepth += 1 }
            else if tok.text == ":", ternaryDepth > 0, !(scopes.last?.isObjectLiteral == true && next != nil) { ternaryDepth -= 1 }

            if tok.isIdentifier, ["var", "let", "const"].contains(tok.text), prev?.text != "." {
                varKind = tok.text
                varDeclDepth = scopes.count
                parenDepth = 0; bracketDepth = 0
                expectBinding = true
                idx += 1
                continue
            }
            if let kind = varKind, scopes.count == varDeclDepth {
                if tok.text == "(" { parenDepth += 1 }
                else if tok.text == ")", parenDepth > 0 { parenDepth -= 1 }
                else if tok.text == "[" { bracketDepth += 1 }
                else if tok.text == "]", bracketDepth > 0 { bracketDepth -= 1 }
                else if parenDepth == 0, bracketDepth == 0 {
                    if tok.text == ";" { varKind = nil; expectBinding = false; idx += 1; continue }
                    if tok.text == "," { expectBinding = true; idx += 1; continue }
                    if expectBinding, tok.isIdentifier {
                        if tok.text == "voice" { markVarShadow(hoistToFunction: kind == "var", isGlobalThis: false) }
                        else if tok.text == "globalThis" { markVarShadow(hoistToFunction: kind == "var", isGlobalThis: true) }
                        expectBinding = false
                        idx += 1
                        continue
                    }
                }
            }

            if isGlobalVoiceRead(at: idx) {
                return true
            }
            if tok.isIdentifier, tok.text == "voice", !isShadowed() {
                let isProp = (prev?.text == ".")
                let isKey = (next?.text == ":" && scopes.last?.isObjectLiteral == true && ternaryDepth == 0)
                if !isProp && !isKey {
                    return true
                }
            }
            idx += 1
        }

        return false
    }

    var contentDigest: String {
        let components = [
            String(id),
            name,
            url,
            contentType ?? "",
            concurrentRate ?? "",
            header ?? "",
            jsLib ?? "",
            enabledCookieJar ? "1" : "0",
            loginUrl ?? "",
            loginUi ?? "",
            loginCheckJs ?? ""
        ].joined(separator: "\u{1F}")
        let hash = SHA256.hash(data: Data(components.utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}

struct TTSVoiceOption: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let language: String?
    let gender: String?
    let speakerID: Int?

    init(
        id: String,
        name: String,
        language: String? = nil,
        gender: String? = nil,
        speakerID: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.language = language
        self.gender = gender
        self.speakerID = speakerID
    }
}

enum OfflineVoicePackEngine: String, Codable, CaseIterable, Sendable {
    case vitsPiper = "vits_piper"
    case matcha = "matcha"
    case kokoro = "kokoro"
    case sherpaAuto = "sherpa_auto"

    var displayName: String {
        switch self {
        case .vitsPiper: return String(localized: "VITS / Piper 离线模型")
        case .matcha: return String(localized: "Matcha 离线模型")
        case .kokoro: return String(localized: "Kokoro ONNX 离线模型")
        case .sherpaAuto: return String(localized: "Sherpa-ONNX 离线模型")
        }
    }
}

struct OfflineVoicePackDescriptor: Codable, Equatable, Sendable {
    var packID: String
    var directoryName: String
    var engine: OfflineVoicePackEngine
    var modelRelativePath: String
    var tokensRelativePath: String
    var lexiconRelativePath: String?
    var voicesRelativePath: String?
    var dataDirRelativePath: String?
    var dictDirRelativePath: String?
    var ruleFstsRelativePath: String?
    var vocoderRelativePath: String?
    var sampleRate: Int?
    var defaultSpeakerID: Int
    var speakerCount: Int
    var checksumSHA256: String?
    var installedBytes: Int64

    init(
        packID: String,
        directoryName: String,
        engine: OfflineVoicePackEngine,
        modelRelativePath: String,
        tokensRelativePath: String,
        lexiconRelativePath: String? = nil,
        voicesRelativePath: String? = nil,
        dataDirRelativePath: String? = nil,
        dictDirRelativePath: String? = nil,
        ruleFstsRelativePath: String? = nil,
        vocoderRelativePath: String? = nil,
        sampleRate: Int? = nil,
        defaultSpeakerID: Int = 0,
        speakerCount: Int = 1,
        checksumSHA256: String? = nil,
        installedBytes: Int64 = 0
    ) {
        self.packID = packID
        self.directoryName = directoryName
        self.engine = engine
        self.modelRelativePath = modelRelativePath
        self.tokensRelativePath = tokensRelativePath
        self.lexiconRelativePath = lexiconRelativePath
        self.voicesRelativePath = voicesRelativePath
        self.dataDirRelativePath = dataDirRelativePath
        self.dictDirRelativePath = dictDirRelativePath
        self.ruleFstsRelativePath = ruleFstsRelativePath
        self.vocoderRelativePath = vocoderRelativePath
        self.sampleRate = sampleRate
        self.defaultSpeakerID = defaultSpeakerID
        self.speakerCount = speakerCount
        self.checksumSHA256 = checksumSHA256
        self.installedBytes = installedBytes
    }

    var contentDigest: String {
        let components = [
            packID,
            directoryName,
            engine.rawValue,
            modelRelativePath,
            tokensRelativePath,
            lexiconRelativePath ?? "",
            voicesRelativePath ?? "",
            dataDirRelativePath ?? "",
            dictDirRelativePath ?? "",
            ruleFstsRelativePath ?? "",
            vocoderRelativePath ?? "",
            checksumSHA256 ?? ""
        ].joined(separator: "|")
        let hash = SHA256.hash(data: Data(components.utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}

struct TTSVoicePackConfig: Codable, Equatable, Sendable {
    enum OriginKind: String, Codable, Sendable {
        case legadoHTTPTTS
        case customProfile
        case localOfflineModel
    }

    var origin: OriginKind
    var externalID: String?
    var packageName: String?
    var lastUpdateTime: Int64
    var httpRule: LegadoHTTPTTSRule?
    var availableVoices: [TTSVoiceOption]
    var offlinePack: OfflineVoicePackDescriptor?

    init(
        origin: OriginKind,
        externalID: String? = nil,
        packageName: String? = nil,
        lastUpdateTime: Int64 = 0,
        httpRule: LegadoHTTPTTSRule? = nil,
        availableVoices: [TTSVoiceOption] = [],
        offlinePack: OfflineVoicePackDescriptor? = nil
    ) {
        self.origin = origin
        self.externalID = externalID
        self.packageName = packageName
        self.lastUpdateTime = lastUpdateTime
        self.httpRule = httpRule
        self.availableVoices = availableVoices
        self.offlinePack = offlinePack
    }

    /// True when switching `profile.voice` actually changes synthesis
    /// output. For HTTP TTS rules the rule must read the runtime `voice`
    /// variable (directly, via jsLib, or via a loginUrl/loginCheckJs
    /// helper the synthesis script actually pulls in); a fixed rule
    /// that merely declares `availableVoices`
    /// must not show a picker that changes nothing.
    var supportsVoiceSelection: Bool {
        guard !availableVoices.isEmpty else { return false }
        if let httpRule {
            return httpRule.supportsVoiceSelection
        }
        return true
    }

    var contentFingerprint: String {
        var parts = [origin.rawValue, externalID ?? "", packageName ?? ""]
        if let httpRule {
            parts.append(httpRule.contentDigest)
        }
        if let offlinePack {
            parts.append(offlinePack.contentDigest)
        }
        let hash = SHA256.hash(data: Data(parts.joined(separator: "#").utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - mtsk-voicepack v1 JSON Envelope

struct MTSKVoicePackEntry: Codable, Equatable, Sendable {
    var externalID: String?
    var name: String
    var kind: TTSProviderKind
    var endpoint: String
    var model: String
    var voice: String
    var synthesisOptions: TTSSynthesisOptions?
    var lastUpdateTime: Int64?
    var httpRule: LegadoHTTPTTSRule?
    var availableVoices: [TTSVoiceOption]?
}

struct MTSKVoicePackEnvelope: Codable, Equatable, Sendable {
    static let formatIdentifier = "mtsk-voicepack"
    static let currentSchemaVersion = 1

    var format: String
    var schemaVersion: Int
    var packageName: String?
    var exportedAt: Int64?
    var profiles: [MTSKVoicePackEntry]

    init(
        format: String = MTSKVoicePackEnvelope.formatIdentifier,
        schemaVersion: Int = MTSKVoicePackEnvelope.currentSchemaVersion,
        packageName: String? = nil,
        exportedAt: Int64? = nil,
        profiles: [MTSKVoicePackEntry]
    ) {
        self.format = format
        self.schemaVersion = schemaVersion
        self.packageName = packageName
        self.exportedAt = exportedAt
        self.profiles = profiles
    }
}
