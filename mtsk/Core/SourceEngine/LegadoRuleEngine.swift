//
//  LegadoRuleEngine.swift
//  mtsk
//
//  Created by Codex on 2026/4/24.
//

import Foundation
import CoreFoundation

struct LegadoRuleNode {
    let value: Any
    let baseURL: String
    /// Preserve the source parser mode across serialized fragments so XML
    /// nodes are not silently reinterpreted as HTML during chained outputs.
    let markupMode: LegadoMarkupMode
    var isXML: Bool { markupMode == .xml }
    /// The URL that produced the response. Legado keeps this separate from
    /// `baseUrl`: scripts use the request/base URL, while relative links are
    /// resolved against the final redirect URL.
    let redirectURL: String
    let index: Int
    /// Preserve whether the value came from a Rhino/JavaScript NativeObject.
    /// This is distinct from provider dictionaries returned by JSONPath: the
    /// Android getter has a direct-property fast path only for NativeObject
    /// values, and the marker must survive node enumeration into later field
    /// getters (for example a JS-generated chapter list).
    let contentOrigin: LegadoContentOrigin
    let analyzeRuleIsJSON: Bool?
    /// Retain the original libxml node and its owning document when this
    /// value came from an XPath/CSS selection. This is required for Android
    /// parent, ancestor, and sibling-axis semantics in chained XPath rules.
    let xpathNodeIdentity: HTMLXPathNodeIdentity?

    init(
        value: Any,
        baseURL: String,
        redirectURL: String? = nil,
        index: Int = 0,
        markupMode: LegadoMarkupMode = .auto,
        isXML: Bool? = nil,
        analyzeRuleIsJSON: Bool? = nil,
        xpathNodeIdentity: HTMLXPathNodeIdentity? = nil,
        contentOrigin: LegadoContentOrigin = .normal
    ) {
        self.value = value
        self.baseURL = baseURL
        self.redirectURL = redirectURL?.nonBlank ?? baseURL
        self.index = index
        self.markupMode = isXML.map { $0 ? .xml : .html } ?? markupMode
        self.analyzeRuleIsJSON = analyzeRuleIsJSON
        self.xpathNodeIdentity = xpathNodeIdentity
        self.contentOrigin = contentOrigin
    }
}

/// Marker payload used when a selected Jsoup element collection crosses into
/// a `<js>` rule. The JavaScript bootstrap turns this back into an Elements
/// wrapper so scripts keep `attr()`, `text()`, and `toArray()` semantics.
struct LegadoJSoupElementsPayload {
    let elements: [String]
    let ownerHTML: String
}

private struct LegadoRegexMatchValue {
    let captures: [String]

    var fullMatch: String {
        captures.first ?? ""
    }
}

/// Mutable state for one Android-like AnalyzeRule chain.
///
/// The surrounding source contexts remain immutable and stage-oriented. This
/// object is deliberately short-lived and owns only the state that Android
/// mutates while evaluating a list of rules: content, intermediate result,
/// base URL, markup provenance, and parser-cache generation.
final class LegadoRuleEvaluationState {
    private(set) var content: Any
    private(set) var result: Any
    private(set) var baseURL: String
    private(set) var contentMarkupMode: LegadoMarkupMode
    private(set) var contentKind: LegadoContentKind
    private(set) var contentOrigin: LegadoContentOrigin
    private(set) var analyzeRuleIsJSON: Bool?
    private(set) var regexModeActive: Bool
    private(set) var parserGeneration: Int = 0
    private(set) var redirectURL: String
    let ruleScope: LegadoRuleScopeContext

    init(
        content: Any,
        baseURL: String,
        redirectURL: String? = nil,
        markupMode: LegadoMarkupMode = .auto,
        contentOrigin: LegadoContentOrigin = .normal,
        analyzeRuleIsJSON: Bool? = nil,
        ruleScope: LegadoRuleScopeContext = LegadoRuleScopeContext(
            sourceID: "",
            hasBookContext: false,
            hasChapterContext: false
        )
    ) {
        self.content = content
        self.result = content
        self.baseURL = baseURL
        self.contentMarkupMode = markupMode
        self.contentKind = LegadoContentKind.detect(content)
        self.contentOrigin = contentOrigin
        self.analyzeRuleIsJSON = analyzeRuleIsJSON ?? LegadoContentKind.detect(content).isJSON
        self.regexModeActive = false
        self.redirectURL = redirectURL?.nonBlank ?? baseURL
        self.ruleScope = ruleScope
    }

    func setContent(
        _ value: Any,
        baseURL: String? = nil,
        markupMode: LegadoMarkupMode = .auto,
        contentOrigin: LegadoContentOrigin = .normal
    ) {
        content = value
        result = value
        contentMarkupMode = markupMode
        contentKind = LegadoContentKind.detect(value)
        self.analyzeRuleIsJSON = LegadoContentKind.detect(value).isJSON
        self.contentOrigin = contentOrigin
        if let baseURL {
            self.baseURL = baseURL
        }
        invalidateParserCaches()
    }

    func setResult(_ value: Any) {
        result = value
    }

    /// Android AnalyzeRule starts every getter from the current `content`.
    /// `result` is the mutable output of that getter, not a substitute for
    /// content supplied by an older caller node.
    func resetResultToContent() {
        result = content
    }

    func setBaseURL(_ value: String?) {
        guard let value else { return }
        baseURL = value
    }

    func activateRegexMode() {
        regexModeActive = true
    }

    var sourceRuleParseContext: LegadoSourceRuleParseContext {
        makeSourceRuleParseContext()
    }

    func makeSourceRuleParseContext(allInOne: Bool = false) -> LegadoSourceRuleParseContext {
        // Android's default SourceRule mode follows AnalyzeRule.isJSON,
        // which is sticky across JSONPath provider maps. A normal object
        // created as temporary getter content still uses the legacy JSoup
        // fallback unless the enclosing AnalyzeRule was initialized with JSON.
        let parseContentKind: LegadoContentKind = contentOrigin == .normal && contentKind == .object
            ? .html
            : contentKind
        return LegadoSourceRuleParseContext(
            contentKind: parseContentKind,
            analyzeRuleIsJSON: analyzeRuleIsJSON,
            regexModeActive: regexModeActive,
            allInOne: allInOne
        )
    }

    func setRedirectURL(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              !normalized.lowercased().hasPrefix("data:"),
              URL(string: normalized) != nil else { return }
        redirectURL = normalized
    }

    func invalidateParserCaches() {
        parserGeneration &+= 1
    }

    /// Temporary getter evaluation state. Android `getString(rule, mContent)`
    /// parses `mContent` without assigning `this.content`. Share the put/get
    /// scope and URLs, but never mutate the live AnalyzeRule content.
    func derivedForGetter(
        content: Any,
        origin: LegadoContentOrigin,
        usesOriginalContent: Bool
    ) -> LegadoRuleEvaluationState {
        let derived = LegadoRuleEvaluationState(
            content: content,
            baseURL: baseURL,
            redirectURL: redirectURL,
            markupMode: usesOriginalContent ? contentMarkupMode : .auto,
            contentOrigin: origin,
            analyzeRuleIsJSON: analyzeRuleIsJSON,
            ruleScope: ruleScope
        )
        if regexModeActive {
            derived.activateRegexMode()
        }
        return derived
    }
}

/// JS-layer overload payload for Android `AnalyzeRule.getString/getStringList`.
struct LegadoJavaGetterRequest {
    let rule: String?
    let mContent: Any?
    let hasExplicitContent: Bool
    let isURL: Bool
    let unescape: Bool
    /// Native JavaScript objects are Rhino `NativeObject`s, while maps that
    /// came back from Jayway/JSONPath are ordinary provider objects. The JS
    /// bridge carries this origin explicitly so the native-object shortcut is
    /// not inferred from the bridged Foundation dictionary shape.
    let contentOrigin: LegadoContentOrigin?
}

private struct LegadoJSArrayValue: CustomStringConvertible {
    let values: [Any]
    let contentOrigin: LegadoContentOrigin
    let sourceType: String

    var description: String {
        switch sourceType {
        case "rhinoNativeArray":
            return "org.mozilla.javascript.NativeArray"
        default:
            return sourceType
        }
    }
}

final class LegadoRuleAnalyzer {
    private struct PutAnnotation {
        let key: String
        let presetValue: String?
        let wasExplicitlyQuoted: Bool

        init(key: String, presetValue: String?, wasExplicitlyQuoted: Bool = false) {
            self.key = key
            self.presetValue = presetValue
            self.wasExplicitlyQuoted = wasExplicitlyQuoted
        }
    }

    private struct PutGetVariableKey: Hashable {
        let sourceKey: String
        let key: String
    }

    private let htmlXPathParser: HTMLXPathParser
    private let jsonPathParser: JSONPathParser
    private let javaScriptRuntime: JSRuntime
    private let urlNormalizer: URLNormalizer
    private let cssSelectorConverter = CSSSelectorXPathConverter()
    private let ruleParser = LegadoRuleParser()
    private let sourceRuleParser = LegadoSourceRuleParser()

    // MARK: - Rule parse caches
    // Rule strings are finite and highly repetitive during search/chapter-list
    // evaluation (the same field rule is applied to every result node).  Caching
    // the parsed/split forms avoids repeated character-by-character scanning.

    private var splitRuleCache: [CacheKey: [String]] = [:]
    private var cssRuleCache: [String: [String]] = [:]
    private var replaceRuleCache: [String: (rule: String, replaceRule: LegadoReplaceRule?)] = [:]
    private var xpathCache: [String: String] = [:]
    private var cssResultCache: [String: (selector: String, output: String)] = [:]
    private var segmentCache: [String: String] = [:]
    private var regexCache: [String: NSRegularExpression] = [:]
    /// Android AnalyzeRule keeps a separate cache of SourceRule objects keyed
    /// only by the original rule string.  In particular, setContent() does
    /// not invalidate this cache, so a rule first parsed against JSON keeps
    /// its JSON mode after the content changes to HTML.
    private var javaGetterSourceRuleCache: [String: [LegadoSourceRuleIR]] = [:]
    private var putGetVariables: [PutGetVariableKey: String] = [:]
    private var putGetVariableAccessStamps: [PutGetVariableKey: Int] = [:]
    private var putGetVariableAccessClock = 0
    private var splitRuleCacheAccessStamps: [CacheKey: Int] = [:]
    private var splitRuleCacheAccessClock = 0
    private let maxSplitRuleCacheEntries = 2048
    private let maxRuleCacheEntries = 2048
    private let maxPutGetVariableEntries = 512

    /// Composite key for splitRule cache (rule + separators identity).
    private struct CacheKey: Hashable {
        let rule: String
        let separators: String  // joined form, stable ordering
    }

    /// Flush all caches. Call after processing a large batch to release memory.
    func flushCaches() {
        splitRuleCache.removeAll(keepingCapacity: false)
        splitRuleCacheAccessStamps.removeAll(keepingCapacity: false)
        splitRuleCacheAccessClock = 0
        cssRuleCache.removeAll(keepingCapacity: false)
        replaceRuleCache.removeAll(keepingCapacity: false)
        xpathCache.removeAll(keepingCapacity: false)
        cssResultCache.removeAll(keepingCapacity: false)
        segmentCache.removeAll(keepingCapacity: false)
        regexCache.removeAll(keepingCapacity: false)
        javaGetterSourceRuleCache.removeAll(keepingCapacity: false)
        putGetVariables.removeAll(keepingCapacity: false)
        putGetVariableAccessStamps.removeAll(keepingCapacity: false)
        putGetVariableAccessClock = 0
    }

    /// Clears declarative @put values for one Android-like variable scope.
    /// This is intentionally narrower than flushCaches(): a refreshed TOC
    /// chapter gets a new variable map, while parser caches remain reusable.
    func resetPutGetVariableScope(sourceKey: String) {
        let normalizedSourceKey = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSourceKey.isEmpty else { return }
        putGetVariables = putGetVariables.filter { $0.key.sourceKey != normalizedSourceKey }
        putGetVariableAccessStamps = putGetVariableAccessStamps.filter { $0.key.sourceKey != normalizedSourceKey }
    }

    private func cacheSet<Value>(_ value: Value, for key: String, in cache: inout [String: Value]) {
        if cache[key] == nil,
           cache.count >= maxRuleCacheEntries,
           let victim = cache.keys.first {
            cache.removeValue(forKey: victim)
        }
        cache[key] = value
    }

    private func putGetVariableSet(_ value: String, for key: PutGetVariableKey) {
        if putGetVariables[key] == nil,
           putGetVariables.count >= maxPutGetVariableEntries,
           let victim = putGetVariableAccessStamps.min(by: { $0.value < $1.value })?.key {
            putGetVariables.removeValue(forKey: victim)
            putGetVariableAccessStamps.removeValue(forKey: victim)
        }
        putGetVariables[key] = value
        touchPutGetVariable(key)
    }

    private func touchPutGetVariable(_ key: PutGetVariableKey) {
        putGetVariableAccessClock &+= 1
        putGetVariableAccessStamps[key] = putGetVariableAccessClock
    }

    init(
        htmlXPathParser: HTMLXPathParser,
        jsonPathParser: JSONPathParser,
        javaScriptRuntime: JSRuntime,
        urlNormalizer: URLNormalizer
    ) {
        self.htmlXPathParser = htmlXPathParser
        self.jsonPathParser = jsonPathParser
        self.javaScriptRuntime = javaScriptRuntime
        self.urlNormalizer = urlNormalizer
    }

    func nodes(
        rule rawRule: String?,
        content: String,
        baseURL: String,
        redirectURL: String? = nil,
        params: LegadoRuntimeParams,
        sourceRuleMode: LegadoSourceRuleMode? = nil,
        sourceRuleContext: LegadoSourceRuleParseContext? = nil
    ) throws -> [LegadoRuleNode] {
        guard let normalized = rawRule?.trimmingCharacters(in: .whitespacesAndNewlines), !normalized.isEmpty else {
            return []
        }
        let started = Date()
        let (rule, reversed) = stripListOrderingPrefix(normalized)
        let parseContext = sourceRuleContext ?? LegadoSourceRuleParseContext(
            content: content,
            allInOne: true
        )
        // Keep the old call-site behavior when no response URL is supplied:
        // callers that pass a response URL as `baseURL` should still resolve
        // links against that URL, even if runtime params belong to the request.
        let resolvedRedirectURL = redirectURL?.nonBlank ?? baseURL
        let chainState = makeRuleEvaluationState(
            content: content,
            baseURL: baseURL,
            redirectURL: resolvedRedirectURL,
            params: params,
            markupMode: .auto
        )
        let sourceRules = parseSourceRules(
            rule,
            explicitMode: sourceRuleMode,
            context: parseContext
        )
        if !sourceRules.isEmpty {
            let chainNodes = try evaluateSourceRuleNodeChain(
                sourceRules,
                initialValue: content,
                getter: .elements,
                state: chainState,
                params: params,
                preferHTML: false,
                baseURL: baseURL,
                redirectURL: resolvedRedirectURL
            )
            let output = reversed ? reindexedNodes(Array(chainNodes.reversed())) : chainNodes
            if let override = recordTrace(
                params: params,
                ruleKind: "nodes",
                rule: normalized,
                input: content,
                output: output.map { stringValue($0.value) },
                started: started
            ) {
                return reindexedNodes(override.map {
                    LegadoRuleNode(value: $0, baseURL: baseURL, redirectURL: resolvedRedirectURL)
                })
            }
            return output
        }
        return []
    }

    /// Android Jayway returns a List for indefinite JSONPath selections even
    /// when exactly one node matches (PR-B/091: `$.items[:10]` with one item
    /// must reach a following `<js>` as a List so `result.toArray()` works
    /// like java.util.List.toArray()). Definite paths and scalar values keep
    /// the collapsing behavior the suite pins green.
    private static func preservesIndefiniteJSONPathList(
        rule mode: LegadoSourceRuleMode,
        ruleText: String,
        value: Any
    ) -> Bool {
        guard mode == .jsonPath else { return false }
        let indefinite = ruleText.contains("*") || ruleText.contains(":")
            || ruleText.contains("?(") || ruleText.contains("..")
        guard indefinite else { return false }
        if value is [Any] || value is NSArray { return true }
        if value is [String: Any] || value is NSDictionary { return true }
        return false
    }

    private func evaluateSourceRuleNodeChain(
        _ sourceRules: [LegadoSourceRuleIR],
        initialValue: Any,
        getter: LegadoRuleGetterKind,
        state: LegadoRuleEvaluationState,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        baseURL: String,
        redirectURL: String
    ) throws -> [LegadoRuleNode] {
        var currentValue = initialValue
        var currentNodes = [LegadoRuleNode(value: initialValue, baseURL: baseURL, redirectURL: redirectURL)]

        for sourceRule in sourceRules {
            if sourceRule.activatesRegexMode {
                state.activateRegexMode()
            }
            state.setResult(currentValue)
            let node = LegadoRuleNode(
                value: currentValue,
                baseURL: state.baseURL,
                redirectURL: state.redirectURL,
                markupMode: combinedMarkupMode(currentNodes),
                analyzeRuleIsJSON: state.analyzeRuleIsJSON
            )
            let annotations = sourceRule.putAnnotations.map {
                PutAnnotation(
                    key: $0.key,
                    presetValue: $0.value,
                    wasExplicitlyQuoted: $0.wasExplicitlyQuoted
                )
            }
            var preApplied = Set<Int>()
            for (index, annotation) in annotations.enumerated() where annotation.presetValue != nil {
                guard let value = try resolvedPutAnnotationValue(
                    annotation,
                    fallbackValue: nil,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state
                ) else { continue }
                storePutAnnotationValue(value, key: annotation.key, params: params)
                preApplied.insert(index)
            }

            let materialized = try materializeSourceRule(
                sourceRule,
                getter: getter,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state
            )
            let evaluationRule = backendRuleForEvaluation(
                sourceRule,
                materializedRule: materialized.backendRule
            )

            let nodes: [LegadoRuleNode]
            var javascriptReturnedArray = false
            switch sourceRule.mode {
            case .javaScript:
                let javascriptResult: Any
                if getter == .elements,
                   !currentNodes.isEmpty,
                   currentNodes.allSatisfy({
                       $0.markupMode == .html && $0.xpathNodeIdentity != nil
                   }) {
                    javascriptResult = LegadoJSoupElementsPayload(
                        elements: currentNodes.map { traversalString(for: $0.value) },
                        ownerHTML: traversalString(for: state.content)
                    )
                } else {
                    javascriptResult = currentValue
                }
                let output = try evaluateLegadoJS(
                    script: evaluationRule,
                    result: javascriptResult,
                    params: params,
                    state: state
                )
                let outputValue = decodedJSONNodeValue(output)
                javascriptReturnedArray = outputValue is [Any] || outputValue is NSArray
                nodes = nodesFromJavaScriptOutput(
                    output,
                    baseURL: state.baseURL,
                    redirectURL: state.redirectURL,
                    markupMode: .auto
                )
            case .jsonPath:
                let parsingContext = LegadoRuleParsingContext(backend: .jsonPath, getter: getter)
                let expression = ruleParser.parse(evaluationRule, context: parsingContext)
                let values: [Any]
                if expressionIsSafeForIR(expression) {
                    values = try evaluateTypedExpression(
                        expression,
                        node: node,
                        params: params,
                        preferHTML: preferHTML,
                        state: state,
                        parsingContext: parsingContext
                    )
                } else {
                    values = evaluateJSONValues(evaluationRule, node: node, getter: .elements)
                }
                nodes = values.map {
                    LegadoRuleNode(
                        value: $0,
                        baseURL: state.baseURL,
                        redirectURL: state.redirectURL,
                        markupMode: .auto,
                        analyzeRuleIsJSON: state.analyzeRuleIsJSON
                    )
                }
            default:
                let parsingContext = LegadoRuleParsingContext(
                    backend: sourceRule.mode.backend,
                    getter: getter
                )
                let expression = ruleParser.parse(evaluationRule, context: parsingContext)
                if !isRegexTraversalRule(evaluationRule), expressionIsSafeForIR(expression) {
                    nodes = try evaluateNodeExpression(
                        expression,
                        rootNode: node,
                        params: params,
                        parsingContext: parsingContext
                    )
                } else {
                    nodes = try evaluateNodeRule(
                        evaluationRule,
                        node: node,
                        params: params,
                        parsingContext: parsingContext
                    )
                }
            }
            currentNodes = reindexedNodes(nodes)
            let values = currentNodes.map(\.value)
            if values.count == 1,
               let single = values.first,
               javascriptReturnedArray
                    || Self.preservesIndefiniteJSONPathList(rule: sourceRule.mode, ruleText: sourceRule.backendRule, value: single) {
                currentValue = values
            } else {
                currentValue = values.count == 1 ? (values.first as Any) : values
            }
            state.setResult(currentValue)

            if !annotations.isEmpty {
                let fallbackValue = currentNodes.first.map { stringValue($0.value) }
                for (index, annotation) in annotations.enumerated() where !preApplied.contains(index) {
                    guard let value = try resolvedPutAnnotationValue(
                        annotation,
                        fallbackValue: fallbackValue,
                        node: node,
                        params: params,
                        preferHTML: preferHTML,
                        state: state
                    ) else { continue }
                    storePutAnnotationValue(value, key: annotation.key, params: params)
                }
            }
        }
        return currentNodes
    }

    private func evaluateNodeExpression(
        _ expression: LegadoRuleExpression,
        rootNode: LegadoRuleNode,
        params: LegadoRuntimeParams,
        parsingContext: LegadoRuleParsingContext
    ) throws -> [LegadoRuleNode] {
        switch expression {
        case let .atom(atom):
            return try evaluateNodeAtom(
                atom.raw,
                rootNode: rootNode,
                params: params,
                parsingContext: parsingContext
            )
        case let .fallback(branches):
            for branch in branches {
                let values = try evaluateNodeExpression(
                    branch,
                    rootNode: rootNode,
                    params: params,
                    parsingContext: parsingContext
                )
                if !values.isEmpty {
                    return values
                }
            }
            return []
        case let .parallel(branches):
            return reindexedNodes(try branches.flatMap {
                try evaluateNodeExpression(
                    $0,
                    rootNode: rootNode,
                    params: params,
                    parsingContext: parsingContext
                )
            })
        case let .interleave(branches):
            let groups = try branches.map {
                try evaluateNodeExpression(
                    $0,
                    rootNode: rootNode,
                    params: params,
                    parsingContext: parsingContext
                )
            }
            let values: [LegadoRuleNode]
            switch parsingContext.backend {
            case .jsonPath:
                values = interleaveJSONPathRuleResults(groups)
            case .jsoup:
                values = interleaveJSoupRuleResults(groups)
            case .xpath:
                values = interleaveXPathRuleResults(groups)
            default:
                values = interleaveRuleResults(groups)
            }
            return reindexedNodes(values)
        case let .replacement(inner, _):
            // Node getters do not apply string replacement. Keep the inner
            // expression as the node-producing operation and let string
            // getters own the ## replacement stage.
            return try evaluateNodeExpression(
                inner,
                rootNode: rootNode,
                params: params,
                parsingContext: parsingContext
            )
        }
    }

    private func evaluateNodeAtom(
        _ candidate: String,
        rootNode: LegadoRuleNode,
        params: LegadoRuntimeParams,
        parsingContext: LegadoRuleParsingContext
    ) throws -> [LegadoRuleNode] {
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRegexTraversal = trimmedCandidate.hasPrefix(":") && trimmedCandidate.contains("&&")
        if isRegexTraversal {
            return try evaluateRegexTraversalNodeAtom(
                candidate,
                rootNode: rootNode,
                params: params
            )
        }
        if !isRegexTraversal {
            let nestedExpression = ruleParser.parse(trimmedCandidate, context: parsingContext)
            if !isAtomicExpression(nestedExpression) {
                return try evaluateNodeExpression(
                    nestedExpression,
                    rootNode: rootNode,
                    params: params,
                    parsingContext: parsingContext
                )
            }
        }
        let scannedCombination = ruleParser.scan(candidate, context: parsingContext)
        let combinationParts = scannedCombination.parts
        let combinationOperator = scannedCombination.delimiter?.rawValue

        if combinationOperator == "&&", !isRegexTraversal {
            let branchNodes = try combinationParts.flatMap { part in
                let expanded = try expandInlineJS(
                    in: part,
                    node: rootNode,
                    params: params,
                    preferHTML: false
                ).value
                return try evaluateNodeRule(
                    expanded,
                    node: rootNode,
                    params: params,
                    parsingContext: parsingContext
                )
            }
            return reindexedNodes(branchNodes)
        }

        if combinationOperator == "%%" {
            let branchNodes = try combinationParts.map { part in
                let expanded = try expandInlineJS(
                    in: part,
                    node: rootNode,
                    params: params,
                    preferHTML: false
                ).value
                return try evaluateNodeRule(
                    expanded,
                    node: rootNode,
                    params: params,
                    parsingContext: parsingContext
                )
            }
            let interleaved: [LegadoRuleNode]
            switch parsingContext.backend {
            case .jsonPath:
                interleaved = interleaveJSONPathRuleResults(branchNodes)
            case .jsoup:
                interleaved = interleaveJSoupRuleResults(branchNodes)
            case .xpath:
                interleaved = interleaveXPathRuleResults(branchNodes)
            default:
                interleaved = interleaveRuleResults(branchNodes)
            }
            return reindexedNodes(interleaved)
        }

        // Ordinary node rules only have one traversal part here. Regex
        // match-to-field traversal is handled above because Android first
        // concatenates every full match before evaluating the next pattern.
        return try evaluateNodeRule(
            candidate,
            node: rootNode,
            params: params,
            parsingContext: parsingContext
        )
    }

    /// Android AnalyzeByRegex.getElements() treats `&&` as a staged regex
    /// pipeline. Every intermediate stage concatenates its full matches,
    /// while only the final stage exposes individual match captures.
    private func evaluateRegexTraversalNodeAtom(
        _ candidate: String,
        rootNode: LegadoRuleNode,
        params: LegadoRuntimeParams
    ) throws -> [LegadoRuleNode] {
        let parts = splitRegexNodeTraversalRule(candidate)
        guard parts.count > 1 else {
            let pattern = regexNodePattern(candidate) ?? candidate
            return reindexedNodes(regexNodeMatches(
                pattern: pattern,
                in: traversalString(for: rootNode.value)
            ).map {
                LegadoRuleNode(
                    value: $0,
                    baseURL: rootNode.baseURL,
                    redirectURL: rootNode.redirectURL,
                    markupMode: rootNode.markupMode
                )
            })
        }

        var stageInput = traversalString(for: rootNode.value)
        for (index, part) in parts.enumerated() {
            let stageNode = LegadoRuleNode(
                value: stageInput,
                baseURL: rootNode.baseURL,
                redirectURL: rootNode.redirectURL,
                markupMode: rootNode.markupMode
            )
            let expanded = try expandInlineJS(
                in: part,
                node: index == 0 ? rootNode : stageNode,
                params: params,
                preferHTML: false
            ).value
            let pattern = regexNodePattern(expanded) ?? expanded
            let matches = regexNodeMatches(pattern: pattern, in: stageInput)
            guard !matches.isEmpty else { return [] }

            if index == parts.index(before: parts.endIndex) {
                return reindexedNodes(matches.map {
                    LegadoRuleNode(
                        value: $0,
                        baseURL: rootNode.baseURL,
                        redirectURL: rootNode.redirectURL,
                        markupMode: rootNode.markupMode
                    )
                })
            }
            stageInput = matches.map(\.fullMatch).joined()
        }
        return []
    }

    func string(
        rule rawRule: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool = false,
        isURL: Bool = false,
        unescape: Bool = false,
        state: LegadoRuleEvaluationState? = nil,
        sourceRuleMode: LegadoSourceRuleMode? = nil,
        sourceRuleContext: LegadoSourceRuleParseContext? = nil,
        sourceRuleOverride: [LegadoSourceRuleIR]? = nil,
        rawOutputObserver: ((Any) -> Void)? = nil
    ) throws -> String {
        let evaluation = try stringsDetailed(
            rule: rawRule,
            node: node,
            params: params,
            preferHTML: preferHTML,
            isURL: isURL,
            unescape: unescape,
            state: state,
            getter: .string,
            sourceRuleMode: sourceRuleMode,
            sourceRuleContext: sourceRuleContext,
            sourceRuleOverride: sourceRuleOverride,
            rawOutputObserver: rawOutputObserver
        )
        let values = evaluation.values
        if isURL {
            let value = values.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                ?? state?.baseURL
                ?? node.baseURL
            state?.setResult(value)
            return value
        }
        let joinedValue = values.joined(separator: "\n")
        // Android's `getString` joins without a trailing trim: replaced
        // values keep the whitespace `##` removal exposes (staged rule
        // full-text oracle: feius trailing spaces, corpus18 tail). Edge
        // trimming of jsoup/xpath extraction already ran per rule above;
        // JSONPath/JavaScript results stay verbatim end to end.
        let value = joinedValue
        state?.setResult(value)
        return value
    }

    /// Executes the SourceRule IR in the same order as Android's
    /// `for (sourceRule in ruleList)` loop. Each IR receives the previous
    /// typed result, runs its puts before the backend, and applies only the
    /// lifecycle stages allowed by the active getter profile.
    private func evaluateSourceRuleChain(
        _ sourceRules: [LegadoSourceRuleIR],
        initialValue: Any,
        initialMarkupMode: LegadoMarkupMode,
        getter: LegadoRuleGetterKind,
        state: LegadoRuleEvaluationState?,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        isURL: Bool = false,
        baseURL: String? = nil,
        redirectURL: String? = nil,
        nativeObjectBranchEnabledOverride: Bool? = nil,
        initialNode: LegadoRuleNode? = nil
    ) throws -> Any {
        var currentValue = initialValue
        var currentMarkupMode = initialMarkupMode
        var isFirstSourceRule = true
        var splitFinalMaterializedString = false
        // Android's getString/getStringList take a dedicated NativeObject
        // branch: only the first SourceRule is evaluated. This is keyed off
        // the explicit origin marker, not the shape of a Swift dictionary.
        let rulesToEvaluate = sourceRulesToEvaluate(sourceRules, getter: getter, state: state)
        // Android checks `content is NativeObject` once before entering the
        // getter's SourceRule loop. A JS `setContent({ ... })` during this
        // loop changes the next getter's origin, but must not retroactively
        // change the current loop's evaluation profile.
        let nativeObjectBranchEnabled = nativeObjectBranchEnabledOverride
            ?? (state?.contentOrigin == .nativeObject
                && (getter == .string || getter == .stringList))

        for index in rulesToEvaluate.indices {
            let sourceRule = rulesToEvaluate[index]
            if sourceRule.activatesRegexMode {
                state?.activateRegexMode()
            }
            // JS hooks read state.result when a stateful chain is active. Set
            // it before every backend so a prior getter cannot leak into the
            // first segment of this chain.
            state?.setResult(currentValue)

            let node = LegadoRuleNode(
                value: currentValue,
                baseURL: state?.baseURL ?? baseURL ?? params.baseURL,
                redirectURL: state?.redirectURL ?? redirectURL ?? params.redirectURL,
                markupMode: currentMarkupMode,
                xpathNodeIdentity: isFirstSourceRule ? initialNode?.xpathNodeIdentity : nil
            )
            isFirstSourceRule = false
            let annotations = sourceRule.putAnnotations.map {
                PutAnnotation(
                    key: $0.key,
                    presetValue: $0.value,
                    wasExplicitlyQuoted: $0.wasExplicitlyQuoted
                )
            }
            var preApplied = Set<Int>()
            for (index, annotation) in annotations.enumerated() where annotation.presetValue != nil {
                guard let value = try resolvedPutAnnotationValue(
                    annotation,
                    fallbackValue: nil,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state
                ) else { continue }
                storePutAnnotationValue(value, key: annotation.key, params: params)
                preApplied.insert(index)
            }

            let materialized = try materializeSourceRule(
                sourceRule,
                getter: getter,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state
            )
            var values = try evaluateSourceRule(
                sourceRule,
                input: currentValue,
                node: node,
                getter: getter,
                state: state,
                params: params,
                preferHTML: preferHTML,
                nativeObjectBranchEnabled: nativeObjectBranchEnabled,
                materializedSourceRule: materialized
            )
            let returnedMaterializedString = values.count == 1 && values[0] is MaterializedRuleString
            splitFinalMaterializedString = getter == .stringList && returnedMaterializedString
            values = values.map { ($0 as? MaterializedRuleString)?.value ?? $0 }
            // Android trims jsoup/xpath extraction output at the getter
            // boundary before `##` replacement runs, and never trims the
            // replaced value afterwards (staged rule full-text oracle:
            // feius keeps the spaces bracket removal exposes; corpus18
            // keeps its trailing whitespace tail). JSONPath returns typed
            // list items whose whitespace is observable raw, and JavaScript
            // string results stay verbatim.
            let preservesJavaScriptStringWhitespace = getter == .string
                && !isURL
                && sourceRule.mode.backend == .javaScript
            if sourceRule.mode.backend != .jsonPath && !preservesJavaScriptStringWhitespace {
                values = values.map { value in
                    guard let text = value as? String else { return value }
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            let lifecycle = LegadoSourceRuleLifecycleProfile.profile(for: getter)
            if lifecycle.appliesReplacement, let replacement = materialized.replacement {
                let replaceRule = LegadoReplaceRule(
                    pattern: replacement.pattern,
                    replacement: replacement.replacement,
                    replaceFirst: replacement.replaceFirst
                )
                values = values.map { value in
                    applyReplaceRule(stringValue(value), replaceRule: replaceRule)
                }
            }

            if !annotations.isEmpty {
                let fallbackValue = values.first.map(stringValue)
                for (index, annotation) in annotations.enumerated() where !preApplied.contains(index) {
                    guard let value = try resolvedPutAnnotationValue(
                        annotation,
                        fallbackValue: fallbackValue,
                        node: node,
                        params: params,
                        preferHTML: preferHTML,
                        state: state
                    ) else { continue }
                    storePutAnnotationValue(value, key: annotation.key, params: params)
                }
            }

            if getter == .stringList, returnedMaterializedString, let text = values.first as? String {
                // A makeUpRule literal is a scalar String, not a JSONPath
                // List<String>. Keep it scalar for any following JS/backend;
                // Android splits only after the whole SourceRule loop.
                currentValue = text
            } else if getter == .string, sourceRule.mode == .jsonPath,
                      index + 1 < rulesToEvaluate.endIndex,
                      rulesToEvaluate[index + 1].mode == .javaScript,
                      let text = jsonPathScalarString(values, rule: sourceRule) {
                currentValue = text
            } else {
                currentValue = sourceRuleValue(values, getter: getter, isURL: isURL, backend: sourceRule.mode.backend)
            }
            if sourceRule.mode == .javaScript {
                // JavaScript strings/objects are new values and must be
                // detected by the next backend. A bridge that returns an
                // existing DOM value can still carry its explicit identity.
                currentMarkupMode = markupMode(for: values)
            }
            state?.setResult(currentValue)
        }

        if splitFinalMaterializedString, let text = currentValue as? String {
            let strings = text.components(separatedBy: "\n")
            state?.setResult(strings)
            return strings
        }
        return currentValue
    }

    private func sourceRulesToEvaluate(
        _ sourceRules: [LegadoSourceRuleIR],
        getter: LegadoRuleGetterKind,
        state: LegadoRuleEvaluationState?
    ) -> ArraySlice<LegadoSourceRuleIR> {
        guard state?.contentOrigin == .nativeObject,
              getter == .string || getter == .stringList else {
            return sourceRules[...]
        }
        return sourceRules.prefix(1)
    }

    /// Android's SourceRule.makeUpRule stage. Keep @get and {{...}} expansion
    /// in one place so every typed backend receives the same materialized rule.
    private func materializeSourceRule(
        _ sourceRule: LegadoSourceRuleIR,
        getter: LegadoRuleGetterKind,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState?
    ) throws -> LegadoMaterializedSourceRule {
        let lifecycle = LegadoSourceRuleLifecycleProfile.profile(for: getter)
        let templateRule = sourceRule.backendRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard lifecycle.appliesMakeUpRule else {
            return LegadoMaterializedSourceRule(
                backendRule: templateRule,
                replacement: nil,
                didExpand: false
            )
        }
        let replacedGets = replacingInlineGetPlaceholders(in: templateRule, params: params)
        let savedResult = state?.result
        let expanded = try expandInlineJS(
            in: replacedGets,
            node: node,
            params: params,
            preferHTML: preferHTML,
            state: state
        )
        if let savedResult {
            state?.setResult(savedResult)
        }
        let expandedRule = expanded.value
        let components = legadoAndroidReplacementComponents(expandedRule)
        let backendRule = components.replacement == nil
            ? expandedRule.trimmingCharacters(in: .whitespacesAndNewlines)
            : components.rule
        return LegadoMaterializedSourceRule(
            backendRule: backendRule,
            replacement: components.replacement ?? sourceRule.replacement,
            didExpand: expanded.didExpand || replacedGets != templateRule
        )
    }

    private struct MaterializedRuleString {
        let value: String
    }

    private func evaluateSourceRule(
        _ sourceRule: LegadoSourceRuleIR,
        input: Any,
        node: LegadoRuleNode,
        getter: LegadoRuleGetterKind,
        state: LegadoRuleEvaluationState?,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        nativeObjectBranchEnabled: Bool = false,
        materializedSourceRule: LegadoMaterializedSourceRule? = nil
    ) throws -> [Any] {
        let materialized = try materializedSourceRule ?? materializeSourceRule(
            sourceRule,
            getter: getter,
            node: node,
            params: params,
            preferHTML: preferHTML,
            state: state
        )
        let materializedRule = materialized.backendRule
        let evaluationRule = backendRuleForEvaluation(
            sourceRule,
            materializedRule: materializedRule
        )

        if nativeObjectBranchEnabled,
           let directValue = nativeObjectDirectValue(
               for: nativeObjectLookupRule(
                   sourceRule,
                   materializedRule: materializedRule
               ),
               in: input
           ) {
            return [directValue]
        }
        if nativeObjectBranchEnabled {
            guard hasMultipleMakeUpSegments(sourceRule) else {
                // Android's NativeObject branch does not fall through to
                // JSoup/JSONPath when a literal key is absent. A missing key
                // therefore becomes an empty getter result rather than the
                // rule text (or a nested JSONPath lookup).
                return []
            }
            if hasMaterializedLiteralOutsidePlaceholder(sourceRule),
               !materializedRule.isEmpty {
                // NativeObject + more than one makeUp segment returns the
                // materialized SourceRule text directly on Android instead
                // of treating it as another object key.
                return [materializedRule]
            }
            return []
        }
        if sourceRule.mode == .javaScript {
            let output = try evaluateLegadoJS(
                script: materializedRule,
                result: input,
                params: params,
                state: state
            )
            return sourceRuleOutputObjects(output, getter: getter)
        }

        let parsingContext = LegadoRuleParsingContext(
            backend: sourceRule.mode.backend,
            getter: getter
        )
        let rawRule = evaluationRule
        if rawRule.isEmpty {
            if let values = input as? [Any] {
                return values
            }
            if let values = input as? NSArray {
                return values.map { $0 }
            }
            return [input]
        }

        // Regex mode has no combination grammar: `&&` is reserved for
        // match-to-field traversal and must remain an atomic backend rule.
        if sourceRule.mode == .regex {
            return try evaluateSingleRule(
                rawRule,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            ).map { $0 as Any }
        }

        if !(input is LegadoRegexMatchValue),
           let expression = parseableRuleExpression(
               rawRule,
               replacement: nil,
               getter: getter,
               node: node,
               parsingContext: parsingContext
           ) {
            let values = try evaluateTypedExpression(
                expression,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            )
            if values.isEmpty, materialized.didExpand {
                if getter == .stringList { return [MaterializedRuleString(value: materializedRule)] }
                return [materializedRule]
            }
            return values
        }

        let values = try evaluateTypedAtomOrFallback(
            rawRule,
            node: node,
            params: params,
            preferHTML: preferHTML,
            state: state,
            parsingContext: parsingContext
        )
        if values.isEmpty, materialized.didExpand {
            if getter == .stringList { return [MaterializedRuleString(value: materializedRule)] }
            return [materializedRule]
        }
        return values
    }

    private func backendRuleForEvaluation(
        _ sourceRule: LegadoSourceRuleIR,
        materializedRule: String
    ) -> String {
        guard sourceRule.backendSyntax == .regex,
              !materializedRule.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(":") else {
            return materializedRule
        }
        // The all-in-one `:` marker is consumed into SourceRule mode by
        // Android. The regex evaluator still needs the marker to distinguish
        // a match-to-field `&&` traversal from the ordinary parallel operator.
        return ":\(materializedRule)"
    }

    private func evaluateTypedAtomOrFallback(
        _ rawRule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState?,
        parsingContext: LegadoRuleParsingContext
    ) throws -> [Any] {
        let expression = ruleParser.parse(rawRule, context: parsingContext)
        if expressionIsSafeForIR(expression) {
            return try evaluateTypedExpression(
                expression,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            )
        }

        let values = try evaluateSingleRule(
            rawRule,
            node: node,
            params: params,
            preferHTML: preferHTML,
            state: state,
            parsingContext: parsingContext
        )
        return values.map { $0 as Any }
    }

    /// Typed counterpart of `evaluateStringExpression`. JSONPath and JS
    /// branches deliberately keep dictionaries/arrays as `Any` so a later
    /// SourceRule can inspect them through `result.foo` or `$.items[0]`.
    private func evaluateTypedExpression(
        _ expression: LegadoRuleExpression,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState?,
        parsingContext: LegadoRuleParsingContext
    ) throws -> [Any] {
        switch expression {
        case let .atom(atom):
            let nested = ruleParser.parse(atom.raw, context: parsingContext)
            if !isAtomicExpression(nested) {
                return try evaluateTypedExpression(
                    nested,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
            }
            if parsingContext.backend == .jsonPath {
                return evaluateJSONValues(
                    atom.raw,
                    node: node,
                    getter: parsingContext.getter
                )
            }
            let expanded = try expandInlineJS(
                in: atom.raw,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state
            )
            let values = try evaluateSingleRule(
                expanded.value,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            )
            if values.isEmpty, expanded.didExpand {
                return [expanded.value]
            }
            return values.map { $0 as Any }
        case let .fallback(branches):
            for branch in branches {
                let values = try evaluateTypedExpression(
                    branch,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
                if fallbackBranchHasValue(values, parsingContext: parsingContext) {
                    return values
                }
            }
            return []
        case let .parallel(branches):
            return try branches.flatMap {
                let values = try evaluateTypedExpression(
                    $0,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
                if parsingContext.backend == .jsonPath, parsingContext.getter == .string {
                    // Android invokes getString for each && branch before
                    // joining. These arrays are query results, not nested
                    // JSONArray items of a single query's result list.
                    return values.map(androidJSONPathStringValue).filter { !$0.isEmpty }.map { $0 as Any }
                }
                return values
            }
        case let .interleave(branches):
            let groups = try branches.map {
                try evaluateTypedExpression(
                    $0,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
            }
            switch parsingContext.backend {
            case .jsonPath:
                return interleaveJSONPathRuleResults(groups)
            case .jsoup:
                return interleaveJSoupRuleResults(groups)
            case .xpath:
                return interleaveXPathRuleResults(groups)
            default:
                return interleaveRuleResults(groups)
            }
        case let .replacement(inner, replacement):
            let values = try evaluateTypedExpression(
                inner,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            )
            let replaceRule = LegadoReplaceRule(
                pattern: replacement.pattern,
                replacement: replacement.replacement,
                replaceFirst: replacement.replaceFirst
            )
            let stringify: (Any) -> String = parsingContext.backend == .jsonPath
                ? androidJSONPathStringValue
                : stringValue
            return values.map { applyReplaceRule(stringify($0), replaceRule: replaceRule) as Any }
        }
    }

    private func evaluateJSONValues(
        _ rawRule: String,
        node: LegadoRuleNode,
        getter: LegadoRuleGetterKind
    ) -> [Any] {
        let rule = stripRuleModePrefix(rawRule).trimmingCharacters(in: .whitespacesAndNewlines)
        let object = decodedJSONNodeValue(node.value)
        guard !rule.isEmpty else { return [object] }
        if let interpolated = interpolateJSONTemplate(rule, object: object) {
            return [interpolated]
        }
        if let dictionary = object as? [String: Any],
           !rule.hasPrefix("$.") && !rule.hasPrefix("$[") {
            if let direct = dictionary[rule] { return [direct] }
            if let direct = dictionary[rule.replacingOccurrences(of: "@", with: "")] {
                return [direct]
            }
        }
        let jsonValue = (node.value as? String).map { jsonPathParser.read(at: rule, inJSON: $0) }
            ?? jsonPathParser.read(at: rule, in: object)
        if getter == .elements || getter == .stringList,
           let values = jsonValue as? [Any] {
            return values
        }
        if let value = jsonValue {
            // AnalyzeByJSonPath.getList() returns no elements for a direct
            // JSON null: the typed ArrayList read is nullable and the
            // enclosing getElements() path exposes an empty collection.
            // Keep null observable for object/string getters, where the
            // Android conversion happens at the final getter boundary.
            if getter == .elements, value is NSNull {
                return []
            }
            return [value]
        }
        return []
    }

    private func isEmptyRuleValue(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if let string = value as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let array = value as? [Any] { return array.isEmpty }
        if let array = value as? NSArray { return array.count == 0 }
        return false
    }

    /// Android JSONPath fallback checks depend on the getter's result shape.
    /// String-list/list getters stop on any non-empty list, even when its
    /// sole item is an empty string; string getter checks joined text without
    /// trimming whitespace first.
    private func jsonPathFallbackHasValue(
        _ values: [Any],
        getter: LegadoRuleGetterKind
    ) -> Bool {
        guard !values.isEmpty else { return false }
        // Jayway returns JSON null as a nullable value. Android's getter
        // catches the resulting toString/read failure and treats that branch
        // as empty, so it must not win `||` even for list-shaped getters.
        if values.count == 1, values[0] is NSNull {
            return false
        }
        switch getter {
        case .string:
            return !values.map(stringValue).joined(separator: "\n").isEmpty
        case .stringList, .elements:
            return true
        case .element:
            return values.contains { !isEmptyRuleValue($0) }
        }
    }

    private func fallbackBranchHasValue(
        _ values: [Any],
        parsingContext: LegadoRuleParsingContext
    ) -> Bool {
        if parsingContext.backend == .jsonPath {
            return jsonPathFallbackHasValue(values, getter: parsingContext.getter)
        }
        return !values.isEmpty && values.contains(where: { !isEmptyRuleValue($0) })
    }

    /// Match the Android string getter for numbers and single scalar query
    /// matches passed to JS, while keeping structured SourceRule chains typed.
    private func jsonPathScalarString(_ values: [Any], rule: LegadoSourceRuleIR) -> String? {
        guard values.count == 1, let result = values.first else { return nil }
        let scalar: Any
        if let matches = result as? [Any] {
            guard Self.preservesIndefiniteJSONPathList(rule: rule.mode, ruleText: rule.backendRule, value: result),
                  matches.count == 1, let match = matches.first else { return nil }
            scalar = match
        } else {
            scalar = result
        }
        if let text = scalar as? String { return text }
        guard let number = scalar as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return androidJSONPathStringValue(number)
    }

    private func sourceRuleValue(
        _ values: [Any],
        getter: LegadoRuleGetterKind,
        isURL: Bool = false,
        backend: LegadoRuleBackend? = nil
    ) -> Any {
        guard !values.isEmpty else {
            if getter == .string || getter == .element {
                return ""
            }
            return [Any]()
        }
        if getter == .string || getter == .element {
            if isURL && backend == .jsoup {
                return values.first ?? ""
            }
            return values.count == 1 ? values[0] : values
        }
        return values.count == 1 ? values[0] : values
    }

    private func sourceRuleOutputObjects(_ output: Any, getter: LegadoRuleGetterKind) -> [Any] {
        // AnalyzeRule keeps a JavaScript scalar as one `Any` result, while a
        // getter that already produced a List must retain its item boundary.
        // In particular, Jsoup textNodes/html may contain embedded newlines;
        // flatten the outer list but never split its individual strings.
        switch output {
        case let array as [Any]: return array
        case let array as NSArray: return array.map { $0 }
        default: return [output]
        }
    }

    private func sourceRuleOutputValues(
        _ output: Any,
        getter: LegadoRuleGetterKind,
        backend: LegadoRuleBackend?
    ) -> [String] {
        if backend == .jsonPath, getter == .stringList {
            return androidJSONPathStringList(output)
        }
        if backend == .jsonPath, getter == .string {
            // AnalyzeByJSonPath.getString joins the result List's item
            // toString() values, so keep the List intact through conversion.
            // Flattening first would erase json-smart null's "null" text and
            // would stringify a selected map as encoded JSON.
            return [androidJSONPathStringValue(output)]
        }
        let stringify: (Any) -> String = backend == .jsonPath
            ? androidJSONPathStringValue
            : stringValue
        return sourceRuleOutputObjects(output, getter: getter).flatMap { value in
            if getter == .stringList {
                // Android JSoup/XPath/JSON getters already return a List for
                // getStringList. Preserve embedded newlines in one element
                // (notably `textNodes` and `html`) instead of splitting a
                // list item as though the whole getter returned a String.
                if backend == .jsoup || backend == .xpath {
                    return [stringify(value)]
                }
                return stringify(value).components(separatedBy: .newlines)
            }
            return [stringify(value)]
        }
    }

    private func parseSourceRules(
        _ rule: String,
        explicitMode: LegadoSourceRuleMode?,
        context: LegadoSourceRuleParseContext
    ) -> [LegadoSourceRuleIR] {
        // An explicit JavaScript mode may still carry Android's angle-bracket
        // chain (`<js>...</js>$.data`). Let the SourceRule splitter preserve
        // the remainder instead of handing the entire tagged string to the JS
        // evaluator as one script.
        if explicitMode == .javaScript,
           rule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("<js>"),
           rule.range(of: "</js>", options: [.caseInsensitive]) != nil {
            return sourceRuleParser.parseChain(rule, context: context)
        }
        if let explicitMode {
            return [sourceRuleParser.parse(rule, mode: explicitMode)]
        }
        return sourceRuleParser.parseChain(rule, context: context)
    }

    private func javaGetterSourceRules(
        rule: String,
        context: LegadoSourceRuleParseContext
    ) -> [LegadoSourceRuleIR] {
        let cacheKey = rule
        guard !cacheKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        if let cached = javaGetterSourceRuleCache[cacheKey] {
            return cached
        }
        let parsed = sourceRuleParser.parseChain(cacheKey, context: context)
        if javaGetterSourceRuleCache.count >= maxRuleCacheEntries,
           let victim = javaGetterSourceRuleCache.keys.first {
            javaGetterSourceRuleCache.removeValue(forKey: victim)
        }
        javaGetterSourceRuleCache[cacheKey] = parsed
        return parsed
    }

    func strings(
        rule rawRule: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool = false,
        isURL: Bool = false,
        unescape: Bool = false,
        state: LegadoRuleEvaluationState? = nil,
        getter: LegadoRuleGetterKind = .stringList,
        sourceRuleMode: LegadoSourceRuleMode? = nil,
        sourceRuleContext: LegadoSourceRuleParseContext? = nil,
        sourceRuleOverride: [LegadoSourceRuleIR]? = nil,
        rawOutputObserver: ((Any) -> Void)? = nil
    ) throws -> [String] {
        try stringsDetailed(
            rule: rawRule,
            node: node,
            params: params,
            preferHTML: preferHTML,
            isURL: isURL,
            unescape: unescape,
            state: state,
            getter: getter,
            sourceRuleMode: sourceRuleMode,
            sourceRuleContext: sourceRuleContext,
            sourceRuleOverride: sourceRuleOverride,
            rawOutputObserver: rawOutputObserver
        ).values
    }

    private func stringsDetailed(
        rule rawRule: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool = false,
        isURL: Bool = false,
        unescape: Bool = false,
        state: LegadoRuleEvaluationState? = nil,
        getter: LegadoRuleGetterKind = .stringList,
        sourceRuleMode: LegadoSourceRuleMode? = nil,
        sourceRuleContext: LegadoSourceRuleParseContext? = nil,
        sourceRuleOverride: [LegadoSourceRuleIR]? = nil,
        rawOutputObserver: ((Any) -> Void)? = nil
    ) throws -> (values: [String], backend: LegadoRuleBackend?) {
        guard let normalized = rawRule?.trimmingCharacters(in: .whitespacesAndNewlines), !normalized.isEmpty else {
            return (values: [], backend: nil)
        }
        let started = Date()

        // SourceRule's `<js>`/`@js:` segments are separate Android rules, not
        // a special suffix of the preceding CSS/XPath expression. Every
        // getter now enters the stateful IR executor so each segment receives
        // the previous segment's typed result and applies its getter profile.
        let parseContext = sourceRuleContext
            ?? state?.sourceRuleParseContext
            ?? LegadoSourceRuleParseContext(content: state?.content ?? node.value)
        let sourceRules = sourceRuleOverride ?? parseSourceRules(
            normalized,
            explicitMode: sourceRuleMode,
            context: parseContext
        )
        if !sourceRules.isEmpty {
            let initialValue = state?.content ?? node.value
            let initialMarkupMode = state?.contentMarkupMode ?? node.markupMode
            let evaluatedSourceRules = sourceRulesToEvaluate(
                sourceRules,
                getter: getter,
                state: state
            )
            let output = try evaluateSourceRuleChain(
                sourceRules,
                initialValue: initialValue,
                initialMarkupMode: initialMarkupMode,
                getter: getter,
                state: state,
                params: params,
                preferHTML: preferHTML,
                isURL: isURL,
                baseURL: node.baseURL,
                redirectURL: node.redirectURL,
                initialNode: node
            )
            rawOutputObserver?(output)
            let finalNode = LegadoRuleNode(
                value: output,
                baseURL: state?.baseURL ?? node.baseURL,
                redirectURL: state?.redirectURL ?? node.redirectURL,
                markupMode: state?.contentMarkupMode ?? node.markupMode
            )
            let evaluatedBackend = evaluatedSourceRules.last?.mode.backend
            var values = normalizedRuleValues(
                sourceRuleOutputValues(
                    output,
                    getter: getter,
                    backend: evaluatedBackend
                ),
                replaceRule: nil,
                node: finalNode,
                isURL: isURL,
                unescape: unescape,
                splitNewlines: getter == .stringList
                    && evaluatedBackend == .javaScript,
                getter: getter,
                backend: evaluatedBackend
            )
            // Android's URL string getter only takes the first value for the
            // JSoup default backend. JSONPath/XPath return their backend
            // string (which may be a newline-joined list) and resolve that
            // complete string as the URL result. Keep the joined value in a
            // single getter result so duplicates and ordering are preserved.
            if isURL,
               getter == .string,
               let backend = evaluatedBackend,
               backend == .jsonPath || backend == .xpath,
               !values.isEmpty {
                values = [values.joined(separator: "\n")]
            }
            if let override = recordTrace(
                params: params,
                ruleKind: isURL ? "url" : "string",
                rule: normalized,
                input: node.value,
                output: values,
                started: started
            ) {
                values = override
            }
            state?.setResult(values.count == 1 ? values[0] : values)
            return (values: values, backend: evaluatedBackend)
        }

        return (values: [], backend: nil)
    }

    /// Commit C adapter: route all non-JavaScript/non-regex expressions through
    /// the Android scanner IR. The parser intentionally has no fixed operator
    /// precedence; nested tails are reparsed when an atom is evaluated.
    private func ruleParsingContext(
        for rule: String,
        getter: LegadoRuleGetterKind,
        node: LegadoRuleNode?,
        sourceRuleMode: LegadoSourceRuleMode? = nil
    ) -> LegadoRuleParsingContext {
        _ = node
        let mode = sourceRuleMode ?? sourceRuleParser.parse(rule).mode
        return LegadoRuleParsingContext(backend: mode.backend, getter: getter)
    }

    private func parseableRuleExpression(
        _ rule: String,
        replacement: LegadoReplaceRule?,
        getter: LegadoRuleGetterKind,
        node: LegadoRuleNode,
        parsingContext: LegadoRuleParsingContext? = nil
    ) -> LegadoRuleExpression? {
        guard !isJavaScriptRule(rule), !isRegexTraversalRule(rule) else { return nil }
        let context = parsingContext ?? ruleParsingContext(for: rule, getter: getter, node: node)
        let expression = ruleParser.parse(rule, context: context)
        guard expressionIsSafeForIR(expression) else { return nil }
        guard let replacement else { return expression }
        return .replacement(
            expression,
            LegadoReplacement(
                pattern: replacement.pattern,
                replacement: replacement.replacement,
                replaceFirst: replacement.replaceFirst
            )
        )
    }

    private func expressionIsSafeForIR(_ expression: LegadoRuleExpression) -> Bool {
        switch expression {
        case let .atom(atom):
            let trimmed = atom.raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isJavaScriptRule(trimmed),
                  atom.prefix != .javascript,
                  atom.putAnnotations.isEmpty else {
                return false
            }
            // `:pattern&&field` is Android regex match-to-field traversal,
            // not the normal parallel operator.
            return !(trimmed.hasPrefix(":") && trimmed.contains("&&"))
        case let .fallback(branches), let .parallel(branches), let .interleave(branches):
            return branches.allSatisfy(expressionIsSafeForIR)
        case let .replacement(inner, _):
            return expressionIsSafeForIR(inner)
        }
    }

    private func isRegexTraversalRule(_ rule: String) -> Bool {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(":") && trimmed.contains("&&")
    }

    private func isAtomicExpression(_ expression: LegadoRuleExpression) -> Bool {
        if case .atom = expression {
            return true
        }
        return false
    }

    private func evaluateStringExpression(
        _ expression: LegadoRuleExpression,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState?,
        parsingContext: LegadoRuleParsingContext
    ) throws -> [String] {
        switch expression {
        case let .atom(atom):
            let nestedExpression = ruleParser.parse(atom.raw, context: parsingContext)
            if !isAtomicExpression(nestedExpression) {
                return try evaluateStringExpression(
                    nestedExpression,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
            }
            let expanded = try expandInlineJS(
                in: atom.raw,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state
            )
            let values = try evaluateSingleRule(
                expanded.value,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            )
            if values.isEmpty, expanded.didExpand {
                return [expanded.value]
            }
            return values
        case let .fallback(branches):
            for branch in branches {
                let values = try evaluateStringExpression(
                    branch,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
                let hasValue = parsingContext.backend == .jsonPath
                    ? jsonPathFallbackHasValue(values, getter: parsingContext.getter)
                    : values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if hasValue {
                    return values
                }
            }
            return []
        case let .parallel(branches):
            return try branches.flatMap {
                try evaluateStringExpression(
                    $0,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
            }
        case let .interleave(branches):
            let groups = try branches.map {
                try evaluateStringExpression(
                    $0,
                    node: node,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    parsingContext: parsingContext
                )
            }
            switch parsingContext.backend {
            case .jsonPath:
                return interleaveJSONPathRuleResults(groups)
            case .jsoup:
                return interleaveJSoupRuleResults(groups)
            case .xpath:
                return interleaveXPathRuleResults(groups)
            default:
                return interleaveRuleResults(groups)
            }
        case let .replacement(inner, replacement):
            let values = try evaluateStringExpression(
                inner,
                node: node,
                params: params,
                preferHTML: preferHTML,
                state: state,
                parsingContext: parsingContext
            )
            let replaceRule = LegadoReplaceRule(
                pattern: replacement.pattern,
                replacement: replacement.replacement,
                replaceFirst: replacement.replaceFirst
            )
            return values.map { applyReplaceRule($0, replaceRule: replaceRule) }
        }
    }

    private func storePutAnnotationValue(
        _ value: String,
        key: String,
        params: LegadoRuntimeParams
    ) {
        let scopeID = legadoPutScopeID(params: params)
        putGetVariableSet(value, for: putGetVariableKey(key, scopeID: scopeID))
        javaScriptRuntime.setLegadoVariable(
            sourceKey: scopeID,
            key: key,
            value: value
        )
    }

    func replacingString(rule rawRule: String?, input: String, baseURL: String, params: LegadoRuntimeParams) throws -> String {
        guard let normalized = rawRule?.trimmingCharacters(in: .whitespacesAndNewlines), !normalized.isEmpty else {
            return input
        }
        let (baseRule, replaceRule) = splitReplaceRule(normalized)
        if baseRule.isEmpty, replaceRule != nil {
            return applyReplaceRule(input, replaceRule: replaceRule)
        }
        let node = LegadoRuleNode(value: input, baseURL: baseURL)
        return try string(rule: normalized, node: node, params: params)
    }

    /// Captures the chapter-local variables written while evaluating the
    /// current TOC entry. This is the iOS counterpart of Android's
    /// BookChapter.variableMap handoff; it intentionally does not alter the
    /// native java.put/get lookup or storage rules.
    func chapterRuleVariables(for params: LegadoRuntimeParams) -> [String: String] {
        guard let chapterScopeID = params.ruleScope.chapterScopeID else { return [:] }
        return javaScriptRuntime.legadoVariableSnapshot(sourceKey: chapterScopeID)
    }

    private func recordTrace(
        params: LegadoRuntimeParams,
        ruleKind: String,
        rule: String,
        input: Any,
        output: [String],
        started: Date
    ) -> [String]? {
        guard let override = SourceRuleDebugTrace.recorder?.record(
            sourceKey: params.source.bookSourceUrl,
            actionID: params.extras["actionID"] as? String ?? "",
            ruleKind: ruleKind,
            rule: rule,
            input: input,
            output: output,
            elapsedMs: Int(Date().timeIntervalSince(started) * 1_000)
        ) else {
            return nil
        }
        let scopeID = legadoPutScopeID(params: params)
        for (key, value) in override.variables {
            putGetVariableSet(value, for: putGetVariableKey(key, scopeID: scopeID))
            javaScriptRuntime.setLegadoVariable(
                sourceKey: scopeID,
                key: key,
                value: value
            )
        }
        return override.output
    }

    private func normalizedRuleValues(
        _ values: [String],
        replaceRule: LegadoReplaceRule?,
        node: LegadoRuleNode,
        isURL: Bool,
        unescape: Bool,
        splitNewlines: Bool = false,
        getter: LegadoRuleGetterKind = .stringList,
        backend: LegadoRuleBackend? = nil
    ) -> [String] {
        var candidateValues = values
        if (isURL && getter == .stringList) || splitNewlines {
            // Android getStringList treats a string result as a newline
            // separated list before URL normalization. getString(isUrl) does
            // not split: it resolves the whole string once with
            // getAbsoluteURL (AnalyzeRule.kt getString), so a multi-line
            // `url,{options}` value keeps its option JSON intact.
            candidateValues = values.flatMap { value in
                value.components(separatedBy: .newlines)
            }
        }
        let preserveJSONPathValues = backend == .jsonPath && !isURL
        let preserveJavaScriptStringValues = backend == .javaScript
            && getter == .string
            && !isURL
        var output = candidateValues
        output = output
            .map { applyReplaceRule($0, replaceRule: replaceRule) }
            .map { unescape ? LegadoContentPostProcessor.html4UnescapedIfNeeded($0) : $0 }
        if !preserveJSONPathValues && !preserveJavaScriptStringValues {
            // Values arrive chain-finalized: jsoup/xpath edges were already
            // trimmed before `##` replacement inside the chain, and Android
            // never trims after replacement (staged rule full-text oracle:
            // feius trailing spaces, corpus18 tail). Only drop empties here.
            output = output.filter { !$0.isEmpty }
        }
        if isURL {
            output = output.compactMap { normalizedURLValue($0, baseURL: node.redirectURL) }
            if getter == .stringList {
                var seen = Set<String>()
                output = output.filter { seen.insert($0).inserted }
            }
        }
        return output
    }

    private func normalizedURLValue(_ value: String, baseURL: String) -> String? {
        let (urlPart, optionPart) = splitURLRequestOptions(value)
        let resolvedURL = LegadoModelURL.absolute(base: baseURL, relative: urlPart)
        guard !resolvedURL.isEmpty else { return nil }
        guard let optionPart else {
            return resolvedURL
        }
        return "\(resolvedURL),\(optionPart)"
    }

    private func splitURLRequestOptions(_ raw: String) -> (String, String?) {
        guard let range = raw.range(of: #"\s*,\s*(?=\{)"#, options: .regularExpression) else {
            return (raw.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let url = raw[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let options = raw[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(url), String(options))
    }

    func makeRuleEvaluationState(
        content: Any,
        baseURL: String,
        redirectURL: String? = nil,
        params: LegadoRuntimeParams,
        markupMode: LegadoMarkupMode = .auto,
        contentOrigin: LegadoContentOrigin = .normal,
        analyzeRuleIsJSON: Bool? = nil
    ) -> LegadoRuleEvaluationState {
        LegadoRuleEvaluationState(
            content: content,
            baseURL: baseURL,
            redirectURL: redirectURL,
            markupMode: markupMode,
            contentOrigin: contentOrigin,
            analyzeRuleIsJSON: analyzeRuleIsJSON,
            ruleScope: params.ruleScope
        )
    }

    /// Android `AnalyzeRule.getString(rule, mContent, isUrl)` / unescape overload.
    func javaGetString(
        rule: String?,
        mContent: Any?,
        hasExplicitContent: Bool,
        isURL: Bool,
        unescape: Bool,
        contentOrigin: LegadoContentOrigin? = nil,
        state: LegadoRuleEvaluationState,
        params: LegadoRuntimeParams
    ) throws -> String {
        if isBlankJavaGetterRule(rule) {
            return ""
        }
        let context = javaGetterEvaluationContext(
            mContent: mContent,
            hasExplicitContent: hasExplicitContent,
            state: state,
            contentOrigin: contentOrigin
        )
        // Android splits/caches SourceRule before substituting the optional
        // mContent. The mode therefore comes from the live AnalyzeRule
        // content (its isJSON flag), while the derived getter state supplies
        // only the object being evaluated.
        // Android string getters use splitSourceRule(rule), not the
        // all-in-one element path.  Keep the cache's parse profile distinct
        // from getElement(s), which reparses with allInOne enabled.
        let sourceRuleContext = state.makeSourceRuleParseContext(allInOne: false)
        let sourceRuleOverride = javaGetterSourceRules(
            rule: rule ?? "",
            context: sourceRuleContext
        )
        var rawOutput: Any?
        let value = try string(
            rule: rule,
            node: context.node,
            params: params,
            isURL: isURL,
            unescape: unescape,
            state: context.state,
            sourceRuleContext: sourceRuleContext,
            sourceRuleOverride: sourceRuleOverride,
            rawOutputObserver: { rawOutput = $0 }
        )
        // Rhino NativeObject.toString() is `[object Object]`. Provider maps
        // returned by JSONPath are ordinary objects and use their normal
        // backend getter semantics instead; the explicit origin marker keeps
        // those two paths distinct after JavaScriptCore bridging.
        if context.state.contentOrigin == .nativeObject,
           isDictionaryLike(rawOutput) {
            return "[object Object]"
        }
        if isURL,
           context.state.content is LegadoJSArrayValue,
           let rawOutput,
           let rawValue = sourceRuleOutputValues(
               rawOutput,
               getter: .string,
               backend: nil
           ).first {
            // Android's NativeArray URL getter keeps the raw SourceRule
            // result for this bridge value instead of resolving it against
            // the redirect URL. Preserve that observable edge behavior after
            // the rule chain has had a chance to execute.
            return rawValue
        }
        return value
    }

    /// Android `AnalyzeRule.getStringList(rule, mContent, isUrl)`.
    /// Empty rules return `null`; a valid rule that matches nothing returns `[]`.
    func javaGetStringList(
        rule: String?,
        mContent: Any?,
        hasExplicitContent: Bool,
        isURL: Bool,
        contentOrigin: LegadoContentOrigin? = nil,
        state: LegadoRuleEvaluationState,
        params: LegadoRuntimeParams
    ) throws -> [Any]? {
        if isBlankJavaGetterRule(rule) {
            return nil
        }
        let context = javaGetterEvaluationContext(
            mContent: mContent,
            hasExplicitContent: hasExplicitContent,
            state: state,
            contentOrigin: contentOrigin
        )
        // Keep SourceRule mode resolution tied to AnalyzeRule.content, not
        // the temporary mContent object (see javaGetString above).
        let sourceRuleContext = state.makeSourceRuleParseContext(allInOne: false)
        let sourceRuleOverride = javaGetterSourceRules(
            rule: rule ?? "",
            context: sourceRuleContext
        )
        var rawOutput: Any?
        let values = try strings(
            rule: rule,
            node: context.node,
            params: params,
            isURL: isURL,
            unescape: false,
            state: context.state,
            getter: .stringList,
            sourceRuleContext: sourceRuleContext,
            sourceRuleOverride: sourceRuleOverride,
            rawOutputObserver: { rawOutput = $0 }
        )
        // Android's NativeObject getStringList returns the raw property only
        // when it is a List. A nested object therefore becomes null rather
        // than a one-item JSON string list.
        if context.state.contentOrigin == .nativeObject,
           isDictionaryLike(rawOutput) {
            return nil
        }
        if isURL,
           context.state.content is LegadoJSArrayValue,
           let rawOutput {
            // See javaGetString: NativeArray URL list getters expose the
            // post-rule raw values, not URL-normalized values.
            return sourceRuleOutputValues(
                rawOutput,
                getter: .stringList,
                backend: nil
            )
        }
        return values
    }

    /// Android `AnalyzeRule.getElement(ruleStr)`. No mContent overload.
    func javaGetElement(
        rule: String?,
        state: LegadoRuleEvaluationState,
        params: LegadoRuntimeParams
    ) throws -> Any? {
        if isBlankJavaGetterRule(rule) {
            return nil
        }
        let output = try evaluateJavaElementGetter(
            rule: rule ?? "",
            getter: .element,
            state: state,
            params: params
        )
        if let typedCollection = javaElementBridgeCollection(output) {
            return typedCollection
        }
        return javaBridgeElementValue(output)
    }

    /// Android `AnalyzeRule.getElements(ruleStr)`. No mContent overload.
    func javaGetElements(
        rule: String?,
        state: LegadoRuleEvaluationState,
        params: LegadoRuntimeParams
    ) throws -> [Any] {
        if isBlankJavaGetterRule(rule) {
            return []
        }
        let output = try evaluateJavaElementGetter(
            rule: rule ?? "",
            getter: .elements,
            state: state,
            params: params
        )
        if let typedElements = javaElementBridgeItems(output) {
            if typedElements.isEmpty {
                return [[
                    "__legadoJavaElementCollectionEmpty": true,
                    "backend": javaElementBridgeBackend(output)
                ]]
            }
            return typedElements.map(javaElementBridgeRepresentation)
        }
        return javaBridgeList(output)
    }

    /// Evaluates a sequence of Android AnalyzeRule source rules against one
    /// mutable state object. Every subsequent CSS/XPath/JSONPath/JS step sees
    /// the previous step's result, while setContent also invalidates the
    /// parser generation and replaces the active content.
    func evaluateRuleChain(
        content: Any,
        rules: [String],
        baseURL: String,
        redirectURL: String? = nil,
        params: LegadoRuntimeParams,
        contentOrigin: LegadoContentOrigin = .normal
    ) throws -> Any {
        let state = makeRuleEvaluationState(
            content: content,
            baseURL: baseURL,
            redirectURL: redirectURL,
            params: params,
            contentOrigin: contentOrigin
        )
        for (ruleIndex, rawRule) in rules.enumerated() {
            let rule = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rule.isEmpty else { continue }
            let sourceRules = sourceRuleParser.parseChain(
                rule,
                context: state.makeSourceRuleParseContext(allInOne: true)
            )
            _ = try evaluateSourceRuleChain(
                sourceRules,
                initialValue: state.result,
                initialMarkupMode: .auto,
                getter: .string,
                state: state,
                params: params,
                preferHTML: false,
                // `evaluateRuleChain` models several SourceRule segments in
                // one stateful getter. NativeObject direct access is decided
                // at that getter's entry, so a setContent(object) in an
                // earlier segment must not switch later segments to the
                // separate getter branch.
                nativeObjectBranchEnabledOverride: ruleIndex == 0 ? nil : false
            )
        }
        return state.result
    }

    private struct PreparedLegadoEvaluation {
        let normalizedScript: String
        let body: String
        let dictionary: [String: Any]
        let evaluationState: LegadoRuleEvaluationState
    }

    private func prepareLegadoEvaluation(
        script rawScript: String,
        result: Any?,
        params: LegadoRuntimeParams,
        state: LegadoRuleEvaluationState?
    ) -> PreparedLegadoEvaluation {
        let normalizedScript = normalizedLegadoJavaScript(rawScript)
        let body = legadoJavaScriptBodyTrackingCompletionAssignments(
            legadoJavaScriptBodyCapturingCompletionExpressions(normalizedScript)
        )
        var dictionary = params.dictionaryValue
        dictionary["hasBaseSourceResultContext"] = result != nil && !(result is NSNull)
        let evaluationState: LegadoRuleEvaluationState
        let preservesProvidedSourceAlias: Bool
        if let state {
            evaluationState = state
            preservesProvidedSourceAlias = false
        } else {
            let initialContent: Any = {
                if let content = dictionary["content"], !(content is NSNull) {
                    return content
                }
                if let result, !(result is NSNull) {
                    return result
                }
                if let src = dictionary["src"], !(src is NSNull) {
                    return src
                }
                return ""
            }()
            evaluationState = makeRuleEvaluationState(
                content: initialContent,
                baseURL: params.baseURL,
                redirectURL: params.redirectURL,
                params: params
            )
            // `src` is an Android runtime alias supplied by the caller. Keep
            // an explicit extras value visible to JavaScript; it is not an
            // instruction to replace the AnalyzeRule content used by getters.
            preservesProvidedSourceAlias = dictionary["src"] != nil
        }
        dictionary["content"] = evaluationState.content
        if !preservesProvidedSourceAlias {
            dictionary["src"] = evaluationState.content
        }
        dictionary["baseUrl"] = evaluationState.baseURL
        dictionary["redirectUrl"] = evaluationState.redirectURL
        dictionary["redirectURL"] = evaluationState.redirectURL
        return PreparedLegadoEvaluation(
            normalizedScript: normalizedScript,
            body: body,
            dictionary: dictionary,
            evaluationState: evaluationState
        )
    }

    // Constant patterns are shared; failed compilation keeps each caller's fallback.
    private static let sessionFunctionRegistrationRegex = try? NSRegularExpression(
        pattern: #"(?m)^function\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*\("#
    )
    private static let legadoSplitInputRegex = try? NSRegularExpression(
        pattern: #"\bresult\s*\.\s*split\s*\("#,
        options: .caseInsensitive
    )
    /// Call sites that coerce `result` to a string.
    ///
    /// ★ 对标 Android：上一段 jsoup/XPath/JSONPath 规则交给 `@js:` 的是一个 Java `List`
    /// （Rhino 里的 `NativeJavaObject`），它的字符串形态是 `AbstractCollection.toString()`，
    /// 空列表就是 `"[]"`；JavaScriptCore 的原生数组同样的值却被转成空串。
    /// `String(result)` 之外，`JSON.parse(result)` 与字符串拼接也会触发这条差异
    /// （第一版主网：章节没有分页元素时 `JSON.parse(result)` 抛 `Unexpected EOF`，
    /// Android 拿到 `"[]"` 正常解析出空数组）。
    private static let legadoStringifiesResultRegex = try? NSRegularExpression(
        pattern: #"\bString\s*\(\s*result\s*\)"#
            + #"|\bJSON\s*\.\s*parse\s*\(\s*result\s*\)"#
            + #"|\bresult\s*\+\s*(?:""|'')"#
            + #"|(?:""|'')\s*\+\s*result\b"#,
        options: .caseInsensitive
    )
    private static let legadoVarResultRegex = try? NSRegularExpression(
        pattern: #"\bvar\s+result\b"#
    )
    private static let legadoLexicalResultRegex = try? NSRegularExpression(
        pattern: #"\b(let|const)\s+result\b"#
    )
    private static let standaloneLegadoExpressionRegex = try? NSRegularExpression(
        pattern: #"[\p{L}_$][\p{L}\p{N}_$]*\s*([+?:]|\(|\[|\.)"#
    )
    private static let bareIdentifierCompletionRegex = try? NSRegularExpression(
        pattern: #"^[\p{L}_$][\p{L}\p{N}_$]*$"#
    )
    private static let androidLegacyFunctionHeaderRegex = try? NSRegularExpression(
        pattern: #"\bfunction\s+[A-Za-z_$][A-Za-z0-9_$]*\s*\(([^)]*)\)\s*\{"#
    )
    private static let androidLegacyParameterNameRegex = try? NSRegularExpression(
        pattern: #"^[A-Za-z_$][A-Za-z0-9_$]*$"#
    )
    private static let implicitConditionalReturnRegex = try? NSRegularExpression(
        pattern: #"(?s)^if\s*\((.+?)\)\s*\{\s*(.*?)\s*\}\s*else\s*\{\s*(.*?)\s*\}$"#
    )

    /// 脚本顶层（行首）声明的函数名 → `try { this.f = f } catch (_) {}`，登记到会话对象上。
    static func sessionFunctionRegistration(for body: String) -> String {
        guard let regex = Self.sessionFunctionRegistrationRegex else {
            return ""
        }
        let ns = body as NSString
        var seen = Set<String>()
        var lines: [String] = []
        for match in regex.matches(in: body, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges == 2 {
            let name = ns.substring(with: match.range(at: 1))
            guard seen.insert(name).inserted else { continue }
            lines.append("try { this.\(name) = \(name); } catch (__legadoRegistrationError) {}")
        }
        return lines.joined(separator: " ")
    }

    private static let legadoWrappedScriptCache: NSCache<JSRuntime.ScriptCacheKey, JSRuntime.ScriptCacheKey> = {
        let cache = NSCache<JSRuntime.ScriptCacheKey, JSRuntime.ScriptCacheKey>()
        cache.countLimit = 32
        cache.totalCostLimit = 8 * 1_024 * 1_024
        return cache
    }()

    private func cachedLegadoWrappedScript(
        body: String,
        executionContext: LegadoJavaExecutionContext,
        usesSharedJSLib: Bool
    ) -> String {
        let cacheKey = JSRuntime.ScriptCacheKey("\(executionContext.rawValue)|\(usesSharedJSLib ? "1" : "0")|\(body)")
        if let cached = Self.legadoWrappedScriptCache.object(forKey: cacheKey) {
            return cached.text
        }
        let executable = makeLegadoExecutable(
            body: body,
            dictionary: [:],
            executionContext: executionContext,
            usesSharedJSLib: usesSharedJSLib
        )
        let wrapped = JSRuntime.ScriptCacheKey("@js:\nreturn \(executable)")
        Self.legadoWrappedScriptCache.setObject(wrapped, forKey: cacheKey, cost: wrapped.text.utf8.count)
        return wrapped.text
    }

    private func makeLegadoExecutable(
        body: String,
        dictionary: [String: Any],
        executionContext: LegadoJavaExecutionContext,
        usesSharedJSLib: Bool
    ) -> String {
        let bootstrap = legadoBootstrap(
            params: dictionary,
            executionContext: executionContext,
            isolateSourceBinding: usesSharedJSLib
        )
        let jsLibBootstrap = legadoJSLibBootstrap(isolateSourceBinding: usesSharedJSLib)
        let resultHoistCompatibilityPrelude = legadoResultHoistCompatibilityPrelude(for: body)
        // Both eval sources reach JavaScriptCore as string literals, which
        // JSRuntime's wrapper-level const adaptation does not rewrite. Adapt
        // them here, after the completion/return transforms, exactly as the
        // wrapper adapted the inlined body before direct eval.
        // Rhino 里脚本顶层声明的函数是运行作用域的属性：普通调用 `f()` 的 `this` 就是带
        // source / java / cookie 绑定的运行作用域，`let { source } = this` 因此可用。
        // 共享 jsLib 模式下我们的 eval 把这些声明放进内层 var 环境，普通调用的 `this`
        // 变成全局对象（没有 source，且有意不放）。把它们同时登记到会话对象上，并让 eval
        // 在 `with (会话)` 里执行，普通调用就会经由会话解析，`this` 与 Rhino 一致。
        let sessionFunctionRegistration = usesSharedJSLib ? Self.sessionFunctionRegistration(for: body) : ""
        let nativeCompletionSource = [sessionFunctionRegistration, resultHoistCompatibilityPrelude, body]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let nativeCompletionScript = jsStringLiteral(JSRuntime.legadoConstAdaptedScript(nativeCompletionSource))
        let legacyReturnScript = legadoScriptBodyWithImplicitReturn(body)
        let legacyFallbackSource = [resultHoistCompatibilityPrelude, legacyReturnScript]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let legacyFallbackBody = jsStringLiteral(JSRuntime.legadoConstAdaptedScript(legacyFallbackSource))
        let legadoReturnTail = """
        if (typeof __legadoLastValue !== "undefined") return __legadoResponsePlainObject(__legadoLastValue);
        if (typeof content !== "undefined" && __legadoContentWasSet === true) return content;
        if (__legadoLastAssignedName === "content" && typeof content !== "undefined") return content;
        if (__legadoLastAssignedName === "result" && typeof result !== "undefined" && result !== __legadoInitialResult) return __legadoResponsePlainObject(result);
        if (__legadoLastAssignedName === "url" && typeof url !== "undefined") return url;
        if (__legadoLastAssignedName === "content_url" && typeof content_url !== "undefined") return content_url;
        if (__legadoLastAssignedName === "list" && typeof list !== "undefined") return list;
        if (__legadoLastAssignedName === "sort" && typeof sort !== "undefined") return sort;
        if (__legadoLastAssignedName === "all" && typeof all !== "undefined") return all;
        if (__legadoLastAssignedName === "menus" && typeof menus !== "undefined") return menus;
        if (typeof url !== "undefined") return url;
        if (typeof list !== "undefined") return list;
        if (typeof sort !== "undefined") return sort;
        if (typeof all !== "undefined") return all;
        if (typeof menus !== "undefined") return menus;
        if (typeof result !== "undefined" && result !== __legadoInitialResult) return __legadoResponsePlainObject(result);
        return null;
        """
        return """
        (function(){
        \(usesSharedJSLib ? "var __legadoSession = " : "")\(bootstrap)
        \(usesSharedJSLib ? "with (__legadoSession) {" : "")
        \(jsLibBootstrap)
        var __legadoHasSharedJSLibSession = typeof __legadoBeginJSLibEvaluation === "function";
        // Helpers found through the child object's prototype would receive
        // that child as `this`. Snapshot the actual shared global instead:
        // otherwise temporary rule assignments survive into the next rule.
        if (__legadoHasSharedJSLibSession) __legadoBeginJSLibEvaluation.call(__legadoGlobal);
        var __legadoEvaluationResult;
        try {
        __legadoEvaluationResult = (function(){
        var __legadoLastAssignedName;
        // JavaScriptCore's direct eval preserves JavaScript statement
        // completion values for branches, loops, try/catch and switch. The
        // source-compatible candidate tail remains the fallback for scripts
        // whose completion is undefined (for example, declaration-only rules).
        var __legadoNativeCompletion;
        var __legadoCompletionSource = \(nativeCompletionScript);
        try {
          \(usesSharedJSLib
              ? "with (__legadoSession) { __legadoNativeCompletion = eval(__legadoCompletionSource); }"
              : "__legadoNativeCompletion = eval(__legadoCompletionSource);")
        } catch (__legadoCompletionError) {
          var __legadoCompletionErrorMessage = String(
            __legadoCompletionError && __legadoCompletionError.message || __legadoCompletionError
          );
          if (__legadoCompletionError && __legadoCompletionError.name === "SyntaxError" &&
              /return statements are only valid inside functions/i.test(__legadoCompletionErrorMessage)) {
            // Keep the pre-eval iOS behavior for hand-authored scripts that
            // use a function-level return at top level. Other parse/runtime
            // errors retain the direct-eval failure.
            var __legadoFallbackBody = \(legacyFallbackBody);
            try {
              // Parse only; nothing runs. The implicit-return transform is a
              // heuristic scan, so when its output is not valid JavaScript
              // run the script with only its own return statements.
              Function(__legadoFallbackBody);
            } catch (__legadoFallbackParseError) {
              if (!(__legadoFallbackParseError && __legadoFallbackParseError.name === "SyntaxError")) {
                throw __legadoFallbackParseError;
              }
              __legadoFallbackBody = __legadoCompletionSource;
            }
            return eval("(function(){\\n" + __legadoFallbackBody + "\\n}).call(this)");
          }
          throw __legadoCompletionError;
        }
        if (typeof __legadoNativeCompletion !== "undefined") {
          return __legadoResponsePlainObject(__legadoNativeCompletion);
        }
        \(legadoReturnTail)
        }).call(\(usesSharedJSLib ? "__legadoSession" : "this"));
        } finally {
          if (__legadoHasSharedJSLibSession) __legadoEndJSLibEvaluation.call(__legadoGlobal);
        }
        return __legadoEvaluationResult;
        \(usesSharedJSLib ? "}" : "")
        })()
        """
    }

    func legadoJavaScriptTransformSnapshot(
        for script: String,
        result: Any?,
        params: LegadoRuntimeParams,
        state: LegadoRuleEvaluationState? = nil,
        executionContext: LegadoJavaExecutionContext = .analyzeRule
    ) -> [String: Any] {
        let prepared = prepareLegadoEvaluation(
            script: script,
            result: result,
            params: params,
            state: state
        )
        return [
            "raw": script,
            "normalized": prepared.normalizedScript,
            "completionTransformed": prepared.body,
            "implicitReturn": legadoScriptBodyWithImplicitReturn(prepared.body),
            "finalExecutable": makeLegadoExecutable(
                body: prepared.body,
                dictionary: prepared.dictionary,
                executionContext: executionContext,
                usesSharedJSLib: !(params.config["jsLib"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        ]
    }

    func evaluateLegadoJS(
        script rawScript: String,
        result: Any?,
        params: LegadoRuntimeParams,
        state: LegadoRuleEvaluationState? = nil,
        executionContext: LegadoJavaExecutionContext = .analyzeRule,
        useSharedJSLibRealm: Bool = true,
        refreshTocURL: ((String, String, [String: String]) -> String?)? = nil,
        javaGetResponse: (([String: String]) throws -> [String: Any])? = nil
    ) throws -> Any {
        let prepared = prepareLegadoEvaluation(
            script: rawScript,
            result: result,
            params: params,
            state: state
        )
        let body = prepared.body
        let dictionary = prepared.dictionary
        let evaluationState = prepared.evaluationState
        let wrappedScript = cachedLegadoWrappedScript(
            body: body,
            executionContext: executionContext,
            usesSharedJSLib: (params.config["jsLib"] as? String).map { !JSRuntime.isBlank($0) } ?? false
        )
        let javascriptResult: Any? = {
            // Only a direct result.split(...) call requires Rhino's native
            // array-to-newline coercion. A different local value calling
            // split (for example a parsed genre field) must not stringify a
            // JSONPath List that the same rule later consumes with toArray().
            let splitInput = Self.legadoSplitInputRegex?.firstMatch(
                in: rawScript,
                range: NSRange(rawScript.startIndex..<rawScript.endIndex, in: rawScript)
            ) != nil
            let stringifiesResult = Self.legadoStringifiesResultRegex?.firstMatch(
                in: rawScript,
                range: NSRange(rawScript.startIndex..<rawScript.endIndex, in: rawScript)
            ) != nil
            if let array = result as? LegadoJSArrayValue {
                if splitInput {
                    return array.values.map { stringValue($0) }.joined(separator: "\n")
                }
                if stringifiesResult, array.values.isEmpty { return "[]" }
                // Preserve Rhino NativeArray behavior for rules that
                // intentionally consume an array.
                return array.values
            }
            if splitInput, let array = result as? [Any] {
                return array.map { stringValue($0) }.joined(separator: "\n")
            }
            if splitInput, let array = result as? NSArray {
                return array.map { stringValue($0) }.joined(separator: "\n")
            }
            if stringifiesResult, let array = result as? [Any], array.isEmpty {
                // Rhino's Java ArrayList.toString() is "[]". JavaScriptCore's
                // native Array string coercion is empty for the same value,
                // which breaks rules that prepend synthetic rows after an
                // empty JSONPath selection (real ledger 017).
                return "[]"
            }
            if stringifiesResult, let array = result as? NSArray, array.count == 0 {
                return "[]"
            }
            return result
        }()
        let output = try javaScriptRuntime.evaluateSync(
            script: wrappedScript,
            config: params.config,
            params: dictionary,
            result: (javascriptResult != nil && !(javascriptResult is NSNull))
                ? javascriptResult!
                : evaluationState.result,
            hooks: JSRuntimeEvaluationHooks(
                runtimeParams: params,
                setContent: { value, baseURL in
                    // A value supplied through AnalyzeRule.setContent is
                    // the new getter content. When JavaScriptCore bridges
                    // a plain JS object, it arrives as NSDictionary/[String:
                    // Any], which is the iOS representation of Rhino's
                    // NativeObject. Mark only this explicit setContent
                    // boundary; ordinary JS return values remain normal
                    // intermediate results.
                    let effectiveValue: Any
                    let contentOrigin: LegadoContentOrigin
                    if let taggedOutput = value as? LegadoJavaScriptOutput {
                        // JSONPath ReadContext is represented by a tagged
                        // provider value at the JS bridge. Android stores
                        // the provider's current object, not the wrapper.
                        effectiveValue = taggedOutput.value
                        contentOrigin = taggedOutput.contentOrigin
                    } else if let array = self.javaGetterArrayValue(value) {
                        // Rhino receives a JavaScript array as NativeArray.
                        // JavaScriptCore otherwise exposes it as NSArray and
                        // the getter loses the fact that it was an object at
                        // the Java bridge boundary.
                        effectiveValue = array
                        contentOrigin = array.contentOrigin
                    } else if self.javaGetterBoxedPrimitiveValue(value) != nil {
                        // Rhino keeps JavaScript Number/Boolean wrapper
                        // objects as NativeNumber/NativeBoolean values. The
                        // Foundation bridge otherwise exposes them as empty
                        // dictionaries, which loses the wrapper's scalar
                        // value before the next getter.
                        effectiveValue = self.javaGetterContentValue(value)
                        contentOrigin = .normal
                    } else if let element = self.javaElementBridgeElement(value) {
                        // A Java Element is a normal DOM value, even though
                        // its bridge envelope is a Foundation dictionary.
                        effectiveValue = element
                        contentOrigin = .normal
                    } else {
                        effectiveValue = value
                        contentOrigin = self.javaGetterContentOrigin(for: value)
                    }
                    evaluationState.setContent(
                        effectiveValue,
                        baseURL: baseURL,
                        contentOrigin: contentOrigin
                    )
                },
                setResult: { value in
                    evaluationState.setResult(value)
                },
                setBaseURL: { baseURL in
                    evaluationState.setBaseURL(baseURL)
                },
                setRedirectURL: { redirectURL in
                    evaluationState.setRedirectURL(redirectURL)
                },
                javaGetString: { request in
                    (try? self.javaGetString(
                        rule: request.rule,
                        mContent: request.mContent,
                        hasExplicitContent: request.hasExplicitContent,
                        isURL: request.isURL,
                        unescape: request.unescape,
                        contentOrigin: request.contentOrigin,
                        state: evaluationState,
                        params: params
                    )) ?? ""
                },
                javaGetStringList: { request in
                    do {
                        return try self.javaGetStringList(
                            rule: request.rule,
                            mContent: request.mContent,
                            hasExplicitContent: request.hasExplicitContent,
                            isURL: request.isURL,
                            contentOrigin: request.contentOrigin,
                            state: evaluationState,
                            params: params
                        )
                    } catch {
                        return nil
                    }
                },
                javaGetElement: { rule in
                    do {
                        return try self.javaGetElement(
                            rule: rule,
                            state: evaluationState,
                            params: params
                        )
                    } catch {
                        return nil
                    }
                },
                javaGetElements: { rule in
                    (try? self.javaGetElements(
                        rule: rule,
                        state: evaluationState,
                        params: params
                    )) ?? []
                },
                refreshTocURL: refreshTocURL,
                sourceLogin: {
                    try self.evaluateSourceLogin(from: params)
                },
                javaGetResponse: javaGetResponse,
                batchContext: params.extras["batchContext"] as? BatchContentContext
            ),
            useSharedJSLibRealm: useSharedJSLibRealm
        )
        syncRuntimeModelObjects(params)
        state?.setResult(output)
        return output
    }

    /// Evaluate a source-owned script with the same context identity as
    /// Android `BaseSource.evalJS`. Kept as a narrow entry point so ordinary
    /// AnalyzeRule callers retain their existing default.
    func evaluateBaseSourceJS(
        script: String,
        result: Any? = nil,
        params: LegadoRuntimeParams
    ) throws -> Any {
        try evaluateLegadoJS(
            script: script,
            result: result,
            params: params,
            executionContext: .baseSource
        )
    }

    /// Android `BaseSource.login()`: `getLoginJs()` plus a call to the
    /// script's `login` function, run through `evalJS` in a new scope where
    /// `java` and `source` are the source and `baseUrl` is its key. The outer
    /// rule's bindings (`result`, `book`, ...) are not visible there.
    ///
    /// Like Android's SharedJsScope, the login runs in the source's jsLib
    /// realm, so objects the jsLib holds keep the state earlier rules gave
    /// them. That realm can be the caller's own context; the JavaScript
    /// `source.login` wrapper puts back the globals this evaluation rebinds.
    /// The stored loginUrl is used: Rhino's NativeBaseSource ignores a rule
    /// assigning `source.loginUrl`.
    func evaluateSourceLogin(from params: LegadoRuntimeParams) throws {
        guard let loginJs = try Self.androidLoginJs(params.source.loginUrl),
              !loginJs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let depthKey = "mtsk.legado.sourceLoginDepth"
        let threadStorage = Thread.current.threadDictionary
        let depth = threadStorage[depthKey] as? Int ?? 0
        // Rhino refuses the tenth nested evalJS (RhinoContext.checkRecursive):
        // the rule that calls source.login() is the first, so a login() that
        // keeps calling source.login() runs eight times. Each level here is a
        // new JavaScriptCore evaluation using about 60 KB of native stack, and
        // a Swift concurrency thread has 512 KB, so stop with the same error
        // once less than 256 KB is left instead of overflowing the stack.
        guard depth < 8, Self.remainingThreadStackBytes() >= 256 * 1024 else {
            throw ReaderError.javaScriptExecutionFailed("Maximum recursion depth exceeded.")
        }
        threadStorage[depthKey] = depth + 1
        defer { threadStorage[depthKey] = depth }
        // The explicit prefix is the only one the evaluator strips, so the
        // loginUrl text reaches JavaScriptCore as Android's getLoginJs()
        // returns it (an `@JS:` left there is a syntax error, as in Rhino).
        let script = "@js:\n" + Self.kotlinTrimIndent([
            loginJs,
            "                if(typeof login=='function'){",
            "                    login.apply(this);",
            "                } else {",
            "                    throw('Function login not implements!!!')",
            "                }",
            "            "
        ].joined(separator: "\n"))
        let loginParams = LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: params.source.bookSourceUrl,
            book: [:],
            chapter: [:],
            filters: [:],
            source: params.source,
            modelObjects: LegadoRuntimeModelObjects(
                source: params.modelObjects.source,
                book: LegadoRuntimeModelObject(),
                chapter: LegadoRuntimeModelObject()
            )
        )
        _ = try evaluateLegadoJS(
            script: script,
            result: nil,
            params: loginParams,
            executionContext: .baseSource
        )
    }

    private static func remainingThreadStackBytes() -> Int {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var marker = 0
        let current = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        guard top >= current, top - current <= size else { return Int.max }
        return Int(size - (top - current))
    }

    /// `BaseSource.getLoginJs()`: the prefixes are case-sensitive and the
    /// text is not trimmed. `<js>` without a later `<` fails like Kotlin's
    /// `substring(4, lastIndexOf("<"))`.
    static func androidLoginJs(_ loginURL: String?) throws -> String? {
        guard let loginURL else { return nil }
        if loginURL.hasPrefix("@js:") {
            return String(loginURL.dropFirst(4))
        }
        if loginURL.hasPrefix("<js>") {
            let utf16 = Array(loginURL.utf16)
            let end = utf16.lastIndex(of: UInt16(UInt8(ascii: "<"))) ?? -1
            guard end >= 4 else {
                throw ReaderError.javaScriptExecutionFailed(
                    "begin 4, end \(end), length \(utf16.count)"
                )
            }
            return String(decoding: utf16[4..<end], as: UTF16.self)
        }
        return loginURL
    }

    /// Kotlin `String.trimIndent()`, which Android applies to the whole login
    /// script after the loginUrl text is interpolated: split on CR, LF or
    /// CRLF, drop a blank first and last line, remove the smallest indent of
    /// the non-blank lines from every line, and join with LF.
    static func kotlinTrimIndent(_ text: String) -> String {
        let lines = text.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r" || $0 == "\r\n"
        }.map(String.init)
        let isBlank: (String) -> Bool = { $0.allSatisfy(\.isWhitespace) }
        let indent = lines.filter { !isBlank($0) }
            .map { $0.prefix(while: \.isWhitespace).count }
            .min() ?? 0
        return lines.indices.compactMap { index -> String? in
            let line = lines[index]
            if (index == 0 || index == lines.count - 1) && isBlank(line) { return nil }
            return String(line.dropFirst(indent))
        }.joined(separator: "\n")
    }

    private func syncRuntimeModelObjects(_ params: LegadoRuntimeParams) {
        // Keep the post-evaluation sync as a compatibility boundary, while
        // JSRuntime also refreshes the same objects before native URL
        // re-entry. NSNull remains an explicit nullable value in the shared
        // model object store.
        javaScriptRuntime.refreshRuntimeModelObjects(from: params)
    }

    private func javaGetterEvaluationContext(
        mContent: Any?,
        hasExplicitContent: Bool,
        state: LegadoRuleEvaluationState,
        contentOrigin: LegadoContentOrigin? = nil
    ) -> (state: LegadoRuleEvaluationState, node: LegadoRuleNode) {
        let usesOriginalContent: Bool
        let effectiveContent: Any
        let origin: LegadoContentOrigin
        if hasExplicitContent, let mContent, !(mContent is NSNull) {
            usesOriginalContent = false
            effectiveContent = javaGetterContentValue(mContent)
            let requestedOrigin = contentOrigin ?? javaGetterContentOrigin(for: effectiveContent)
            // JavaScriptCore may bridge a JavaScript String object as an
            // object-shaped value and mark it as a NativeObject in the JS
            // payload. Android's NativeObject shortcut applies only to maps;
            // string/number/boolean mContent values must use the normal
            // JSoup/JSONPath getter path.
            origin = requestedOrigin == .nativeObject && !isDictionaryLike(effectiveContent)
                ? javaGetterContentOrigin(for: effectiveContent)
                : requestedOrigin
        } else {
            usesOriginalContent = true
            // The current-content overload receives the value stored by
            // setContent(). Normalize scalar Foundation values at this
            // boundary so Swift NSNumber/Bool formatting does not replace
            // Android Rhino's Double.toString()/Boolean.toString().
            effectiveContent = javaGetterCurrentContentValue(state.content)
            origin = state.contentOrigin
        }
        let getterState = state.derivedForGetter(
            content: effectiveContent,
            origin: origin,
            usesOriginalContent: usesOriginalContent
        )
        let node = LegadoRuleNode(
            value: effectiveContent,
            baseURL: getterState.baseURL,
            redirectURL: getterState.redirectURL,
            markupMode: getterState.contentMarkupMode
        )
        return (getterState, node)
    }

    private func evaluateJavaElementGetter(
        rule: String,
        getter: LegadoRuleGetterKind,
        state: LegadoRuleEvaluationState,
        params: LegadoRuntimeParams
    ) throws -> Any {
        let getterState = state.derivedForGetter(
            content: state.content,
            origin: state.contentOrigin,
            usesOriginalContent: true
        )
        if let typedElements = try evaluateJavaElementSelection(
            rule: rule,
            state: getterState
        ) {
            return typedElements
        }
        let parseContext = getterState.makeSourceRuleParseContext(allInOne: true)
        let sourceRules = parseSourceRules(
            rule.trimmingCharacters(in: .whitespacesAndNewlines),
            explicitMode: nil,
            context: parseContext
        )
        guard !sourceRules.isEmpty else {
            return getter == .element ? NSNull() : [Any]()
        }
        let node = LegadoRuleNode(
            value: getterState.content,
            baseURL: getterState.baseURL,
            redirectURL: getterState.redirectURL,
            markupMode: getterState.contentMarkupMode
        )
        return try evaluateSourceRuleChain(
            sourceRules,
            initialValue: getterState.content,
            initialMarkupMode: getterState.contentMarkupMode,
            getter: getter,
            state: getterState,
            params: params,
            preferHTML: false,
            baseURL: node.baseURL,
            redirectURL: node.redirectURL,
            initialNode: node
        )
    }

    private func evaluateJavaElementSelection(
        rule: String,
        state: LegadoRuleEvaluationState
    ) throws -> [HTMLSelectedElement]? {
        let parseContext = state.makeSourceRuleParseContext(allInOne: true)
        let sourceRules = parseSourceRules(
            rule.trimmingCharacters(in: .whitespacesAndNewlines),
            explicitMode: nil,
            context: parseContext
        )
        guard sourceRules.count == 1,
              let sourceRule = sourceRules.first,
              sourceRule.putAnnotations.isEmpty,
              sourceRule.inlineExpressions.isEmpty,
              sourceRule.replacement == nil,
              !sourceRule.backendRule.contains("&&"),
              !sourceRule.backendRule.contains("||"),
              !sourceRule.backendRule.contains("%%") else {
            return nil
        }

        let content = traversalString(for: state.content)
        guard !content.isEmpty else { return [] }
        let backend: LegadoRuleBackend
        switch sourceRule.mode {
        case .defaultJSoup:
            backend = .jsoup
        case .xpath:
            backend = .xpath
        default:
            return nil
        }
        let document = try htmlXPathParser.document(
            html: content,
            markupMode: state.contentMarkupMode,
            detection: backend == .xpath ? .xpath : .jsoup
        )
        switch backend {
        case .jsoup:
            let effectiveRule = stripRuleModePrefix(sourceRule.backendRule)
            if sourceRule.backendSyntax != .css,
               let rawParts = legadoAtTraversalParts(effectiveRule, minimumCount: 2) {
                var parts = rawParts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if let last = parts.last, isCurrentNodeOutputToken(last) {
                    parts.removeLast()
                }
                if parts.count >= 2 {
                    var currentElements: [HTMLSelectedElement] = []
                    for (partIndex, part) in parts.enumerated() {
                        if partIndex == 0 {
                            currentElements = try htmlXPathParser.elements(
                                forCSSSelector: part,
                                in: document
                            )
                        } else {
                            var nextElements: [HTMLSelectedElement] = []
                            for element in currentElements {
                                guard !element.html.isEmpty else { continue }
                                let subDoc = try htmlXPathParser.document(
                                    html: element.html,
                                    markupMode: element.markupMode,
                                    detection: .jsoup
                                )
                                let selected = try htmlXPathParser.elements(
                                    forCSSSelector: part,
                                    in: subDoc
                                )
                                nextElements.append(contentsOf: selected)
                            }
                            currentElements = nextElements
                        }
                        if currentElements.isEmpty {
                            break
                        }
                    }
                    if !currentElements.isEmpty {
                        return currentElements
                    }
                } else if parts.count == 1 {
                    let selected = try htmlXPathParser.elements(
                        forCSSSelector: parts[0],
                        in: document
                    )
                    if !selected.isEmpty {
                        return selected
                    }
                }
            }
            return try htmlXPathParser.elements(
                forCSSSelector: sourceRule.backendRule,
                in: document
            )
        case .xpath:
            return try htmlXPathParser.elements(
                forXPathExpression: normalizeJQueryPseudoXPath(sourceRule.backendRule),
                in: document
            )
        default:
            return nil
        }
    }

    private func isBlankJavaGetterRule(_ rule: String?) -> Bool {
        rule?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }

    private func javaGetterContentOrigin(for value: Any) -> LegadoContentOrigin {
        if let taggedOutput = value as? LegadoJavaScriptOutput {
            return taggedOutput.contentOrigin
        }
        if let array = value as? LegadoJSArrayValue {
            return array.contentOrigin
        }
        if javaGetterArrayValue(value) != nil {
            return .normal
        }
        if javaGetterBoxedPrimitiveValue(value) != nil {
            return .normal
        }
        // A Java Element is serialized only to cross JavaScriptCore's object
        // boundary. It is not Android's Rhino NativeObject and must retain
        // the normal DOM getter path after setContent()/mContent.
        if javaElementBridgeSerializedHTMLValues(value) != nil {
            return .normal
        }
        switch value {
        case is [String: Any], is NSDictionary:
            return .nativeObject
        default:
            return .normal
        }
    }

    /// Android passes `mContent` as `Any` into the backend. Scalar JS values
    /// must become their Java `toString()` form instead of a Swift Bool/NSNumber
    /// that the HTML/JSON parsers cannot read.
    private func javaGetterContentValue(_ value: Any) -> Any {
        if let taggedOutput = value as? LegadoJavaScriptOutput {
            return javaGetterContentValue(taggedOutput.value)
        }
        if let array = value as? LegadoJSArrayValue {
            return array
        }
        if let array = javaGetterArrayValue(value) {
            return array
        }
        if javaGetterBoxedPrimitiveValue(value) != nil,
           let boxedString = javaGetterBoxedPrimitiveString(value) {
            return javaGetterScalarDocumentIfNeeded(boxedString)
        }
        if let element = javaElementBridgeElement(value) {
            return element
        }
        switch value {
        case let text as String:
            return javaGetterScalarDocumentIfNeeded(text)
        case is [String: Any], is [Any], is NSDictionary, is NSArray:
            return value
        case let bool as Bool:
            return javaGetterScalarDocumentIfNeeded(bool ? "true" : "false")
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return javaGetterScalarDocumentIfNeeded(number.boolValue ? "true" : "false")
            }
            return javaGetterScalarDocumentIfNeeded(javaGetterJavaScriptNumberString(number))
        default:
            return javaGetterScalarDocumentIfNeeded(stringValue(value))
        }
    }

    private func javaGetterCurrentContentValue(_ value: Any) -> Any {
        if let taggedOutput = value as? LegadoJavaScriptOutput {
            return javaGetterCurrentContentValue(taggedOutput.value)
        }
        if let array = value as? LegadoJSArrayValue {
            return array
        }
        if let array = javaGetterArrayValue(value) {
            return array
        }
        if javaGetterBoxedPrimitiveValue(value) != nil {
            return javaGetterContentValue(value)
        }
        switch value {
        case is Bool, is NSNumber:
            return javaGetterContentValue(value)
        default:
            // Element nodes, provider maps, arrays, and ordinary objects are
            // already represented in their getter-native form. Converting
            // them through String(describing:) would duplicate HTML fragment
            // fields or erase JSON/object structure.
            return value
        }
    }

    /// JavaScriptCore materializes `new Number(...)` and `new Boolean(...)`
    /// as Foundation dictionaries. The JavaScript bootstrap adds this
    /// private envelope before JSON serialization so the native setter can
    /// recover the stable scalar semantics without pretending to recreate a
    /// Rhino object identity string.
    private func javaGetterBoxedPrimitiveValue(_ value: Any) -> Any? {
        guard let dictionary = javaElementBridgeDictionary(value),
              let kind = dictionary["__legadoBoxedPrimitive"] as? String else {
            return nil
        }
        switch kind {
        case "number":
            if let number = dictionary["value"] as? NSNumber {
                return number
            }
            if let number = dictionary["value"] as? Double {
                return number
            }
            if let number = dictionary["value"] as? Int {
                return number
            }
        case "boolean":
            if let boolean = dictionary["value"] as? Bool {
                return boolean
            }
            if let boolean = dictionary["value"] as? NSNumber {
                return boolean.boolValue
            }
        default:
            break
        }
        return nil
    }

    /// JavaScriptCore materializes a JavaScript Array as an NSArray. Keep the
    /// array values and their bridge origin together so Java getter calls do
    /// not mistake an empty Foundation array for an empty HTML document.
    /// Android's NativeArray.toString() contains a process-local identity
    /// hash; the stable bridge contract intentionally uses the class name
    /// without attempting to reproduce that hash.
    private func javaGetterArrayValue(_ value: Any) -> LegadoJSArrayValue? {
        guard let dictionary = javaElementBridgeDictionary(value),
              javaElementBridgeBoolean(dictionary["__legadoJSArray"]) else {
            return nil
        }
        let rawValues = dictionary["value"] ?? dictionary["__legadoJSArrayValue"]
        let values: [Any]
        if let array = rawValues as? [Any] {
            values = array
        } else if let array = rawValues as? NSArray {
            values = array.map { $0 as Any }
        } else {
            values = []
        }
        return LegadoJSArrayValue(
            values: values,
            contentOrigin: .normal,
            sourceType: (dictionary["sourceType"] as? String) ?? "rhinoNativeArray"
        )
    }

    private func javaGetterArrayStringValue(_ value: LegadoJSArrayValue) -> String {
        value.description
    }

    private func javaGetterBoxedPrimitiveString(_ value: Any) -> String? {
        guard let dictionary = javaElementBridgeDictionary(value),
              let kind = dictionary["__legadoBoxedPrimitive"] as? String else {
            return nil
        }
        switch kind {
        case "number":
            if let number = dictionary["value"] as? NSNumber,
               CFGetTypeID(number) != CFBooleanGetTypeID() {
                return number.stringValue
            }
            if let number = dictionary["value"] as? Double {
                return String(number)
            }
            if let number = dictionary["value"] as? Int {
                return String(number)
            }
        case "boolean":
            if let boolean = dictionary["value"] as? Bool {
                return boolean ? "true" : "false"
            }
            if let boolean = dictionary["value"] as? NSNumber {
                return boolean.boolValue ? "true" : "false"
            }
        default:
            break
        }
        return nil
    }

    private func javaGetterJavaScriptNumberString(_ number: NSNumber) -> String {
        let value = number.doubleValue
        if value.isNaN { return "NaN" }
        if value == .infinity { return "Infinity" }
        if value == -.infinity { return "-Infinity" }
        return String(value)
    }

    /// Android `Jsoup.parse("true")` keeps a text node. HTML5 parsers used on
    /// iOS promote a bare text fragment into `<p>true</p>`, which would make
    /// CSS `p@html` look like a successful selector. Wrap tag-less scalars so
    /// the Java getter sees the same empty selection Android does.
    private func javaGetterScalarDocumentIfNeeded(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("<")
            || trimmed.hasPrefix("{")
            || trimmed.hasPrefix("[")
            || trimmed.isEmpty {
            return text
        }
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return "<html><head></head><body>\(escaped)</body></html>"
    }

    /// Rehydrates the serializable Java Element envelope created by
    /// `javaBridgeJSSafeValue`. Android passes a live Jsoup Element through
    /// AnalyzeRule; iOS must at least restore the element as a typed DOM
    /// fragment instead of feeding the envelope dictionary to NativeObject
    /// or JSON parsing. Descendant CSS/XPath rules then keep Element-like
    /// relative semantics after the JavaScriptCore round trip.
    private func javaElementBridgeElement(_ value: Any) -> HTMLSelectedElement? {
        guard let dictionary = javaElementBridgeDictionary(value),
              javaElementBridgeBoolean(dictionary["__legadoJavaElement"]) else {
            return nil
        }
        let payload = javaElementBridgeDictionary(dictionary["__legadoJavaElementPayload"]) ?? dictionary
        let outerHTML = (payload["outerHTML"] as? String) ?? ""
        let innerHTML = (payload["innerHTML"] as? String) ?? outerHTML
        let text = (payload["text"] as? String) ?? ""
        guard !outerHTML.isEmpty || !text.isEmpty else { return nil }
        let backend = LegadoSelectedElementBackend(
            rawValue: (payload["backend"] as? String) ?? "css"
        ) ?? .css
        return HTMLSelectedElement(
            html: outerHTML,
            innerHTML: innerHTML,
            backend: backend,
            markupMode: .html,
            text: text,
            attributes: javaElementBridgeAttributes(payload["attributes"])
        )
    }

    private func javaElementBridgeAttributes(_ value: Any?) -> [String: String] {
        let dictionary: [String: Any]
        if let value = value as? [String: Any] {
            dictionary = value
        } else if let value = value as? NSDictionary {
            dictionary = value.reduce(into: [:]) { result, item in
                guard let key = item.key as? String else { return }
                result[key] = item.value
            }
        } else {
            return [:]
        }
        return dictionary.reduce(into: [:]) { result, item in
            guard !(item.value is NSNull) else { return }
            result[item.key] = item.value as? String ?? String(describing: item.value)
        }
    }

    private func javaElementBridgeBackend(_ output: Any) -> String {
        if let element = output as? HTMLSelectedElement {
            return element.backend.rawValue
        }
        if let elements = output as? [HTMLSelectedElement],
           let first = elements.first {
            return first.backend.rawValue
        }
        return "css"
    }

    private func javaElementBridgeItems(_ output: Any) -> [HTMLSelectedElement]? {
        if let element = output as? HTMLSelectedElement {
            return [element]
        }
        if let elements = output as? [HTMLSelectedElement] {
            return elements
        }
        return nil
    }

    private func javaElementBridgeRepresentation(_ element: HTMLSelectedElement) -> [String: Any] {
        [
            "__legadoJavaElement": true,
            "backend": element.backend.rawValue,
            "text": element.text,
            "innerHTML": element.innerHTML,
            "outerHTML": element.html,
            "attributes": element.attributes
        ]
    }

    private func javaElementBridgeCollection(_ output: Any) -> [String: Any]? {
        guard let elements = javaElementBridgeItems(output) else { return nil }
        return [
            "__legadoJavaElementCollection": true,
            "backend": javaElementBridgeBackend(output),
            "items": elements.map(javaElementBridgeRepresentation)
        ]
    }

    private func javaBridgeJSSafeValue(_ value: Any) -> Any {
        switch value {
        case let node as LegadoRuleNode:
            return javaBridgeJSSafeValue(node.value)
        case let element as HTMLSelectedElement:
            return element.html
        case let dictionary as [String: Any]:
            return dictionary.mapValues { javaBridgeJSSafeValue($0) }
        case let dictionary as NSDictionary:
            var output: [String: Any] = [:]
            for case let (key as String, item) in dictionary {
                output[key] = javaBridgeJSSafeValue(item)
            }
            return output
        case let array as [Any]:
            return array.map(javaBridgeJSSafeValue)
        case let array as NSArray:
            return array.map { javaBridgeJSSafeValue($0) }
        case is String, is NSNumber, is Bool:
            return value
        case is NSNull:
            return NSNull()
        default:
            return stringValue(value)
        }
    }

    private func javaBridgeList(_ output: Any) -> [Any] {
        let value = javaBridgeJSSafeValue(output)
        switch value {
        case let array as [Any]:
            return array
        case let array as NSArray:
            return array.map { $0 as Any }
        case is NSNull:
            return []
        case let text as String where text.isEmpty:
            return []
        default:
            return [value]
        }
    }

    private func javaBridgeElementValue(_ output: Any) -> Any? {
        let value = javaBridgeJSSafeValue(output)
        if value is NSNull {
            return nil
        }
        if let text = value as? String, text.isEmpty {
            return nil
        }
        if let array = value as? [Any], array.isEmpty {
            return nil
        }
        if let array = value as? NSArray, array.count == 0 {
            return nil
        }
        return value
    }

    private func legadoResultHoistCompatibilityPrelude(for body: String) -> String {
        let range = NSRange(body.startIndex..<body.endIndex, in: body)
        guard Self.legadoVarResultRegex?.firstMatch(in: body, range: range) != nil,
              Self.legadoLexicalResultRegex?.firstMatch(in: body, range: range) == nil else {
            return ""
        }
        return #"if (typeof result === "undefined") result = __legadoInitialResult;"#
    }

    private struct LegadoCompletionLexicalState {
        var quote: Character?
        var escaping = false
        var blockComment = false
        var canStartRegex = true

        var isProtected: Bool {
            quote != nil || blockComment
        }

        mutating func consume(_ line: String) {
            var index = line.startIndex
            while index < line.endIndex {
                let character = line[index]
                let nextIndex = line.index(after: index)
                let nextCharacter = nextIndex < line.endIndex ? line[nextIndex] : nil

                if blockComment {
                    if character == "*", nextCharacter == "/" {
                        blockComment = false
                        index = line.index(after: nextIndex)
                    } else {
                        index = nextIndex
                    }
                    continue
                }

                if let quote {
                    if escaping {
                        escaping = false
                    } else if character == "\\" {
                        escaping = true
                    } else if character == quote {
                        self.quote = nil
                        canStartRegex = false
                    }
                    index = nextIndex
                    continue
                }

                if character.isWhitespace {
                    index = nextIndex
                    continue
                }

                if character == "/", nextCharacter == "/" {
                    break
                }
                if character == "/", nextCharacter == "*" {
                    blockComment = true
                    index = line.index(after: nextIndex)
                    continue
                }
                if character == "/" {
                    if canStartRegex,
                       let regexEnd = Self.regexLiteralEnd(in: line, startingAt: index) {
                        canStartRegex = false
                        index = regexEnd
                        continue
                    }
                    // A division operator is followed by an expression, so
                    // the next slash may begin a regex literal.
                    canStartRegex = true
                    index = nextIndex
                    continue
                }

                if character.isLetter || character == "_" || character == "$" {
                    var end = nextIndex
                    while end < line.endIndex {
                        let candidate = line[end]
                        guard candidate.isLetter || candidate.isNumber || candidate == "_" || candidate == "$" else {
                            break
                        }
                        end = line.index(after: end)
                    }
                    let identifier = String(line[index..<end])
                    canStartRegex = [
                        "await", "case", "delete", "do", "else", "in", "instanceof",
                        "new", "of", "return", "throw", "typeof", "void", "yield"
                    ].contains(identifier)
                    index = end
                    continue
                }

                if character == "\"" || character == "'" || character == "`" {
                    quote = character
                    canStartRegex = false
                    index = nextIndex
                    continue
                }

                switch character {
                case "(", "[", "{", ",", ";", ":", "=", "!", "?", "&", "|", "+", "-", "*", "%", "^", "~", "<", ">":
                    canStartRegex = true
                default:
                    canStartRegex = false
                }
                index = nextIndex
            }
        }

        private static func regexLiteralEnd(in line: String, startingAt slash: String.Index) -> String.Index? {
            var index = line.index(after: slash)
            var isEscaped = false
            var inCharacterClass = false
            while index < line.endIndex {
                let character = line[index]
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "[" {
                    inCharacterClass = true
                } else if character == "]" {
                    inCharacterClass = false
                } else if character == "/", !inCharacterClass {
                    index = line.index(after: index)
                    while index < line.endIndex, line[index].isLetter {
                        index = line.index(after: index)
                    }
                    return index
                }
                index = line.index(after: index)
            }
            return nil
        }
    }

    /// Records the completion candidate that was assigned most recently.
    ///
    /// Legado scripts commonly use `url` as an intermediate variable and
    /// `result` as the final request descriptor. A fixed return priority is
    /// therefore not equivalent to Rhino's observable completion behavior:
    /// search rules may finish with `url`, chapter rules may finish with
    /// `result`, and content rules may finish with a local `content` value.
    /// Keep the source assignment semantics intact and add a marker after
    /// complete candidate statements only.
    private func legadoJavaScriptBodyTrackingCompletionAssignments(_ body: String) -> String {
        let candidateNames = Set(["result", "url", "content_url", "content", "list", "sort", "all", "menus"])
        var output = ""
        var index = body.startIndex
        var quote: Character?
        var escaping = false
        var blockComment = false
        var lineComment = false

        while index < body.endIndex {
            let character = body[index]
            let nextIndex = body.index(after: index)
            let nextCharacter = nextIndex < body.endIndex ? body[nextIndex] : nil

            if lineComment {
                output.append(character)
                if character == "\n" { lineComment = false }
                index = nextIndex
                continue
            }
            if blockComment {
                output.append(character)
                if character == "*", nextCharacter == "/" {
                    output.append("/")
                    index = body.index(after: nextIndex)
                    blockComment = false
                } else {
                    index = nextIndex
                }
                continue
            }
            if let currentQuote = quote {
                output.append(character)
                if escaping {
                    escaping = false
                } else if character == "\\" {
                    escaping = true
                } else if character == currentQuote {
                    quote = nil
                }
                index = nextIndex
                continue
            }
            if character == "/", nextCharacter == "/" {
                output.append(character)
                output.append("/")
                lineComment = true
                index = body.index(after: nextIndex)
                continue
            }
            if character == "/", nextCharacter == "*" {
                output.append(character)
                output.append("*")
                blockComment = true
                index = body.index(after: nextIndex)
                continue
            }
            if character == "\"" || character == "'" || character == "`" {
                quote = character
                output.append(character)
                index = nextIndex
                continue
            }

            if let assignment = legadoCompletionAssignmentStart(
                in: body,
                at: index,
                candidateNames: candidateNames
            ), let statementEnd = legadoCompletionStatementEnd(in: body, after: assignment.equalIndex) {
                output += body[index...statementEnd]
                // Capture the assigned candidate while its lexical binding is
                // still in scope. This value is consulted only when native
                // eval completion is undefined; the marker's completion is
                // the same value as the original simple assignment.
                output += "\nif (true) { __legadoLastAssignedName = \"\(assignment.name)\"; __legadoLastValue = \(assignment.name); }"
                index = body.index(after: statementEnd)
                continue
            }

            output.append(character)
            index = nextIndex
        }
        return output
    }

    private func legadoCompletionAssignmentStart(
        in body: String,
        at index: String.Index,
        candidateNames: Set<String>
    ) -> (name: String, equalIndex: String.Index)? {
        var previousIndex = index
        var previous: Character?
        while previousIndex > body.startIndex {
            previousIndex = body.index(before: previousIndex)
            if !body[previousIndex].isWhitespace {
                previous = body[previousIndex]
                break
            }
        }
        guard previous == nil || previous == "{" || previous == "}" || previous == ";" else {
            return nil
        }

        var cursor = index
        guard let identifier = legadoCompletionIdentifier(in: body, at: cursor),
              candidateNames.contains(identifier.name) else {
            return nil
        }
        cursor = identifier.endIndex
        while cursor < body.endIndex, body[cursor].isWhitespace {
            cursor = body.index(after: cursor)
        }
        guard cursor < body.endIndex, body[cursor] == "=" else { return nil }
        let nextIndex = body.index(after: cursor)
        if nextIndex < body.endIndex, body[nextIndex] == "=" { return nil }
        return (identifier.name, cursor)
    }

    private func legadoCompletionIdentifier(
        in body: String,
        at index: String.Index
    ) -> (name: String, endIndex: String.Index)? {
        guard index < body.endIndex else { return nil }
        let first = body[index]
        guard first.isLetter || first == "_" || first == "$" else { return nil }
        var endIndex = body.index(after: index)
        while endIndex < body.endIndex {
            let character = body[endIndex]
            guard character.isLetter || character.isNumber || character == "_" || character == "$" else {
                break
            }
            endIndex = body.index(after: endIndex)
        }
        return (String(body[index..<endIndex]), endIndex)
    }

    private func legadoCompletionStatementEnd(
        in body: String,
        after equalIndex: String.Index
    ) -> String.Index? {
        var quote: Character?
        var escaping = false
        var blockComment = false
        var lineComment = false
        var braceDepth = 0
        var bracketDepth = 0
        var parenDepth = 0
        var index = body.index(after: equalIndex)

        while index < body.endIndex {
            let character = body[index]
            let nextIndex = body.index(after: index)
            let nextCharacter = nextIndex < body.endIndex ? body[nextIndex] : nil

            if lineComment {
                if character == "\n" { lineComment = false }
                index = nextIndex
                continue
            }
            if blockComment {
                if character == "*", nextCharacter == "/" {
                    blockComment = false
                    index = body.index(after: nextIndex)
                } else {
                    index = nextIndex
                }
                continue
            }
            if let currentQuote = quote {
                if escaping {
                    escaping = false
                } else if character == "\\" {
                    escaping = true
                } else if character == currentQuote {
                    quote = nil
                }
                index = nextIndex
                continue
            }
            if character == "/", nextCharacter == "/" {
                lineComment = true
                index = body.index(after: nextIndex)
                continue
            }
            if character == "/", nextCharacter == "*" {
                blockComment = true
                index = body.index(after: nextIndex)
                continue
            }
            if character == "\"" || character == "'" || character == "`" {
                quote = character
                index = nextIndex
                continue
            }

            switch character {
            case "{": braceDepth += 1
            case "}": braceDepth = max(0, braceDepth - 1)
            case "[": bracketDepth += 1
            case "]": bracketDepth = max(0, bracketDepth - 1)
            case "(": parenDepth += 1
            case ")": parenDepth = max(0, parenDepth - 1)
            case ";" where braceDepth == 0 && bracketDepth == 0 && parenDepth == 0:
                return index
            default: break
            }
            index = nextIndex
        }
        return nil
    }

    private func legadoJavaScriptBodyCapturingCompletionExpressions(_ body: String) -> String {
        var previousTrimmedLine = ""
        var lexicalState = LegadoCompletionLexicalState(quote: nil)
        return body
            .components(separatedBy: .newlines)
            .map { line in
                let wasProtected = lexicalState.isProtected
                var nextLexicalState = lexicalState
                nextLexicalState.consume(line)
                let captured: String
                if wasProtected || nextLexicalState.isProtected {
                    captured = line
                } else {
                    captured = capturingLegadoCompletionExpressionLine(
                        line,
                        previousTrimmedLine: previousTrimmedLine
                    )
                }
                lexicalState = nextLexicalState
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    previousTrimmedLine = trimmed
                }
                return captured
            }
            .joined(separator: "\n")
    }

    private func capturingLegadoCompletionExpressionLine(
        _ line: String,
        previousTrimmedLine: String
    ) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard shouldCaptureLegadoCompletionExpression(
            trimmed,
            previousTrimmedLine: previousTrimmedLine
        ) else {
            return line
        }
        let indentation = String(line.prefix { $0 == " " || $0 == "\t" })
        return "\(indentation)__legadoLastValue = \(trimmed)"
    }

    /// `{` 前面（忽略空白）是 `( = : , [ ?` 或 `return` / `=>` 之外的表达式起始符时，是对象字面量；
    /// `) {`、`else {`、`=> {`、`function f() {` 这类是语句块。
    private func endsWithObjectLiteralOpener(_ trimmedLine: String) -> Bool {
        guard trimmedLine.hasSuffix("{") else { return false }
        let head = trimmedLine.dropLast().trimmingCharacters(in: .whitespaces)
        guard let last = head.last else { return true }   // 单独一个 `{`
        if "(=:,[?".contains(last) {
            return !head.hasSuffix("=>")
        }
        if head.hasSuffix("return") { return true }
        return false
    }

    private func shouldCaptureLegadoCompletionExpression(
        _ trimmedLine: String,
        previousTrimmedLine: String
    ) -> Bool {
        guard !trimmedLine.isEmpty,
              !trimmedLine.hasPrefix("//"),
              !trimmedLine.hasPrefix("/*"),
              !trimmedLine.hasPrefix("return "),
              !trimmedLine.hasPrefix("__legadoLastValue"),
              !trimmedLine.hasPrefix("+"),
              !trimmedLine.hasPrefix("."),
              !trimmedLine.hasPrefix("?"),
              !trimmedLine.hasPrefix(":"),
              !trimmedLine.hasPrefix("&&"),
              !trimmedLine.hasPrefix("||"),
              !trimmedLine.hasSuffix("+"),
              !previousTrimmedLine.hasSuffix("+"),
              // These lines belong to one logical expression. Inserting an
              // assignment between its operands changes precedence and can
              // turn a valid condition into an invalid assignment target.
              !["&&", "||", "??"].contains(where: trimmedLine.hasSuffix),
              !["&&", "||", "??"].contains(where: previousTrimmedLine.hasSuffix),
              !previousTrimmedLine.hasSuffix("("),
              !previousTrimmedLine.hasSuffix(","),
              // 上一行以「对象字面量的 {」结尾（`JSON.stringify({`、`x = {`、`k: {`、`[{`…）时，
              // 这一行是属性（含 `headers` 这类简写属性），不是语句。
              !endsWithObjectLiteralOpener(previousTrimmedLine),
              !containsTopLevelAssignment(trimmedLine) else {
            return false
        }
        return trimmedLine.hasPrefix("JSON.stringify(")
            || trimmedLine.hasPrefix("JSON.parse(")
            || standaloneStringExpressionCandidate(trimmedLine)
            || standaloneLegadoExpressionCandidate(trimmedLine)
            || bareIdentifierCompletionCandidate(trimmedLine)
            || trimmedLine.hasPrefix("`")
    }

    private func containsTopLevelAssignment(_ line: String) -> Bool {
        var quote: Character?
        var escaping = false
        var braceDepth = 0
        var bracketDepth = 0
        var parenDepth = 0
        var index = line.startIndex

        while index < line.endIndex {
            let char = line[index]
            defer { index = line.index(after: index) }

            if let currentQuote = quote {
                if escaping {
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else if char == currentQuote {
                    quote = nil
                }
                continue
            }

            if char == "\"" || char == "'" || char == "`" {
                quote = char
                continue
            }

            switch char {
            case "{":
                braceDepth += 1
            case "}":
                braceDepth = max(0, braceDepth - 1)
            case "[":
                bracketDepth += 1
            case "]":
                bracketDepth = max(0, bracketDepth - 1)
            case "(":
                parenDepth += 1
            case ")":
                parenDepth = max(0, parenDepth - 1)
            case "=" where braceDepth == 0 && bracketDepth == 0 && parenDepth == 0:
                let previous = index > line.startIndex ? line[line.index(before: index)] : Character("\0")
                let nextIndex = line.index(after: index)
                let next = nextIndex < line.endIndex ? line[nextIndex] : Character("\0")
                if previous == "=" || previous == "!" || previous == "<" || previous == ">" || next == "=" || next == ">" {
                    continue
                }
                return true
            default:
                break
            }
        }
        return false
    }

    private func standaloneStringExpressionCandidate(_ line: String) -> Bool {
        guard let first = line.first, first == "\"" || first == "'" else {
            return false
        }
        var escaping = false
        var index = line.index(after: line.startIndex)
        while index < line.endIndex {
            let char = line[index]
            if escaping {
                escaping = false
            } else if char == "\\" {
                escaping = true
            } else if char == first {
                let remainder = line[line.index(after: index)...].trimmingCharacters(in: .whitespacesAndNewlines)
                return !remainder.hasPrefix(":") && !remainder.hasSuffix(",")
            }
            index = line.index(after: index)
        }
        return false
    }

    private func standaloneLegadoExpressionCandidate(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canImplicitlyReturnLegadoStatement(trimmed),
              !trimmed.contains(";"),
              !trimmed.hasSuffix(","),
              !trimmed.hasPrefix("case "),
              !trimmed.hasPrefix("default:"),
              !containsTopLevelColon(trimmed) else {
            return false
        }
        return Self.standaloneLegadoExpressionRegex?.firstMatch(
            in: trimmed,
            range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        ) != nil
    }

    private func bareIdentifierCompletionCandidate(_ line: String) -> Bool {
        var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let commentRange = trimmed.range(of: "//") {
            trimmed = String(trimmed[..<commentRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var identifier = trimmed
        if identifier.hasSuffix(";") {
            identifier = String(identifier.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !identifier.isEmpty,
              canImplicitlyReturnLegadoStatement(identifier),
              !identifier.hasSuffix(","),
              !identifier.hasPrefix("case "),
              !identifier.hasPrefix("default:"),
              !containsTopLevelColon(identifier) else {
            return false
        }
        let blockedKeywords: Set<String> = [
            "case", "default", "new", "typeof", "delete", "void", "in", "instanceof", "this"
        ]
        if blockedKeywords.contains(identifier) {
            return false
        }
        return Self.bareIdentifierCompletionRegex?.firstMatch(
            in: identifier,
            range: NSRange(identifier.startIndex..<identifier.endIndex, in: identifier)
        ) != nil
    }

    private func containsTopLevelColon(_ line: String) -> Bool {
        var quote: Character?
        var escaping = false
        var braceDepth = 0
        var bracketDepth = 0
        var parenDepth = 0
        var index = line.startIndex

        while index < line.endIndex {
            let char = line[index]
            defer { index = line.index(after: index) }

            if let currentQuote = quote {
                if escaping {
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else if char == currentQuote {
                    quote = nil
                }
                continue
            }

            if char == "\"" || char == "'" || char == "`" {
                quote = char
                continue
            }

            switch char {
            case "{":
                braceDepth += 1
            case "}":
                braceDepth = max(0, braceDepth - 1)
            case "[":
                bracketDepth += 1
            case "]":
                bracketDepth = max(0, bracketDepth - 1)
            case "(":
                parenDepth += 1
            case ")":
                parenDepth = max(0, parenDepth - 1)
            case ":" where braceDepth == 0 && bracketDepth == 0 && parenDepth == 0:
                return true
            default:
                break
            }
        }
        return false
    }

    private func normalizedLegadoJavaScript(_ rawScript: String) -> String {
        var body = rawScript.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.lowercased().hasPrefix("@js:") {
            body = String(body.dropFirst(4))
        } else if body.lowercased().hasPrefix("<js>"),
                  body.lowercased().hasSuffix("</js>") {
            body = String(body.dropFirst(4).dropLast(5))
        } else if body.lowercased().hasPrefix("js\n"),
                  body.lowercased().hasSuffix("\n/js") {
            body = String(body.dropFirst(3).dropLast(4))
        }
        return normalizeAndroidLegacyParameterRedeclarations(
            body.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Rhino, which is used by Legado on Android, accepts a lexical local
    /// declaration that repeats a function parameter (for example
    /// `function f(value) { let value = ... }`). JavaScriptCore rejects that
    /// script during parsing. Preserve the Android behavior by changing only
    /// those conflicting declarations to `var`; ordinary `let`/`const`
    /// declarations remain lexical.
    private func normalizeAndroidLegacyParameterRedeclarations(_ body: String) -> String {
        guard let regex = Self.androidLegacyFunctionHeaderRegex else { return body }
        let range = NSRange(body.startIndex..<body.endIndex, in: body)
        let matches = regex.matches(in: body, range: range)
        guard !matches.isEmpty else { return body }

        var parameterNames = Set<String>()
        for match in matches {
            guard match.numberOfRanges > 1,
                  let parametersRange = Range(match.range(at: 1), in: body) else {
                continue
            }
            let parameters = body[parametersRange]
                .split(separator: ",")
                .compactMap { parameter -> String? in
                    var name = parameter.trimmingCharacters(in: .whitespacesAndNewlines)
                    if name.hasPrefix("...") { name.removeFirst(3) }
                    if let equals = name.firstIndex(of: "=") {
                        name = String(name[..<equals]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    guard Self.androidLegacyParameterNameRegex?.firstMatch(
                        in: name,
                        range: NSRange(name.startIndex..<name.endIndex, in: name)
                    ) != nil else {
                        return nil
                    }
                    return name
                }
            parameterNames.formUnion(parameters)
        }
        guard !parameterNames.isEmpty else { return body }

        var normalized = body
        for name in parameterNames {
            let escapedName = NSRegularExpression.escapedPattern(for: name)
            guard let declarationRegex = try? NSRegularExpression(
                pattern: #"\b(?:let|const)\s+"# + escapedName + #"\b"#
            ) else {
                continue
            }
            let normalizedRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            normalized = declarationRegex.stringByReplacingMatches(
                in: normalized,
                range: normalizedRange,
                withTemplate: "var \(name)"
            )
        }
        return normalized
    }

    private func legadoScriptBodyWithImplicitReturn(_ body: String) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return #"return "";"# }
        // This function body is serialized and parsed only if direct eval
        // rejects a top-level return. A final bare block is a statement, but
        // parenthesizing it as an implicit return produces invalid JavaScript
        // such as `return ({ var value = ...; })`.
        guard !trimmed.hasPrefix("{") else { return body }
        if let conditionalReturn = implicitConditionalReturnBody(trimmed) {
            return conditionalReturn
        }
        if !trimmed.contains(";"), !trimmed.contains("\n"), !trimmed.contains("\r"),
           canImplicitlyReturnLegadoStatement(trimmed) {
            return "return (\(trimmed));"
        }

        let withoutTrailingSemicolon = trimmedWithoutTrailingSemicolons(trimmed)
        if let splitIndex = finalExpressionBoundary(in: withoutTrailingSemicolon) {
            let prefix = withoutTrailingSemicolon[..<splitIndex]
            let expression = withoutTrailingSemicolon[splitIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            // A trailing block is a statement, not an expression to wrap in
            // parentheses. Leaving it intact keeps the lazily-used fallback
            // wrapper syntactically valid while direct eval handles its value.
            guard !expression.hasPrefix("{") else { return body }
            if shouldImplicitlyReturnLegadoFinalExpression(expression) {
                return "\(prefix)\nreturn (\(expression));"
            }
        }

        guard canImplicitlyReturnLegadoStatement(withoutTrailingSemicolon),
              shouldImplicitlyReturnLegadoFinalExpression(withoutTrailingSemicolon),
              !containsTopLevelStatementBoundary(withoutTrailingSemicolon) else {
            return body
        }
        return "return (\(withoutTrailingSemicolon));"
    }

    private func implicitConditionalReturnBody(_ body: String) -> String? {
        guard let regex = Self.implicitConditionalReturnRegex else {
            return nil
        }
        let range = NSRange(body.startIndex..<body.endIndex, in: body)
        guard let match = regex.firstMatch(in: body, range: range),
              match.numberOfRanges == 4,
              let conditionRange = Range(match.range(at: 1), in: body),
              let trueRange = Range(match.range(at: 2), in: body),
              let falseRange = Range(match.range(at: 3), in: body) else {
            return nil
        }
        let condition = String(body[conditionRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let trueExpression = trimmedWithoutTrailingSemicolons(String(body[trueRange]))
        let falseExpression = trimmedWithoutTrailingSemicolons(String(body[falseRange]))
        guard !condition.isEmpty,
              shouldImplicitlyReturnLegadoFinalExpression(trueExpression),
              shouldImplicitlyReturnLegadoFinalExpression(falseExpression) else {
            return nil
        }
        return """
        if (\(condition)) {
        return (\(trueExpression));
        } else {
        return (\(falseExpression));
        }
        """
    }

    private func shouldImplicitlyReturnLegadoFinalExpression(_ expression: String) -> Bool {
        guard canImplicitlyReturnLegadoStatement(expression) else {
            return false
        }
        let isMultiline = expression.rangeOfCharacter(from: .newlines) != nil
        return !isMultiline || !containsTopLevelAssignment(expression)
    }

    private func trimmedWithoutTrailingSemicolons(_ body: String) -> String {
        var trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix(";") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private func finalExpressionBoundary(in body: String) -> String.Index? {
        var lastBoundary: String.Index?
        scanJavaScriptTopLevel(body) { event, index in
            switch event {
            case .semicolon, .blockEnd:
                let next = body.index(after: index)
                if body[next...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    lastBoundary = next
                }
            }
        }
        return lastBoundary
    }

    private func containsTopLevelStatementBoundary(_ body: String) -> Bool {
        var found = false
        scanJavaScriptTopLevel(body) { event, _ in
            switch event {
            case .semicolon, .blockEnd:
                found = true
            }
        }
        return found
    }

    private enum JavaScriptTopLevelEvent {
        case semicolon
        case blockEnd
    }

    private func scanJavaScriptTopLevel(_ body: String, onEvent: (JavaScriptTopLevelEvent, String.Index) -> Void) {
        var quote: Character?
        var escaping = false
        var regexLiteral = false
        var regexCharacterClass = false
        var previousSignificant: Character?
        var braceDepth = 0
        var bracketDepth = 0
        var parenDepth = 0
        var index = body.startIndex

        while index < body.endIndex {
            let char = body[index]
            defer {
                if quote == nil, !regexLiteral, !char.isWhitespace {
                    previousSignificant = char
                }
                index = body.index(after: index)
            }

            if regexLiteral {
                if escaping {
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else if char == "[" {
                    regexCharacterClass = true
                } else if char == "]" {
                    regexCharacterClass = false
                } else if char == "/", !regexCharacterClass {
                    regexLiteral = false
                }
                continue
            }

            if let currentQuote = quote {
                if escaping {
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else if char == currentQuote {
                    quote = nil
                }
                continue
            }

            if char == "\"" || char == "'" || char == "`" {
                quote = char
                continue
            }

            let regexPrefixCharacters: Set<Character> = [
                "(", "[", ",", "=", ":", ";", "!", "?", "&", "|",
                "+", "-", "*", "%", "~", "<", ">"
            ]
            if char == "/",
               previousSignificant == nil || regexPrefixCharacters.contains(previousSignificant!) {
                regexLiteral = true
                regexCharacterClass = false
                escaping = false
                continue
            }

            switch char {
            case "{":
                braceDepth += 1
            case "}":
                braceDepth = max(0, braceDepth - 1)
                if braceDepth == 0, bracketDepth == 0, parenDepth == 0 {
                    onEvent(.blockEnd, index)
                }
            case "[":
                bracketDepth += 1
            case "]":
                bracketDepth = max(0, bracketDepth - 1)
            case "(":
                parenDepth += 1
            case ")":
                parenDepth = max(0, parenDepth - 1)
            case ";":
                if braceDepth == 0, bracketDepth == 0, parenDepth == 0 {
                    onEvent(.semicolon, index)
                }
            default:
                break
            }
        }
    }

    private func canImplicitlyReturnLegadoStatement(_ statement: String) -> Bool {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !["}", ")", "]"].contains(trimmed),
              !trimmed.hasPrefix("}"),
              !trimmed.hasPrefix(")"),
              !trimmed.hasPrefix("]"),
              !trimmed.hasSuffix("{") else {
            return false
        }
        let lowered = trimmed.lowercased()
        let blockedKeywords = [
            "var", "let", "const", "if", "for", "while", "switch",
            "function", "async function", "class", "try", "catch",
            "finally", "else", "do", "return", "throw", "import",
            "export", "break", "continue", "debugger"
        ]
        return !blockedKeywords.contains { hasKeywordPrefix(lowered, keyword: $0) }
    }

    private func hasKeywordPrefix(_ loweredStatement: String, keyword: String) -> Bool {
        guard loweredStatement.hasPrefix(keyword) else { return false }
        let nextIndex = loweredStatement.index(loweredStatement.startIndex, offsetBy: keyword.count)
        guard nextIndex < loweredStatement.endIndex else { return true }
        let next = loweredStatement[nextIndex]
        return !(next.isLetter || next.isNumber || next == "_" || next == "$")
    }

    private func androidJavaMapDescription(_ entries: [(String, Any)]) -> String {
        let fields = entries.map { key, value in "\(key)=\(androidJavaMapValueDescription(value))" }
        return "{\(fields.joined(separator: ", "))}"
    }

    private func androidJavaMapValueDescription(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        if let number = value as? NSNumber {
            let type = String(cString: number.objCType)
            return ["f", "d"].contains(type) ? String(number.doubleValue) : number.stringValue
        }
        if let array = value as? NSArray {
            return "[\(array.map(androidJsonSmartValueDescription).joined(separator: ","))]"
        }
        if let array = value as? [Any] {
            return "[\(array.map(androidJsonSmartValueDescription).joined(separator: ","))]"
        }
        if let dictionary = value as? NSDictionary,
           JSONSourceObjectOrder.keys(for: dictionary) != nil {
            return androidJavaMapDescription(androidJavaMapEntries(dictionary))
        }
        if let dictionary = value as? [String: Any] {
            return androidJavaMapDescription(dictionary.map { ($0.key, $0.value) })
        }
        if let dictionary = value as? NSDictionary {
            return androidJavaMapDescription(androidJavaMapEntries(dictionary))
        }
        return stringValue(value)
    }

    /// json-smart's JSONArray text is compact JSON. It differs from Java
    /// List.toString(): strings are quoted, nested objects use JSON braces,
    /// and no spaces are inserted after commas.
    private func androidJsonSmartValueDescription(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let text = value as? String {
            guard let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed]),
                  let encoded = String(data: data, encoding: .utf8) else { return "\"\(text)\"" }
            return encoded
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            let type = String(cString: number.objCType)
            return ["f", "d"].contains(type) ? String(number.doubleValue) : number.stringValue
        }
        if let array = value as? NSArray {
            return "[\(array.map(androidJsonSmartValueDescription).joined(separator: ","))]"
        }
        if let array = value as? [Any] {
            return "[\(array.map(androidJsonSmartValueDescription).joined(separator: ","))]"
        }
        if let dictionary = value as? NSDictionary,
           JSONSourceObjectOrder.keys(for: dictionary) != nil {
            let fields = androidJavaMapEntries(dictionary).map { key, child in
                "\(androidJsonSmartValueDescription(key)):\(androidJsonSmartValueDescription(child))"
            }
            return "{\(fields.joined(separator: ","))}"
        }
        if let dictionary = value as? [String: Any] {
            let fields = dictionary.map { key, child in
                "\(androidJsonSmartValueDescription(key)):\(androidJsonSmartValueDescription(child))"
            }
            return "{\(fields.joined(separator: ","))}"
        }
        if let dictionary = value as? NSDictionary {
            let fields = androidJavaMapEntries(dictionary).map { key, child in
                "\(androidJsonSmartValueDescription(key)):\(androidJsonSmartValueDescription(child))"
            }
            return "{\(fields.joined(separator: ","))}"
        }
        return androidJsonSmartValueDescription(stringValue(value))
    }

    private func androidJavaMapEntries(_ dictionary: NSDictionary) -> [(String, Any)] {
        if let keys = JSONSourceObjectOrder.keys(for: dictionary) {
            return keys.compactMap { key in dictionary[key].map { (key, $0) } }
        }
        var entries: [(String, Any)] = []
        let enumerator = dictionary.keyEnumerator()
        while let key = enumerator.nextObject() {
            let name = key as? String ?? String(describing: key)
            if let child = dictionary[key] { entries.append((name, child)) }
        }
        return entries
    }

    private func evaluateSingleRule(
        _ rawRule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState? = nil,
        parsingContext: LegadoRuleParsingContext? = nil
    ) throws -> [String] {
        var rule = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty else { return [] }
        let context = parsingContext ?? ruleParsingContext(
            for: rule,
            getter: .string,
            node: node
        )
        let loweredRule = rule.lowercased()
        if context.backend == .javaScript
            || loweredRule.hasPrefix("@js:")
            || (loweredRule.hasPrefix("<js>") && loweredRule.hasSuffix("</js>")) {
            if loweredRule.hasPrefix("<js>"),
               let closeRange = rule.range(of: "</js>", options: [.caseInsensitive]) {
                let script = String(rule[rule.index(rule.startIndex, offsetBy: 4)..<closeRange.lowerBound])
                let remainder = String(rule[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let output = try evaluateLegadoJS(script: script, result: node.value, params: params, state: state)
                let value = stringValue(output)
                if remainder.isEmpty {
                    return [value].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                }
                let innerNode = LegadoRuleNode(
                    value: value,
                    baseURL: node.baseURL,
                    redirectURL: node.redirectURL,
                    index: node.index,
                    markupMode: .auto
                )
                let result = try string(
                    rule: remainder,
                    node: innerNode,
                    params: params,
                    preferHTML: preferHTML,
                    state: state
                )
                return result.isEmpty ? [] : [result]
            }
            let script = loweredRule.hasPrefix("@js:") ? rule : "@js:\(rule)"
            let output = try evaluateLegadoJS(script: script, result: node.value, params: params, state: state)
            return [stringValue(output)].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }

        if rule.hasPrefix("@get:{"), rule.hasSuffix("}") {
            let key = String(rule.dropFirst(6).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if let stored = legadoStoredValue(for: key, params: params) {
                return [stored]
            }
            return []
        }

        let didReplaceInlineGet = rule.contains("@get:{")
        if didReplaceInlineGet {
            rule = replacingInlineGetPlaceholders(in: rule, params: params)
            guard !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        }
        if isLiteralURLValue(rule) {
            return [rule]
        }

        if let captureValue = interpolatedRegexCaptureRule(rule, node: node) {
            return [captureValue]
        }

        if context.backend == .jsonPath {
            let values = evaluateJSONRule(rule, node: node)
            return values.isEmpty && didReplaceInlineGet ? [rule] : values
        }

        if context.backend == .regex {
            let pattern = regexNodePattern(rule) ?? rule
            let values = regexNodeMatches(pattern: pattern, in: traversalString(for: node.value))
                .map { $0.fullMatch }
            return values
        }

        let values = evaluateHTMLRule(
            rule,
            node: node,
            params: params,
            preferHTML: preferHTML,
            state: state,
            backend: context.backend
        )
        return values.isEmpty && didReplaceInlineGet ? [rule] : values
    }

    private func replacingInlineGetPlaceholders(in rule: String, params: LegadoRuntimeParams) -> String {
        var output = ""
        var remainder = rule[...]
        let prefix = "@get:{"
        while let range = remainder.range(of: prefix) {
            output.append(contentsOf: remainder[..<range.lowerBound])
            let keyStart = range.upperBound
            guard let close = remainder[keyStart...].firstIndex(of: "}") else {
                output.append(contentsOf: remainder[range.lowerBound...])
                return output
            }
            let key = String(remainder[keyStart..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            output += legadoStoredValue(for: key, params: params) ?? ""
            remainder = remainder[remainder.index(after: close)...]
        }
        output.append(contentsOf: remainder)
        return output
    }

    private func nativeObjectDirectValue(for rule: String, in value: Any) -> Any? {
        let key = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              !key.contains("&&"),
              !key.contains("||"),
              !key.contains("%%"),
              !key.contains("##"),
              !key.contains("{{"),
              !key.lowercased().hasPrefix("@get:") else {
            return nil
        }
        if let dictionary = value as? [String: Any] {
            return dictionary[key]
        }
        if let dictionary = value as? NSDictionary {
            return dictionary[key]
        }
        return nil
    }

    private func nativeObjectLookupRule(
        _ sourceRule: LegadoSourceRuleIR,
        materializedRule: String
    ) -> String {
        guard sourceRule.backendSyntax == .css else { return materializedRule }
        // AnalyzeRule.SourceRule intentionally retains @CSS: until JSoup
        // receives the rule. The NativeObject branch runs before JSoup, so its
        // direct property lookup uses the retained prefix as part of the key.
        return "@CSS:\(materializedRule)"
    }

    /// Android's NativeObject branch selects the materialized rule text when
    /// `SourceRule.getParamSize() > 1` (for example a literal plus `{{...}}`
    /// or `@get:{...}`). A single literal segment is always a direct property
    /// lookup, even when that property is absent; it must never fall through
    /// to the normal backend evaluator.
    private func hasMultipleMakeUpSegments(_ sourceRule: LegadoSourceRuleIR) -> Bool {
        if !sourceRule.inlineExpressions.isEmpty {
            return true
        }
        let text = sourceRule.backendRule
        if text.range(of: #"(?i)@get:\{[^}]*\}"#, options: .regularExpression) != nil {
            return true
        }
        return text.range(of: #"\$\d{1,2}"#, options: .regularExpression) != nil
    }

    private func isDictionaryLike(_ value: Any?) -> Bool {
        guard let value else { return false }
        return value is [String: Any] || value is NSDictionary
    }

    private func hasMaterializedLiteralOutsidePlaceholder(_ sourceRule: LegadoSourceRuleIR) -> Bool {
        var remainder = sourceRule.backendRule
        for pattern in [#"(?i)@get:\{[^}]*\}"#, #"\{\{.*?\}\}"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
                continue
            }
            let range = NSRange(remainder.startIndex..<remainder.endIndex, in: remainder)
            remainder = regex.stringByReplacingMatches(
                in: remainder,
                range: range,
                withTemplate: ""
            )
        }
        return !remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func legadoStoredValue(for key: String, params: LegadoRuntimeParams) -> String? {
        for scopeID in legadoReadScopeIDs(params: params) {
            let localKey = putGetVariableKey(key, scopeID: scopeID)
            if let stored = putGetVariables[localKey], !stored.isEmpty {
                touchPutGetVariable(localKey)
                return stored
            }
            if let stored = javaScriptRuntime.legadoVariable(sourceKey: scopeID, for: key), !stored.isEmpty {
                return stored
            }
        }
        return nil
    }

    private func putGetVariableKey(_ key: String, params: LegadoRuntimeParams) -> PutGetVariableKey {
        putGetVariableKey(key, scopeID: legadoPutScopeID(params: params))
    }

    private func putGetVariableKey(_ key: String, scopeID: String) -> PutGetVariableKey {
        PutGetVariableKey(
            sourceKey: scopeID.trimmingCharacters(in: .whitespacesAndNewlines),
            key: key.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Android AnalyzeRule.put() stores in the first available mutable
    /// context, while AnalyzeRule.get() walks the same contexts as a
    /// fallback chain. Keep rule-data identity separate from the source root;
    /// a Book-backed RuleData intentionally shares the Book scope.
    private func legadoReadScopeIDs(params: LegadoRuntimeParams) -> [String] {
        let sourceID = params.source.bookSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceID.isEmpty else { return [] }

        var scopes: [String] = []
        func append(_ scopeID: String?) {
            guard let scopeID else { return }
            let normalized = scopeID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, !scopes.contains(normalized) else { return }
            scopes.append(normalized)
        }

        if params.ruleScope.hasChapterContext {
            append(params.ruleScope.chapterScopeID)
        }
        if params.ruleScope.hasBookContext {
            append(params.ruleScope.bookScopeID)
        }
        if let ruleData = params.modelObjects.ruleData {
            let sharesBook = ruleData === params.modelObjects.book
            if !sharesBook || !params.ruleScope.hasBookContext {
                append(sharesBook
                    ? "\(sourceID)::book::\(params.modelObjects.book.identity)"
                    : "\(sourceID)::ruleData::\(ruleData.identity)")
            }
        }
        append(sourceID)
        return scopes
    }

    private func legadoPutScopeID(params: LegadoRuntimeParams) -> String {
        legadoReadScopeIDs(params: params).first
            ?? params.source.bookSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func evaluateJSONRule(_ rawRule: String, node: LegadoRuleNode) -> [String] {
        let rule = stripRuleModePrefix(rawRule)
        let object = decodedJSONNodeValue(node.value)
        if rule.isEmpty {
            return [stringValue(object)]
        }
        if let interpolated = interpolateJSONTemplate(rule, object: object) {
            return [interpolated]
        }
        if let dictionary = object as? [String: Any],
           !rule.hasPrefix("$."),
           !rule.hasPrefix("$[") {
            if let direct = dictionary[rule] {
                return [stringValue(direct)]
            }
            if let direct = dictionary[rule.replacingOccurrences(of: "@", with: "")] {
                return [stringValue(direct)]
            }
        }
        let jsonValue = (node.value as? String).map { jsonPathParser.read(at: rule, inJSON: $0) }
            ?? jsonPathParser.read(at: rule, in: object)
        if let value = jsonValue {
            return [stringValue(value)]
        }
        return []
    }

    private func decodedJSONNodeValue(_ value: Any) -> Any {
        guard let text = value as? String,
              let data = text.data(using: .utf8),
              let decoded = decodeJSON(text) else {
            return value
        }
        // Some source rules decode JSON into native nodes before a later
        // JSONPath atom reads them (for example `<js>java.t2s(result)</js>`
        // followed by `$..list[*]`). Preserve the original key order here,
        // while the JSON text that defines that order is still available.
        if JSONSourceObjectOrder.containsDictionary(in: decoded),
           let sourceKeys = JSONSourceObjectOrder.keys(in: data) {
            JSONSourceObjectOrder.register(sourceKeys, in: decoded)
        }
        return decoded
    }

    private func interpolateJSONTemplate(_ rule: String, object: Any) -> String? {
        guard isJSONObject(object),
              containsJSONPathTemplate(rule) else {
            return nil
        }
        var output = ""
        var cursor = rule.startIndex
        var didReplace = false

        while let open = rule[cursor...].firstIndex(of: "{") {
            output.append(contentsOf: rule[cursor..<open])
            guard let close = jsonPathTemplateClosingBrace(in: rule, openingAt: open) else {
                output.append(contentsOf: rule[open...])
                return didReplace ? output : nil
            }
            let body = String(rule[rule.index(after: open)..<close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isJSONPathTemplateBody(body) {
                if let replacement = jsonPathParser.string(at: body, in: object),
                   !replacement.isEmpty {
                    output += replacement
                    didReplace = true
                } else {
                    // Keep an unresolved Android JSONPath template literal intact.
                    output.append(contentsOf: rule[open...close])
                }
                cursor = rule.index(after: close)
            } else {
                // Request options can contain a template inside a JSON object,
                // for example `...,{"body":"id={$.bookId}"}`. Preserve the
                // object brace and continue scanning for the nested template.
                output.append("{")
                cursor = rule.index(after: open)
            }
        }

        output.append(contentsOf: rule[cursor...])
        return didReplace ? output : nil
    }

    private func containsJSONPathTemplate(_ rule: String) -> Bool {
        var cursor = rule.startIndex
        while let open = rule[cursor...].firstIndex(of: "{") {
            guard let close = jsonPathTemplateClosingBrace(in: rule, openingAt: open) else {
                return false
            }
            let body = rule[rule.index(after: open)..<close]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isJSONPathTemplateBody(body) {
                return true
            }
            cursor = rule.index(after: open)
        }
        return false
    }

    /// Android's JSONPath `innerRule("{$.")` uses a code-balanced scanner.
    /// A template may contain nested brackets/parentheses and quoted braces,
    /// e.g. `{$.items[?(@.text == '}')][0].name}`. A first-`}` search would
    /// truncate that predicate before the JSONPath backend sees it.
    private func jsonPathTemplateClosingBrace(
        in text: String,
        openingAt opening: String.Index
    ) -> String.Index? {
        var index = opening
        var braceDepth = 0
        var bracketDepth = 0
        var quote: Character?
        var escaped = false

        while index < text.endIndex {
            let character = text[index]
            if let currentQuote = quote {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == currentQuote {
                    quote = nil
                }
                index = text.index(after: index)
                continue
            }

            if character == "'" || character == "\"" {
                quote = character
            } else {
                switch character {
                case "[": bracketDepth += 1
                case "]": bracketDepth = max(bracketDepth - 1, 0)
                case "{":
                    if bracketDepth == 0 {
                        braceDepth += 1
                    }
                case "}":
                    if bracketDepth == 0 {
                        if braceDepth == 1 {
                            return index
                        }
                        braceDepth = max(braceDepth - 1, 0)
                    }
                default: break
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private func isJSONPathTemplateBody(_ body: String) -> Bool {
        // AnalyzeByJSonPath registers innerRule with the literal `{$.`
        // prefix. `$` and `$[` are valid direct JSONPath expressions, but
        // they are not Android innerRule templates.
        body.hasPrefix("$.")
    }

    private func evaluateHTMLRule(
        _ rawRule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState? = nil,
        backend: LegadoRuleBackend = .jsoup
    ) -> [String] {
        let html = traversalString(for: node.value)
        let parserMarkupMode = node.markupMode
        let detection: LegadoMarkupDetection = backend == .xpath ? .xpath : .jsoup
        let document: HTMLXPathDocument
        if backend == .xpath, let identity = node.xpathNodeIdentity {
            document = identity.document
        } else {
            guard !html.isEmpty,
                  let parsedDocument = try? htmlXPathParser.document(
                      html: html,
                      markupMode: parserMarkupMode,
                      detection: detection
                  ) else {
                return []
            }
            document = parsedDocument
        }
        var rule = stripRuleModePrefix(rawRule)
        var hasExplicitCurrentNodeOutput = false
        // Legacy JSoup output-only rules are commonly written as `@text`,
        // `@href`, etc.  The leading `@` denotes the current element output,
        // not an empty selector segment. Normalize it before the selector
        // backend so the fragment root is evaluated exactly once.
        if rule.hasPrefix("@"),
           !rule.lowercased().hasPrefix("@css:"),
           !rule.lowercased().hasPrefix("@xpath:"),
           !rule.lowercased().hasPrefix("@json:"),
           !rule.lowercased().hasPrefix("@js:") {
            let candidate = String(rule.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                rule = candidate
                hasExplicitCurrentNodeOutput = true
            }
        }
        let loweredRule = rule.lowercased()

        // Android's ElementsSingle also owns selector-only rules.  The
        // default output for `class.book[3:1]` is text (or outer HTML when
        // preferHTML is requested), so route the selected collection through
        // the same post-selection path used by explicit `@text`/`@html`
        // traversal rules.  Keeping this at the string boundary avoids
        // losing Android's source order in the XPath compatibility fallback.
        if backend == .jsoup,
           let indexSelector = LegadoJSoupIndexSelector.parse(rule) {
            let baseRule = indexSelector.baseRule.isEmpty ? "children" : indexSelector.baseRule
            let selectedNodes = (try? evaluateNodeRule(
                baseRule,
                node: node,
                params: params,
                parsingContext: LegadoRuleParsingContext(backend: .jsoup, getter: .elements)
            )) ?? []
            let outputToken = preferHTML ? "html" : "text"
            return indexSelector.apply(to: selectedNodes).flatMap { selectedNode in
                evaluateHTMLRule(
                    outputToken,
                    node: selectedNode,
                    params: params,
                    preferHTML: preferHTML,
                    state: state,
                    backend: .jsoup
                )
            }
        }

        if loweredRule.hasPrefix("@js:") {
            if let output = try? evaluateLegadoJS(script: rule, result: node.value, params: params, state: state) {
                let value = stringValue(output).trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? [] : [value]
            }
            return []
        }

        if loweredRule.hasPrefix("<js>") {
            if let closeRange = rule.range(of: "</js>", options: [.caseInsensitive]) {
                let script = String(rule[rule.index(rule.startIndex, offsetBy: 4)..<closeRange.lowerBound])
                let remainder = String(rule[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let output = try? evaluateLegadoJS(script: script, result: node.value, params: params, state: state) {
                    let value = stringValue(output)
                    if remainder.isEmpty {
                        return [value].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    }
                    let innerNode = LegadoRuleNode(
                        value: value,
                        baseURL: node.baseURL,
                        redirectURL: node.redirectURL,
                        markupMode: .auto
                    )
                    if let result = try? string(rule: remainder, node: innerNode, params: params, preferHTML: preferHTML, state: state),
                       !result.isEmpty {
                        return [result]
                    }
                    return []
                }
            }
        }

        // A final output token applied to the current element is a JSoup
        // operation, not a CSS selector named `html`/`text`/`all`. Resolve it
        // directly from the fragment so html removes script/style and
        // textNodes/ownText preserve their Android-specific shape.
        if (hasExplicitCurrentNodeOutput || isCurrentNodeOutputToken(rule)),
           let values = try? htmlXPathParser.rootOutputValues(output: rule, in: document),
           !values.isEmpty {
            return values
        }

        if backend == .xpath || (backend == .jsoup && isXPathRule(rawRule)) {
            let xpath = normalizeJQueryPseudoXPath(rule)
            let contextNode = node.xpathNodeIdentity?.node
                ?? (xpath.hasPrefix(".") ? htmlXPathParser.fragmentRootNode(in: document) : nil)
            if preferHTML {
                if let value = try? htmlXPathParser.string(for: xpath, in: document, node: contextNode, preferHTML: true),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return [value]
                }
            }
            return ((try? htmlXPathParser.strings(for: xpath, in: document, node: contextNode)) ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        if let values = try? evaluateLegadoChainedStringRule(
            rule,
            node: node,
            params: params,
            preferHTML: preferHTML,
            state: state,
            parsingContext: LegadoRuleParsingContext(backend: backend, getter: .string)
        ) {
            return values
        }

        let cssRule = parseCSSResultRule(rule, preferHTML: preferHTML)
        // A CSS selector followed by a legacy output token still uses
        // ElementsSingle's ordered indexes. The XPath fallback below treats
        // `.1:-2` as a range and loses descending order; the existing index
        // selector already implements Android's dot union / bracket range.
        if !rawRule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("@css:"),
           let indexSelector = LegadoJSoupIndexSelector.parse(cssRule.selector) {
            let candidates = (try? evaluateNodeRule(
                cssRule.selector, node: node, params: params,
                parsingContext: LegadoRuleParsingContext(backend: .jsoup, getter: .elements)
            )) ?? []
            let selected = androidMalformedDLAnchorCandidates(
                candidates,
                selector: indexSelector,
                sourceHTML: html,
                malformedInlineNesting: document.didDetectMalformedInlineNesting
                    || (node.value as? HTMLSelectedElement)?.didDetectMalformedInlineNesting == true
            )
            return selected.flatMap {
                evaluateHTMLRule(cssRule.output, node: $0, params: params,
                    preferHTML: preferHTML, state: state, backend: .jsoup)
            }
        }
        if let values = currentNodeOutputValues(output: cssRule.output, selector: cssRule.selector, document: document) {
            return values
        }

        // Prefer the Jsoup-compatible SwiftSoup selector semantics for
        // ordinary CSS. Legacy Legado selectors still return nil here and
        // continue through the existing XPath converter below.
        if let values = try? htmlXPathParser.cssValues(
            selector: cssRule.selector,
            output: cssRule.output,
            in: document
        ), !values.isEmpty {
            return values
        }

        let xpath = xpathForCSSSelector(cssRule.selector)
        guard let nodes = try? htmlXPathParser.nodes(for: xpath, in: document), !nodes.isEmpty else {
            return []
        }

        var values: [String] = []
        for node in nodes {
            switch cssRule.output {
            case "text":
                if let value = try? htmlXPathParser.firstString(for: "string(.)", in: document, node: node),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    values.append(value)
                }
            case "ownText", "textNodes":
                if let value = try? htmlXPathParser.firstString(for: "text()", in: document, node: node),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    values.append(value)
                }
            case "html", "all":
                if let value = try? htmlXPathParser.firstString(for: ".", in: document, node: node, preferHTML: true),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    values.append(value)
                }
            default:
                let attr = cssRule.output
                if let value = try? htmlXPathParser.firstString(for: "@\(attr)", in: document, node: node),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    values.append(value)
                }
            }
        }
        return values
    }

    /// Jsoup 1.16.2's adoption-agency repair exposes three copies of the
    /// enclosing book link before a nested `latest_title` link in malformed
    /// search-result `<dl>` rows. SwiftSoup exposes only the two source anchors,
    /// which makes legacy `tag.a.1@href` select the latest-chapter URL. Recreate
    /// only the captured index view for this malformed book/latest-link shape.
    private func androidMalformedDLAnchorCandidates(
        _ candidates: [LegadoRuleNode],
        selector: LegadoJSoupIndexSelector,
        sourceHTML: String,
        malformedInlineNesting: Bool
    ) -> [LegadoRuleNode] {
        guard malformedInlineNesting,
              selector.baseRule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "tag.a",
              selector.items.count == 1,
              let index = selector.items.first,
              case .index(1) = index,
              candidates.count == 2 else {
            return candidates
        }
        let enclosingHTML = traversalString(for: candidates[0].value)
        let latestHTML = traversalString(for: candidates[1].value)
        guard (sourceHTML + enclosingHTML).lowercased().contains("<dt"),
              let enclosingURL = firstHTMLAttribute("href", in: enclosingHTML),
              let latestURL = firstHTMLAttribute("href", in: latestHTML),
              let latestClass = firstHTMLAttribute("class", in: latestHTML),
              latestClass.split(whereSeparator: \.isWhitespace).contains(where: {
                  String($0).caseInsensitiveCompare("latest_title") == .orderedSame
              }),
              let enclosingComponents = URLComponents(string: enclosingURL),
              let latestComponents = URLComponents(string: latestURL),
              enclosingComponents.path.hasSuffix(".html") else {
            return candidates
        }
        let bookPath = String(enclosingComponents.path.dropLast(".html".count))
        guard latestComponents.path.hasPrefix(bookPath + "/") else { return candidates }
        return [candidates[0], candidates[0], candidates[0], candidates[1]]
    }

    private func firstHTMLAttribute(_ name: String, in html: String) -> String? {
        let pattern = #"(?is)<a\b[^>]*\b\#(NSRegularExpression.escapedPattern(for: name))\s*=\s*[\"']([^\"']*)[\"']"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsHTML = html as NSString
        let range = NSRange(location: 0, length: nsHTML.length)
        guard let match = expression.firstMatch(in: html, range: range),
              match.numberOfRanges > 1 else {
            return nil
        }
        return nsHTML.substring(with: match.range(at: 1))
    }

    private func currentNodeOutputValues(output: String, selector: String, document: HTMLXPathDocument) -> [String]? {
        let trimmedSelector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedSelector == trimmedOutput,
              isCurrentNodeOutputToken(trimmedOutput) else {
            return nil
        }

        // The final output token is owned by the Android Jsoup backend even
        // when the preceding selector used the libxml2 compatibility path.
        // This keeps text/ownText/textNodes/html/all semantics identical for
        // legacy traversal and ordinary CSS rules.
        if let values = try? htmlXPathParser.rootOutputValues(output: trimmedOutput, in: document),
           !values.isEmpty {
            return values
        }

        let currentElementXPath = "(//*[not(self::html) and not(self::body)])[1]"
        let value: String?
        switch trimmedOutput {
        case "text":
            value = try? htmlXPathParser.firstString(for: "string(\(currentElementXPath))", in: document)
        case "ownText", "textNodes":
            value = try? htmlXPathParser.firstString(for: "normalize-space(\(currentElementXPath)/text()[1])", in: document)
        case "html", "all":
            value = try? htmlXPathParser.firstString(for: currentElementXPath, in: document, preferHTML: true)
        default:
            value = try? htmlXPathParser.firstString(for: "\(currentElementXPath)/@\(trimmedOutput)", in: document)
        }

        let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return normalized.isEmpty ? [] : [normalized]
    }

    private func isCurrentNodeOutputToken(_ token: String) -> Bool {
        switch token {
        case "text", "ownText", "textNodes", "html", "all",
             "href", "src", "data-src", "data-original", "data-original-src",
             "data-lazy-src", "data-url", "value", "content", "title", "alt":
            return true
        default:
            return false
        }
    }

    private func parseCSSResultRule(_ rawRule: String, preferHTML: Bool) -> (selector: String, output: String) {
        // Cache key includes preferHTML since it affects the default output.
        let cacheKey = "\(rawRule)|html=\(preferHTML)"
        if let cached = cssResultCache[cacheKey] { return cached }
        let parts = splitCSSRule(rawRule)
        let result: (String, String)
        if parts.count > 1 {
            let output = parts.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let selector = parts.dropLast().joined(separator: "@")
            result = output.isEmpty ? (selector, preferHTML ? "html" : "text") : (selector, output)
        } else if isCurrentNodeOutputToken(rawRule) {
            result = (rawRule, rawRule)
        } else {
            result = (rawRule, preferHTML ? "html" : "text")
        }
        cacheSet(result, for: cacheKey, in: &cssResultCache)
        return result
    }

    private func xpathForElementRule(_ rawRule: String) -> String {
        if let cached = xpathCache[rawRule] { return cached }
        let stripped = stripRuleModePrefix(rawRule)
        let result: String
        if isXPathRule(rawRule) {
            result = normalizeJQueryPseudoXPath(stripped)
        } else {
            result = xpathForCSSSelector(stripped)
        }
        cacheSet(result, for: rawRule, in: &xpathCache)
        return result
    }

    private func xpathForCSSSelector(_ rawSelector: String) -> String {
        let selector = rawSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selector.isEmpty else { return "//*" }
        if ["children", "child", ">"].contains(selector) {
            return "(//*[not(self::html) and not(self::body)])[1]/*"
        }
        if selector.hasPrefix("/") {
            return cssSelectorConverter.xpath(for: selector)
        }
        if let cached = xpathCache[selector] { return cached }
        let result = cssSelectorConverter.xpath(for: selector)
        cacheSet(result, for: selector, in: &xpathCache)
        return result
    }

    private func xpathSegment(for rawToken: String) -> String {
        var token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached = segmentCache[token] { return cached }

        let originalToken = token
        let pseudo = extractJQueryPseudos(from: token)
        token = pseudo.baseToken
        let positionPredicate = extractTrailingPositionPredicate(from: &token)
        token = token.replacingOccurrences(of: #"\[-?\d+(?::[+-]?\d+){0,2}\]$"#, with: "", options: .regularExpression)
        token = token.replacingOccurrences(of: #"[.!]-?\d+(?::[+-]?\d+){0,2}$"#, with: "", options: .regularExpression)

        let baseResult: String
        if token.isEmpty || token == "*" {
            baseResult = "*"
        } else if token.hasPrefix("class.") {
            baseResult = "*[\(classPredicate(String(token.dropFirst(6))))]"
        } else if token.hasPrefix("tag.") {
            baseResult = String(token.dropFirst(4)).nonBlank ?? "*"
        } else if token.hasPrefix("id.") {
            baseResult = "*[@id=\(xpathLiteral(String(token.dropFirst(3))))]"
        } else if token.hasPrefix("text.") {
            baseResult = "*[contains(string(.), \(xpathLiteral(String(token.dropFirst(5)))))]"
        } else if ["children", "child", ">"].contains(token) {
            baseResult = "*"
        } else if token.hasPrefix(".") {
            baseResult = "*[\(classPredicate(String(token.dropFirst())))]"
        } else if token.hasPrefix("#") {
            baseResult = "*[@id=\(xpathLiteral(String(token.dropFirst())))]"
        } else if let hash = token.firstIndex(of: "#") {
            let tag = String(token[..<hash]).nonBlank ?? "*"
            let id = String(token[token.index(after: hash)...])
            baseResult = "\(tag)[@id=\(xpathLiteral(id))]"
        } else if let dot = token.firstIndex(of: ".") {
            let tag = String(token[..<dot]).nonBlank ?? "*"
            let cls = String(token[token.index(after: dot)...])
            baseResult = "\(tag)[\(classPredicate(cls))]"
        } else if token.contains("["),
                  let open = token.firstIndex(of: "["),
                  let close = token.lastIndex(of: "]"),
                  close > open {
            let tag = String(token[..<open]).nonBlank ?? "*"
            let body = String(token[token.index(after: open)..<close])
            if let eq = body.firstIndex(of: "=") {
                let key = body[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
                let rawValue = body[body.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                baseResult = "\(tag)[@\(key)=\(xpathLiteral(String(rawValue)))]"
            } else {
                baseResult = "\(tag)[@\(body)]"
            }
        } else {
            baseResult = token
        }

        var predicates = pseudo.predicates
        if let positionPredicate {
            predicates.append(positionPredicate)
        }
        let result = baseResult + predicates.map { "[\($0)]" }.joined()
        cacheSet(result, for: originalToken, in: &segmentCache)
        return result
    }

    private func extractTrailingPositionPredicate(from token: inout String) -> String? {
        if let range = token.range(of: #"\[[^\]]+\]$"#, options: .regularExpression) {
            let suffix = String(token[range])
            let body = String(suffix.dropFirst().dropLast())
            if let predicate = indexListPredicate(body) {
                token.removeSubrange(range)
                return predicate
            }
        }

        if let range = token.range(of: #"[.!]-?\d+(?::-?\d+)*$"#, options: .regularExpression) {
            let suffix = String(token[range])
            let marker = suffix.first
            let body = String(suffix.dropFirst())
            if let predicate = indexListPredicate(body, excluding: marker == "!") {
                token.removeSubrange(range)
                return predicate
            }
        }

        return nil
    }

    private func indexListPredicate(_ rawBody: String, excluding forcedExcluding: Bool = false) -> String? {
        var body = rawBody.replacingOccurrences(of: " ", with: "")
        guard !body.isEmpty else { return nil }
        var excluding = forcedExcluding
        if body.hasPrefix("!") {
            excluding = true
            body.removeFirst()
        }
        let predicates = body.split(separator: ",").compactMap { indexItemPredicate(String($0)) }
        guard !predicates.isEmpty else { return nil }
        let joined = predicates.joined(separator: " or ")
        return excluding ? "not(\(joined))" : joined
    }

    private func indexItemPredicate(_ item: String) -> String? {
        if item.contains(":") {
            let parts = item.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, parts.count <= 3 else { return nil }
            let start = parts[0].isEmpty ? nil : Int(parts[0])
            let end = parts[1].isEmpty ? nil : Int(parts[1])
            let step = parts.count == 3 ? (Int(parts[2]) ?? 1) : 1
            guard step != 0 else { return nil }
            return rangePredicate(start: start, end: end, step: abs(step))
        }
        guard let index = Int(item) else { return nil }
        return positionPredicate(forZeroBasedIndex: index)
    }

    private func rangePredicate(start: Int?, end: Int?, step: Int) -> String {
        let startExpression = positionExpression(forZeroBasedIndex: start ?? 0)
        let endExpression = end.map(positionExpression(forZeroBasedIndex:)) ?? "last()"
        var predicates = ["position() >= \(startExpression)", "position() <= \(endExpression)"]
        if step > 1 {
            predicates.append("(position() - \(startExpression)) mod \(step) = 0")
        }
        return "(\(predicates.joined(separator: " and ")))"
    }

    private func positionPredicate(forZeroBasedIndex index: Int) -> String {
        "position() = \(positionExpression(forZeroBasedIndex: index))"
    }

    private func positionExpression(forZeroBasedIndex index: Int) -> String {
        if index >= 0 {
            return "\(index + 1)"
        }
        if index == -1 {
            return "last()"
        }
        return "last() - \(abs(index) - 1)"
    }

    private func extractJQueryPseudos(from rawToken: String) -> (baseToken: String, predicates: [String]) {
        var base = ""
        var predicates: [String] = []
        var index = rawToken.startIndex
        var bracketDepth = 0
        var quote: Character?

        while index < rawToken.endIndex {
            let ch = rawToken[index]
            if let currentQuote = quote {
                base.append(ch)
                if ch == currentQuote {
                    quote = nil
                }
                index = rawToken.index(after: index)
                continue
            }

            if ch == "\"" || ch == "'" {
                quote = ch
                base.append(ch)
                index = rawToken.index(after: index)
                continue
            }
            if ch == "[" {
                bracketDepth += 1
                base.append(ch)
                index = rawToken.index(after: index)
                continue
            }
            if ch == "]" {
                bracketDepth = max(0, bracketDepth - 1)
                base.append(ch)
                index = rawToken.index(after: index)
                continue
            }
            guard ch == ":", bracketDepth == 0 else {
                base.append(ch)
                index = rawToken.index(after: index)
                continue
            }

            let remainder = rawToken[index...]
            if remainder.hasPrefix(":first") {
                predicates.append("position() = 1")
                index = rawToken.index(index, offsetBy: ":first".count)
            } else if remainder.hasPrefix(":last") {
                predicates.append("position() = last()")
                index = rawToken.index(index, offsetBy: ":last".count)
            } else if remainder.hasPrefix(":contains("),
                      let parsed = parenthesizedArgument(in: rawToken, name: ":contains", at: index) {
                predicates.append("contains(., \(xpathLiteral(normalizePseudoArgument(parsed.argument))))")
                index = parsed.nextIndex
            } else if remainder.hasPrefix(":eq("),
                      let parsed = parenthesizedArgument(in: rawToken, name: ":eq", at: index),
                      let position = Int(normalizePseudoArgument(parsed.argument)) {
                predicates.append(positionPredicate(forZeroBasedIndex: position))
                index = parsed.nextIndex
            } else if remainder.hasPrefix(":gt("),
                      let parsed = parenthesizedArgument(in: rawToken, name: ":gt", at: index),
                      let position = Int(normalizePseudoArgument(parsed.argument)) {
                if position < 0 {
                    predicates.append("position() > last() - \(abs(position))")
                } else {
                    predicates.append("position() > \(position + 1)")
                }
                index = parsed.nextIndex
            } else if remainder.hasPrefix(":lt("),
                      let parsed = parenthesizedArgument(in: rawToken, name: ":lt", at: index),
                      let position = Int(normalizePseudoArgument(parsed.argument)) {
                if position < 0 {
                    predicates.append("position() < last() - \(abs(position) - 1)")
                } else {
                    predicates.append("position() < \(position + 1)")
                }
                index = parsed.nextIndex
            } else if remainder.hasPrefix(":even") {
                predicates.append("position() mod 2 = 1")
                index = rawToken.index(index, offsetBy: ":even".count)
            } else if remainder.hasPrefix(":odd") {
                predicates.append("position() mod 2 = 0")
                index = rawToken.index(index, offsetBy: ":odd".count)
            } else if remainder.hasPrefix(":has("),
                      let parsed = parenthesizedArgument(in: rawToken, name: ":has", at: index) {
                predicates.append(".//\(relativeXPathForCSSSelector(normalizePseudoArgument(parsed.argument)))")
                index = parsed.nextIndex
            } else if remainder.hasPrefix(":not("),
                      let parsed = parenthesizedArgument(in: rawToken, name: ":not", at: index),
                      let predicate = negatedPredicate(for: normalizePseudoArgument(parsed.argument)) {
                predicates.append(predicate)
                index = parsed.nextIndex
            } else {
                base.append(ch)
                index = rawToken.index(after: index)
            }
        }

        return (base.trimmingCharacters(in: .whitespacesAndNewlines), predicates)
    }

    private func parenthesizedArgument(
        in token: String,
        name: String,
        at start: String.Index
    ) -> (argument: String, nextIndex: String.Index)? {
        let openIndex = token.index(start, offsetBy: name.count)
        guard openIndex < token.endIndex, token[openIndex] == "(" else { return nil }

        var index = token.index(after: openIndex)
        var depth = 1
        var quote: Character?
        var argument = ""
        while index < token.endIndex {
            let ch = token[index]
            if let currentQuote = quote {
                argument.append(ch)
                if ch == currentQuote {
                    quote = nil
                }
                index = token.index(after: index)
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                argument.append(ch)
                index = token.index(after: index)
                continue
            }
            if ch == "(" {
                depth += 1
                argument.append(ch)
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    return (argument, token.index(after: index))
                }
                argument.append(ch)
            } else {
                argument.append(ch)
            }
            index = token.index(after: index)
        }
        return nil
    }

    private func normalizePseudoArgument(_ argument: String) -> String {
        argument
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    private func normalizeJQueryPseudoXPath(_ rawXPath: String) -> String {
        var output = ""
        var segment = ""
        var bracketDepth = 0
        var parenDepth = 0
        var quote: Character?

        func flushSegment() {
            guard !segment.isEmpty else { return }
            output += appendJQueryPseudosToXPathStep(segment)
            segment = ""
        }

        for ch in rawXPath {
            if let currentQuote = quote {
                segment.append(ch)
                if ch == currentQuote {
                    quote = nil
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                segment.append(ch)
                continue
            }
            switch ch {
            case "[":
                bracketDepth += 1
                segment.append(ch)
            case "]":
                bracketDepth = max(0, bracketDepth - 1)
                segment.append(ch)
            case "(":
                parenDepth += 1
                segment.append(ch)
            case ")":
                parenDepth = max(0, parenDepth - 1)
                segment.append(ch)
            case "/" where bracketDepth == 0 && parenDepth == 0:
                flushSegment()
                output.append(ch)
            default:
                segment.append(ch)
            }
        }
        flushSegment()
        return output
    }

    private func appendJQueryPseudosToXPathStep(_ step: String) -> String {
        let pseudo = extractJQueryPseudos(from: step)
        guard !pseudo.predicates.isEmpty else { return step }
        let base = pseudo.baseToken.isEmpty ? "*" : pseudo.baseToken
        return base + pseudo.predicates.map { "[\($0)]" }.joined()
    }

    private func relativeXPathForCSSSelector(_ selector: String) -> String {
        cssSelectorConverter.relativeXPath(for: selector)
    }

    private func negatedPredicate(for selector: String) -> String? {
        let segment = xpathSegment(for: selector)
        guard segment != "*" else { return nil }
        let parsed = segmentParts(segment)
        guard !parsed.predicates.isEmpty else {
            return "not(self::\(parsed.tag))"
        }
        let predicate = parsed.predicates.joined(separator: " and ")
        if parsed.tag == "*" {
            return "not(\(predicate))"
        }
        return "not(self::\(parsed.tag) and \(predicate))"
    }

    private func segmentParts(_ segment: String) -> (tag: String, predicates: [String]) {
        guard let open = segment.firstIndex(of: "["),
              segment.hasSuffix("]") else {
            return (segment, [])
        }
        let tag = String(segment[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
        var predicates: [String] = []
        var index = open
        while index < segment.endIndex, segment[index] == "[" {
            let start = segment.index(after: index)
            guard let close = matchingPredicateClose(in: segment, from: index) else { break }
            predicates.append(String(segment[start..<close]))
            index = segment.index(after: close)
        }
        return (tag.isEmpty ? "*" : tag, predicates)
    }

    private func matchingPredicateClose(in text: String, from open: String.Index) -> String.Index? {
        var index = text.index(after: open)
        var depth = 1
        var quote: Character?
        while index < text.endIndex {
            let ch = text[index]
            if let currentQuote = quote {
                if ch == currentQuote {
                    quote = nil
                }
                index = text.index(after: index)
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "[" {
                depth += 1
            } else if ch == "]" {
                depth -= 1
                if depth == 0 {
                    return index
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private func classPredicate(_ className: String) -> String {
        "contains(concat(' ', normalize-space(@class), ' '), \(xpathLiteral(" \(className) ")))"
    }

    private func xpathLiteral(_ value: String) -> String {
        if !value.contains("'") {
            return "'\(value)'"
        }
        if !value.contains("\"") {
            return "\"\(value)\""
        }
        let parts = value.components(separatedBy: "'").map { "'\($0)'" }
        return "concat(\(parts.joined(separator: #", "\"'\", "#)))"
    }

    private func resolvedPutAnnotationValue(
        _ annotation: PutAnnotation,
        fallbackValue: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState? = nil
    ) throws -> String? {
        guard let preset = annotation.presetValue else {
            return fallbackValue
        }

        let rawPreset = preset.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitlyQuoted = annotation.wasExplicitlyQuoted || isExplicitlyQuotedPutValue(rawPreset)
        let trimmed = unquotedPutValue(rawPreset)
        guard !trimmed.isEmpty else {
            return ""
        }
        // Android AnalyzeRule chooses the JSON getter for a bare field name
        // while its isJSON flag is active, then putRule stores that evaluated
        // value. NativeObject follows the same putRule(value) path, and
        // content follows AnalyzeByJSoup's root-element attribute behavior
        // for a bare token. Explicitly quoted simple values retain the
        // existing literal path.
        let evaluatesBareJSONField =
            !explicitlyQuoted
                && ((state?.analyzeRuleIsJSON == true) || (node.analyzeRuleIsJSON == true))
        let evaluatesBareNativeObjectField =
            !explicitlyQuoted
                && ((state?.contentOrigin == .nativeObject) || (node.contentOrigin == .nativeObject))
                && nativeObjectContainsField(
                    trimmed,
                    value: state?.content ?? node.value
                )
        let evaluatesBareHTMLField =
            !explicitlyQuoted
                && !evaluatesBareJSONField
                && !evaluatesBareNativeObjectField
                && isSimpleBarePutField(trimmed)
                && isLikelyMarkupContent(state?.content ?? node.value)
        guard evaluatesBareJSONField
                || evaluatesBareNativeObjectField
                || evaluatesBareHTMLField
                || putPresetLooksLikeRule(trimmed) else {
            return trimmed
        }

        // Android's putRule(value) calls getString(value) without passing the
        // current intermediate result. Re-enter the getter from the owning
        // AnalyzeRule content, while restoring only the outer result after the
        // nested evaluation. Content/baseURL/redirectURL and variable writes
        // intentionally remain shared object state.
        let outerResult = state?.result
        defer {
            if let outerResult {
                state?.setResult(outerResult)
            }
        }

        let evaluationNode = state.map {
            LegadoRuleNode(
                value: $0.content,
                baseURL: $0.baseURL,
                redirectURL: $0.redirectURL
            )
        } ?? node
        let value: String
        let didExpand: Bool
        if evaluatesBareHTMLField {
            value = try evaluateBareHTMLPutField(trimmed, node: evaluationNode)
            didExpand = false
        } else {
            let expanded = try expandInlineJS(
                in: trimmed,
                node: evaluationNode,
                params: params,
                preferHTML: preferHTML,
                state: state
            )
            value = try string(
                rule: expanded.value,
                node: evaluationNode,
                params: params,
                preferHTML: preferHTML,
                unescape: true,
                state: state
            )
            didExpand = expanded.didExpand
        }
        if value.isEmpty, didExpand {
            return trimmed
        }
        return value
    }

    private func isExplicitlyQuotedPutValue(_ value: String) -> Bool {
        guard value.count >= 2,
              let first = value.first,
              let last = value.last else {
            return false
        }
        return (first == "\"" && last == "\"") || (first == "'" && last == "'")
    }

    private func isSimpleBarePutField(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private func nativeObjectContainsField(_ field: String, value: Any) -> Bool {
        if let object = value as? [String: Any] {
            return object[field] != nil
        }
        if let object = value as? NSDictionary {
            return object[field] != nil
        }
        return false
    }

    private func isLikelyMarkupContent(_ value: Any) -> Bool {
        let text = traversalString(for: value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("<") && text.contains(">")
    }

    private func evaluateBareHTMLPutField(
        _ field: String,
        node: LegadoRuleNode
    ) throws -> String {
        let html = traversalString(for: node.value)
        guard !html.isEmpty,
              let document = try? htmlXPathParser.document(
                  html: html,
                  markupMode: node.markupMode,
                  detection: .jsoup
              ) else {
            return ""
        }
        return try htmlXPathParser.rootOutputValues(output: field, in: document)?.first ?? ""
    }

    private func unquotedPutValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              let first = trimmed.first,
              let last = trimmed.last,
              (first == "\"" && last == "\"" || first == "'" && last == "'") else {
            return trimmed
        }
        return String(trimmed.dropFirst().dropLast())
    }

    private func putPresetLooksLikeRule(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return isInlineLegadoRule(value)
            || isJSONRule(value)
            || lowered.hasPrefix("xpath:")
            || lowered.hasPrefix("css:")
            || lowered.hasPrefix("json:")
            || lowered.hasPrefix("@css:")
            || lowered.hasPrefix("@xpath:")
            || lowered.hasPrefix("@json:")
            || lowered.hasPrefix("@js:")
            || value.contains("{{")
            || (value.contains("@get:{") && !lowered.hasPrefix("http://") && !lowered.hasPrefix("https://"))
            || looksLikeCSSOutputRule(value)
    }

    private func looksLikeCSSOutputRule(_ value: String) -> Bool {
        let parts = splitCSSRule(value)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count > 1,
              let output = parts.last,
              isCurrentNodeOutputToken(output) else {
            return false
        }
        return parts.dropLast().contains { !$0.isEmpty }
    }

    private func interleaveRuleResults<T>(_ groups: [[T]]) -> [T] {
        guard let maxCount = groups.map(\.count).max(), maxCount > 0 else {
            return []
        }
        var result: [T] = []
        result.reserveCapacity(groups.reduce(0) { $0 + $1.count })
        for index in 0..<maxCount {
            for group in groups where index < group.count {
                result.append(group[index])
            }
        }
        return result
    }

    /// AnalyzeByJSonPath keeps only non-empty branch results and uses the
    /// first remaining branch as the row count for `%%`. A longer later
    /// branch must not extend the output beyond that first branch's length.
    private func interleaveJSONPathRuleResults<T>(_ groups: [[T]]) -> [T] {
        let nonEmptyGroups = groups.filter { !$0.isEmpty }
        guard let firstGroup = nonEmptyGroups.first, !firstGroup.isEmpty else {
            return []
        }
        var result: [T] = []
        result.reserveCapacity(nonEmptyGroups.reduce(0) { $0 + $1.count })
        for index in firstGroup.indices {
            for group in nonEmptyGroups where index < group.count {
                result.append(group[index])
            }
        }
        return result
    }

    /// AnalyzeByJSoup collects only non-empty branch results before applying
    /// `%%`, then bounds rows by the first collected group.  This differs
    /// from the legacy generic helper, which intentionally interleaves to the
    /// longest group for older non-JSoup callers.
    private func interleaveJSoupRuleResults<T>(_ groups: [[T]]) -> [T] {
        let nonEmptyGroups = groups.filter { !$0.isEmpty }
        guard let firstGroup = nonEmptyGroups.first, !firstGroup.isEmpty else {
            return []
        }
        var result: [T] = []
        result.reserveCapacity(nonEmptyGroups.reduce(0) { $0 + $1.count })
        for index in firstGroup.indices {
            for group in nonEmptyGroups where index < group.count {
                result.append(group[index])
            }
        }
        return result
    }

    /// AnalyzeByXPath follows the same first-non-empty-group bound as the
    /// Android `getElements`/`getStringList` implementations.  Keep this
    /// explicit instead of routing XPath through the generic longest-group
    /// helper, because a longer later branch must not extend `%%` output.
    private func interleaveXPathRuleResults<T>(_ groups: [[T]]) -> [T] {
        let nonEmptyGroups = groups.filter { !$0.isEmpty }
        guard let firstGroup = nonEmptyGroups.first, !firstGroup.isEmpty else {
            return []
        }
        var result: [T] = []
        result.reserveCapacity(nonEmptyGroups.reduce(0) { $0 + $1.count })
        for index in firstGroup.indices {
            for group in nonEmptyGroups where index < group.count {
                result.append(group[index])
            }
        }
        return result
    }

    private func reindexedNodes(_ nodes: [LegadoRuleNode]) -> [LegadoRuleNode] {
        nodes.enumerated().map { offset, node in
            LegadoRuleNode(
                value: node.value,
                baseURL: node.baseURL,
                redirectURL: node.redirectURL,
                index: offset,
                markupMode: node.markupMode,
                analyzeRuleIsJSON: node.analyzeRuleIsJSON,
                xpathNodeIdentity: node.xpathNodeIdentity,
                contentOrigin: node.contentOrigin
            )
        }
    }

    private func combinedMarkupMode(_ nodes: [LegadoRuleNode]) -> LegadoMarkupMode {
        guard let first = nodes.first?.markupMode,
              nodes.dropFirst().allSatisfy({ $0.markupMode == first }) else {
            return .auto
        }
        return first
    }

    private func markupMode(for values: [Any]) -> LegadoMarkupMode {
        let modes = values.compactMap { value -> LegadoMarkupMode? in
            if let node = value as? LegadoRuleNode {
                return node.markupMode
            }
            if let element = value as? HTMLSelectedElement {
                return element.markupMode
            }
            return nil
        }
        guard let first = modes.first,
              modes.dropFirst().allSatisfy({ $0 == first }),
              modes.count == values.count else {
            return .auto
        }
        return first
    }

    private func evaluateNodeRule(
        _ rawRule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        parsingContext: LegadoRuleParsingContext? = nil
    ) throws -> [LegadoRuleNode] {
        let rule = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty else { return [] }
        let context = parsingContext ?? ruleParsingContext(
            for: rule,
            getter: .elements,
            node: node
        )
        // Android's ElementsSingle applies legacy index suffixes to the
        // complete selected Elements collection. Keep this outside the XPath
        // converter so descending ranges retain Android order instead of
        // being forced into XPath's document-order node set.
        if context.backend == .jsoup,
           let indexSelector = LegadoJSoupIndexSelector.parse(rule) {
            let baseRule = indexSelector.baseRule.isEmpty ? "children" : indexSelector.baseRule
            let candidates = try evaluateNodeRule(
                baseRule,
                node: node,
                params: params,
                parsingContext: context
            )
            let sourceHTML = traversalString(for: node.value)
            let malformedInlineNesting = (node.value as? HTMLSelectedElement)?.didDetectMalformedInlineNesting
                ?? ((try? htmlXPathParser.document(
                    html: sourceHTML,
                    markupMode: node.markupMode,
                    detection: .jsoup
                ))?.didDetectMalformedInlineNesting ?? false)
            let compatibleCandidates = androidMalformedDLAnchorCandidates(
                candidates,
                selector: indexSelector,
                sourceHTML: sourceHTML,
                malformedInlineNesting: malformedInlineNesting
            )
            return indexSelector.apply(to: compatibleCandidates)
        }
        if context.backend == .regex,
           rule.hasPrefix(":") && rule.contains("&&") {
            return try evaluateNodeAtom(
                rule,
                rootNode: node,
                params: params,
                parsingContext: context
            )
        }
        let lowered = rule.lowercased()
        if context.backend == .javaScript,
           lowered.hasPrefix("<js>"),
           let closeRange = rule.range(of: "</js>", options: [.caseInsensitive]) {
            let script = String(rule[rule.index(rule.startIndex, offsetBy: 4)..<closeRange.lowerBound])
            let remainder = String(rule[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let output = try evaluateLegadoJS(script: script, result: node.value, params: params)
            if remainder.isEmpty {
                return nodesFromJavaScriptOutput(
                    output,
                    baseURL: node.baseURL,
                    redirectURL: node.redirectURL,
                    markupMode: .auto
                )
            }
            let innerNode = LegadoRuleNode(
                value: output,
                baseURL: node.baseURL,
                redirectURL: node.redirectURL,
                index: node.index,
                markupMode: .auto
            )
            return try evaluateNodeRule(remainder, node: innerNode, params: params, parsingContext: context)
        }
        if context.backend == .javaScript || lowered.hasPrefix("@js:") {
            let script = lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>")
                ? rule
                : "@js:\(rule)"
            let output = try evaluateLegadoJS(script: script, result: node.value, params: params)
            return nodesFromJavaScriptOutput(
                output,
                baseURL: node.baseURL,
                redirectURL: node.redirectURL,
                markupMode: .auto
            )
        }
        if context.backend == .jsonPath {
            let jsonRule = stripRuleModePrefix(rule)
            let object = decodedJSONNodeValue(node.value)
            let values = jsonPathParser.array(at: jsonRule, in: object) ?? []
            return reindexedNodes(values.map {
                LegadoRuleNode(value: $0, baseURL: node.baseURL, redirectURL: node.redirectURL)
            })
        }
        if let nodes = try evaluateLegadoChainedNodeRule(rule, node: node, params: params, parsingContext: context) {
            return nodes
        }
        if context.backend == .regex {
            let regexPattern = regexNodePattern(rule) ?? rule
            let values = regexNodeMatches(pattern: regexPattern, in: traversalString(for: node.value))
            return reindexedNodes(values.map {
                LegadoRuleNode(value: $0, baseURL: node.baseURL, redirectURL: node.redirectURL)
            })
        }
        if context.backend == .regex,
           let regexPattern = implicitRegexNodePattern(rule, node: node) {
            let values = regexNodeMatches(pattern: regexPattern, in: traversalString(for: node.value))
            return reindexedNodes(values.map {
                LegadoRuleNode(value: $0, baseURL: node.baseURL, redirectURL: node.redirectURL)
            })
        }
        let content = traversalString(for: node.value)
        let document: HTMLXPathDocument
        if context.backend == .xpath, let identity = node.xpathNodeIdentity {
            document = identity.document
        } else {
            guard let parsedDocument = try? htmlXPathParser.document(
                html: content,
                markupMode: node.markupMode,
                detection: context.backend == .xpath ? .xpath : .jsoup
            ) else { return [] }
            document = parsedDocument
        }

        let cssSelector = stripRuleModePrefix(rule)
        if context.backend != .xpath,
           let selected = try? htmlXPathParser.elements(forCSSSelector: cssSelector, in: document),
           !selected.isEmpty {
            let identityNodes = (try? htmlXPathParser.nodes(
                for: xpathForElementRule(cssSelector),
                in: document
            )) ?? []
            return reindexedNodes(selected.enumerated().map { index, element in
                LegadoRuleNode(
                    value: element.html,
                    baseURL: node.baseURL,
                    redirectURL: node.redirectURL,
                    markupMode: element.markupMode,
                    xpathNodeIdentity: identityNodes.indices.contains(index)
                        ? HTMLXPathNodeIdentity(document: document, node: identityNodes[index])
                        : nil
                )
            })
        }

        let xpath = context.backend == .xpath
            ? normalizeJQueryPseudoXPath(stripRuleModePrefix(rule))
            : xpathForElementRule(rule)
        let contextNode = context.backend == .xpath
            ? node.xpathNodeIdentity?.node
                ?? (xpath.hasPrefix(".") ? htmlXPathParser.fragmentRootNode(in: document) : nil)
            : nil
        guard let htmlNodes = try? htmlXPathParser.nodes(for: xpath, in: document, node: contextNode),
              !htmlNodes.isEmpty else {
            return []
        }
        let mapped = htmlNodes.compactMap { htmlNode -> LegadoRuleNode? in
            guard let html = try? htmlXPathParser.firstString(for: ".", in: document, node: htmlNode, preferHTML: true),
                  !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return LegadoRuleNode(
                value: html,
                baseURL: node.baseURL,
                redirectURL: node.redirectURL,
                markupMode: document.markupMode,
                xpathNodeIdentity: HTMLXPathNodeIdentity(document: document, node: htmlNode)
            )
        }
        return reindexedNodes(mapped)
    }

    private func nodesFromJavaScriptOutput(
        _ output: Any,
        baseURL: String,
        redirectURL: String,
        markupMode: LegadoMarkupMode = .auto
    ) -> [LegadoRuleNode] {
        if let taggedOutput = output as? LegadoJavaScriptOutput {
            return nodesFromJavaScriptOutput(
                taggedOutput.value,
                baseURL: baseURL,
                redirectURL: redirectURL,
                markupMode: markupMode,
                contentOrigin: taggedOutput.contentOrigin
            )
        }
        if let node = output as? LegadoRuleNode {
            return reindexedNodes([node])
        }
        if let element = output as? HTMLSelectedElement {
            return [LegadoRuleNode(
                value: element.html,
                baseURL: baseURL,
                redirectURL: redirectURL,
                markupMode: element.markupMode
            )]
        }
        if let elementHTML = javaElementBridgeSerializedHTMLValues(output) {
            return reindexedNodes(elementHTML.map {
                LegadoRuleNode(
                    value: $0,
                    baseURL: baseURL,
                    redirectURL: redirectURL,
                    markupMode: markupMode
                )
            })
        }
        let object = decodedJSONNodeValue(output)
        switch object {
        case let array as [Any]:
            return reindexedNodes(array.map { javaScriptOutputNode($0, baseURL: baseURL, redirectURL: redirectURL, fallbackMarkupMode: markupMode) })
        case let array as NSArray:
            return reindexedNodes(array.map { javaScriptOutputNode($0, baseURL: baseURL, redirectURL: redirectURL, fallbackMarkupMode: markupMode) })
        case let dictionary as [String: Any]:
            return reindexedNodes([
                LegadoRuleNode(
                    value: dictionary,
                    baseURL: baseURL,
                    redirectURL: redirectURL,
                    markupMode: markupMode,
                    contentOrigin: .nativeObject
                )
            ])
        case let dictionary as NSDictionary:
            return reindexedNodes([
                LegadoRuleNode(
                    value: dictionary,
                    baseURL: baseURL,
                    redirectURL: redirectURL,
                    markupMode: markupMode,
                    contentOrigin: .nativeObject
                )
            ])
        default:
            let values = stringValue(object)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return reindexedNodes(values.map {
                LegadoRuleNode(value: $0, baseURL: baseURL, redirectURL: redirectURL, markupMode: markupMode)
            })
        }
    }

    private func nodesFromJavaScriptOutput(
        _ output: Any,
        baseURL: String,
        redirectURL: String,
        markupMode: LegadoMarkupMode,
        contentOrigin: LegadoContentOrigin
    ) -> [LegadoRuleNode] {
        if let node = output as? LegadoRuleNode {
            return reindexedNodes([node])
        }
        if let array = output as? [Any] {
            return reindexedNodes(array.map {
                javaScriptOutputNode(
                    $0,
                    baseURL: baseURL,
                    redirectURL: redirectURL,
                    fallbackMarkupMode: markupMode,
                    contentOrigin: contentOrigin
                )
            })
        }
        if let array = output as? NSArray {
            return reindexedNodes(array.map {
                javaScriptOutputNode(
                    $0,
                    baseURL: baseURL,
                    redirectURL: redirectURL,
                    fallbackMarkupMode: markupMode,
                    contentOrigin: contentOrigin
                )
            })
        }
        if let elementHTML = javaElementBridgeSerializedHTMLValues(output) {
            return reindexedNodes(elementHTML.map {
                LegadoRuleNode(
                    value: $0,
                    baseURL: baseURL,
                    redirectURL: redirectURL,
                    markupMode: markupMode,
                    contentOrigin: contentOrigin
                )
            })
        }
        return [javaScriptOutputNode(
            output,
            baseURL: baseURL,
            redirectURL: redirectURL,
            fallbackMarkupMode: markupMode,
            contentOrigin: contentOrigin
        )]
    }

    private func javaScriptOutputNode(
        _ value: Any,
        baseURL: String,
        redirectURL: String,
        fallbackMarkupMode: LegadoMarkupMode,
        contentOrigin: LegadoContentOrigin? = nil
    ) -> LegadoRuleNode {
        if let node = value as? LegadoRuleNode {
            return node
        }
        if let element = value as? HTMLSelectedElement {
            return LegadoRuleNode(
                value: element.html,
                baseURL: baseURL,
                redirectURL: redirectURL,
                markupMode: element.markupMode
            )
        }
        if let elementHTML = javaElementBridgeSerializedHTMLValues(value)?.first {
            return LegadoRuleNode(
                value: elementHTML,
                baseURL: baseURL,
                redirectURL: redirectURL,
                markupMode: fallbackMarkupMode,
                contentOrigin: contentOrigin ?? .normal
            )
        }
        return LegadoRuleNode(
            value: value,
            baseURL: baseURL,
            redirectURL: redirectURL,
            markupMode: fallbackMarkupMode,
            contentOrigin: contentOrigin ?? javaScriptOutputContentOrigin(value)
        )
    }

    /// JavaScriptCore materializes a returned JS wrapper as Foundation
    /// dictionaries. Keep the typed element payload recognizable at this
    /// one SourceRule boundary so a Java Element result remains a node list
    /// instead of becoming one NativeObject node.
    private func javaElementBridgeSerializedHTMLValues(_ value: Any) -> [String]? {
        guard let dictionary = javaElementBridgeDictionary(value) else { return nil }
        if javaElementBridgeBoolean(dictionary["__legadoJavaElementCollection"]) {
            let rawItems = dictionary["__legadoJavaElementItems"] ?? dictionary["items"]
            let items: [Any]
            if let array = rawItems as? [Any] {
                items = array
            } else if let array = rawItems as? NSArray {
                items = array.map { $0 as Any }
            } else {
                items = []
            }
            return items.compactMap(javaElementBridgeSerializedHTML)
        }
        guard javaElementBridgeBoolean(dictionary["__legadoJavaElement"]) else { return nil }
        return javaElementBridgeSerializedHTML(dictionary).map { [$0] }
    }

    private func javaElementBridgeSerializedHTML(_ value: Any) -> String? {
        guard let dictionary = javaElementBridgeDictionary(value),
              javaElementBridgeBoolean(dictionary["__legadoJavaElement"]) else {
            return nil
        }
        let payload = javaElementBridgeDictionary(dictionary["__legadoJavaElementPayload"]) ?? dictionary
        return payload["outerHTML"] as? String
    }

    private func javaElementBridgeDictionary(_ value: Any?) -> [String: Any]? {
        if let dictionary = value as? [String: Any] {
            return dictionary
        }
        if let dictionary = value as? NSDictionary {
            var result: [String: Any] = [:]
            for case let (key as String, item) in dictionary {
                result[key] = item
            }
            return result
        }
        return nil
    }

    private func javaElementBridgeBoolean(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        return false
    }

    private func javaScriptOutputContentOrigin(_ value: Any) -> LegadoContentOrigin {
        switch value {
        case is [String: Any], is NSDictionary:
            return .nativeObject
        default:
            return .normal
        }
    }

    private func evaluateLegadoChainedNodeRule(
        _ rawRule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        parsingContext: LegadoRuleParsingContext? = nil
    ) throws -> [LegadoRuleNode]? {
        guard let parts = legadoAtTraversalParts(rawRule, minimumCount: 2) else {
            return nil
        }
        var currentNodes = [node]
        for part in parts {
            var nextNodes: [LegadoRuleNode] = []
            for currentNode in currentNodes {
                nextNodes.append(contentsOf: try evaluateNodeRule(
                    part,
                    node: currentNode,
                    params: params,
                    parsingContext: parsingContext
                ))
            }
            currentNodes = reindexedNodes(nextNodes)
            if currentNodes.isEmpty {
                break
            }
        }
        return currentNodes
    }

    private func evaluateLegadoChainedStringRule(
        _ rawRule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState? = nil,
        parsingContext: LegadoRuleParsingContext? = nil
    ) throws -> [String]? {
        guard let parts = legadoStringTraversalParts(rawRule) else {
            return nil
        }
        let outputRule = parts.last ?? ""
        var currentNodes = [node]
        for part in parts.dropLast() {
            var nextNodes: [LegadoRuleNode] = []
            for currentNode in currentNodes {
                nextNodes.append(contentsOf: try evaluateNodeRule(
                    part,
                    node: currentNode,
                    params: params,
                    parsingContext: parsingContext
                ))
            }
            currentNodes = reindexedNodes(nextNodes)
            if currentNodes.isEmpty {
                break
            }
        }

        // Android's getResultLast() treats `html` and `all` as collection
        // outputs: Elements.outerHtml() serializes the complete selection
        // into one value. Do not evaluate those tokens once per node, or a
        // multi-match rule such as `class.book@html` changes result shape.
        let outputToken = outputRule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if outputToken == "html" || outputToken == "all" {
            let fragment = currentNodes
                .map { traversalString(for: $0.value) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if let document = try? htmlXPathParser.document(
                html: fragment,
                markupMode: combinedMarkupMode(currentNodes),
                detection: .jsoup
            ),
               let values = try? htmlXPathParser.rootOutputValues(output: outputToken, in: document),
               !values.isEmpty {
                return values
            }
        }

        // Android's default `getResultLast()` attribute branch evaluates the
        // complete selected Elements collection, then drops blank values and
        // de-duplicates the first occurrence.  Legacy traversal used to
        // evaluate each parent node independently, which made duplicate
        // attributes survive the final flattening step.  Re-materialize the
        // collection once for custom attribute output so it follows the same
        // collection-level contract as ordinary CSS selectors.
        let builtInOutputTokens: Set<String> = ["text", "textnodes", "owntext", "html", "all"]
        if !builtInOutputTokens.contains(outputToken), !outputToken.isEmpty {
            let fragment = currentNodes
                .map { traversalString(for: $0.value) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if let document = try? htmlXPathParser.document(
                html: fragment,
                markupMode: combinedMarkupMode(currentNodes),
                detection: .jsoup
            ),
               let values = try? htmlXPathParser.rootOutputValues(output: outputToken, in: document),
               !values.isEmpty {
                return values
            }
        }

        return currentNodes.flatMap { currentNode in
            evaluateHTMLRule(outputRule, node: currentNode, params: params, preferHTML: preferHTML, state: state)
        }
    }

    private func legadoStringTraversalParts(_ rawRule: String) -> [String]? {
        guard let parts = legadoAtTraversalParts(rawRule, minimumCount: 2) else {
            return nil
        }
        // A two-part legacy rule such as `id.root@html` is a traversal to the
        // current element followed by an output token. Ordinary CSS output
        // rules such as `article.book@text` must remain on the selector path,
        // so only opt into the short form when the selector is unambiguously
        // a Legado legacy segment.
        if parts.count >= 3 || isLegacyTraversalSegment(parts[0]) {
            return parts
        }
        return nil
    }

    private func isLegacyTraversalSegment(_ rawSegment: String) -> Bool {
        let segment = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return segment == "children"
            || segment == "child"
            || segment == ">"
            || segment.hasPrefix("class.")
            || segment.hasPrefix("tag.")
            || segment.hasPrefix("id.")
            || segment.hasPrefix("text.")
    }

    private func legadoAtTraversalParts(_ rawRule: String, minimumCount: Int) -> [String]? {
        let trimmed = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        guard !lowered.hasPrefix("@css:"),
              !lowered.hasPrefix("@xpath:"),
              !lowered.hasPrefix("@json:"),
              !lowered.hasPrefix("@js:"),
              !lowered.hasPrefix("<js>") else {
            return nil
        }
        let parts = splitCSSRule(trimmed)
        guard parts.count >= minimumCount else {
            return nil
        }
        return parts
    }

    private func regexNodePattern(_ rule: String) -> String? {
        let trimmed = stripRuleModePrefix(rule)
        guard trimmed.hasPrefix(":") else { return nil }
        let pattern = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        return pattern.isEmpty ? nil : pattern
    }

    private func implicitRegexNodePattern(_ rule: String, node: LegadoRuleNode) -> String? {
        guard node.value is LegadoRegexMatchValue else {
            return nil
        }
        let pattern = stripRuleModePrefix(rule).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty,
              pattern.range(of: #"[\\\[\]\(\)\+\*\?\{\}\|]"#, options: .regularExpression) != nil,
              (try? NSRegularExpression(pattern: pattern)) != nil else {
            return nil
        }
        return pattern
    }

    private func regexNodeMatches(pattern: String, in content: String) -> [LegadoRegexMatchValue] {
        // java.util.regex.Pattern does not enable DOTALL by default. Rules
        // that need cross-line `.` matching must opt in with `(?s)`.
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return []
        }
        let range = NSRange(content.startIndex..<content.endIndex, in: content)
        return regex.matches(in: content, range: range).compactMap { match in
            let fullRange = match.range(at: 0)
            guard fullRange.location != NSNotFound,
                  let range = Range(fullRange, in: content) else {
                return nil
            }
            var captures = [String(content[range])]
            for index in 1..<match.numberOfRanges {
                let captureRange = match.range(at: index)
                guard captureRange.location != NSNotFound,
                      let swiftRange = Range(captureRange, in: content) else {
                    captures.append("")
                    continue
                }
                captures.append(String(content[swiftRange]))
            }
            // Android keeps whitespace-only and zero-width matches. Do not
            // normalize or discard the full capture at this backend layer.
            return LegadoRegexMatchValue(captures: captures)
        }
    }

    private func interpolatedRegexCaptureRule(_ rule: String, node: LegadoRuleNode) -> String? {
        guard let match = node.value as? LegadoRegexMatchValue,
              rule.contains("$") else {
            return nil
        }

        var output = ""
        var index = rule.startIndex
        var didReplace = false
        while index < rule.endIndex {
            let ch = rule[index]
            guard ch == "$" else {
                output.append(ch)
                index = rule.index(after: index)
                continue
            }

            var digitIndex = rule.index(after: index)
            var digits = ""
            while digitIndex < rule.endIndex,
                  digits.count < 2,
                  rule[digitIndex].isNumber {
                digits.append(rule[digitIndex])
                digitIndex = rule.index(after: digitIndex)
            }
            guard !digits.isEmpty, let captureIndex = Int(digits) else {
                output.append(ch)
                index = rule.index(after: index)
                continue
            }
            if match.captures.indices.contains(captureIndex) {
                output += match.captures[captureIndex]
            } else {
                output += "$\(digits)"
            }
            didReplace = true
            index = digitIndex
        }
        return didReplace ? output : nil
    }

    private func traversalString(for value: Any) -> String {
        if let match = value as? LegadoRegexMatchValue {
            return match.fullMatch
        }
        if let array = value as? LegadoJSArrayValue {
            return javaGetterArrayStringValue(array)
        }
        if let element = value as? HTMLSelectedElement {
            return element.html
        }
        if let elements = value as? [HTMLSelectedElement] {
            return elements.map(\.html).joined(separator: "\n")
        }
        return stringValue(value)
    }

    private func isJavaScriptRule(_ rule: String) -> Bool {
        let lowered = rule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("@js:")
            || (lowered.hasPrefix("<js>") && lowered.hasSuffix("</js>"))
            || (lowered.hasPrefix("js\n") && lowered.hasSuffix("\n/js"))
    }

    private func splitRule(_ rule: String, separators: [String]) -> [String] {
        let key = CacheKey(rule: rule, separators: separators.joined(separator: "|"))
        if let cached = splitRuleCache[key] {
            touchSplitRuleCacheKey(key)
            return cached
        }

        let parts = splitRuleSegments(rule, separators: separators, keepEmpty: false)
        let final = parts.isEmpty ? [rule] : parts
        storeSplitRule(final, for: key)
        return final
    }

    private func splitRegexNodeTraversalRule(_ rule: String) -> [String] {
        var result: [String] = []
        var buffer = ""
        var quote: Character?
        var escaped = false
        var bracketDepth = 0
        var parenDepth = 0
        var braceDepth = 0
        var index = rule.startIndex

        while index < rule.endIndex {
            if quote == nil,
               bracketDepth == 0,
               parenDepth == 0,
               braceDepth == 0,
               rule[index...].hasPrefix("&&") {
                let item = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty {
                    result.append(item)
                }
                buffer = ""
                index = rule.index(index, offsetBy: 2)
                continue
            }

            let ch = rule[index]
            if let currentQuote = quote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == currentQuote {
                    quote = nil
                }
            } else if ch == "'" || ch == "\"" || ch == "`" {
                quote = ch
            } else {
                switch ch {
                case "[": bracketDepth += 1
                case "]": bracketDepth = max(0, bracketDepth - 1)
                case "(": parenDepth += 1
                case ")": parenDepth = max(0, parenDepth - 1)
                case "{": braceDepth += 1
                case "}": braceDepth = max(0, braceDepth - 1)
                default: break
                }
            }
            buffer.append(ch)
            index = rule.index(after: index)
        }

        let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            result.append(tail)
        }
        return result
    }

    private func storeSplitRule(_ value: [String], for key: CacheKey) {
        if splitRuleCache[key] == nil,
           splitRuleCache.count >= maxSplitRuleCacheEntries,
           let oldest = splitRuleCacheAccessStamps.min(by: { $0.value < $1.value })?.key {
            splitRuleCache.removeValue(forKey: oldest)
            splitRuleCacheAccessStamps.removeValue(forKey: oldest)
        }
        splitRuleCache[key] = value
        touchSplitRuleCacheKey(key)
    }

    private func touchSplitRuleCacheKey(_ key: CacheKey) {
        splitRuleCacheAccessClock &+= 1
        splitRuleCacheAccessStamps[key] = splitRuleCacheAccessClock
    }

    private func splitCSSRule(_ rule: String) -> [String] {
        if let cached = cssRuleCache[rule] { return cached }
        let result = splitRule(rule, separators: ["@"])
        cacheSet(result, for: rule, in: &cssRuleCache)
        return result
    }

    private func splitReplaceRule(_ rule: String) -> (rule: String, replaceRule: LegadoReplaceRule?) {
        if let cached = replaceRuleCache[rule] { return cached }
        let parts = splitRuleSegments(rule, separators: ["##"], keepEmpty: true)
        guard parts.count > 1 else {
            let result = (rule: rule, replaceRule: nil as LegadoReplaceRule?)
            cacheSet(result, for: rule, in: &replaceRuleCache)
            return result
        }
        let base = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let regex = parts.indices.contains(1) ? parts[1] : ""
        let replacement = parts.indices.contains(2) ? parts[2] : ""
        let replaceFirst = parts.count > 3
        let result = (rule: base, replaceRule: LegadoReplaceRule(pattern: regex, replacement: replacement, replaceFirst: replaceFirst))
        cacheSet(result, for: rule, in: &replaceRuleCache)
        return result
    }

    private func splitRuleSegments(_ rule: String, separators: [String], keepEmpty: Bool) -> [String] {
        guard separators.contains(where: { !$0.isEmpty }) else { return [rule] }
        var result: [String] = []
        var buffer = ""
        var state = LegadoRuleScanState()
        var index = rule.startIndex

        while index < rule.endIndex {
            if state.canSplit,
               let matched = separators.first(where: { !$0.isEmpty && rule[index...].hasPrefix($0) }) {
                let item = keepEmpty ? buffer : buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if keepEmpty || !item.isEmpty {
                    result.append(item)
                }
                buffer = ""
                index = rule.index(index, offsetBy: matched.count)
                state.resetPreviousSignificantCharacter()
                continue
            }

            let ch = rule[index]
            state.consume(ch)
            buffer.append(ch)
            index = rule.index(after: index)
        }

        let tail = keepEmpty ? buffer : buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if keepEmpty || !tail.isEmpty {
            result.append(tail)
        }
        return result
    }

    private struct LegadoRuleScanState {
        private var quote: Character?
        private var escaped = false
        private var inRegexLiteral = false
        private var regexCharClassDepth = 0
        private var bracketDepth = 0
        private var parenDepth = 0
        private var braceDepth = 0
        private var previousSignificantCharacter: Character?

        var canSplit: Bool {
            quote == nil
                && !inRegexLiteral
                && bracketDepth == 0
                && parenDepth == 0
                && braceDepth == 0
        }

        mutating func resetPreviousSignificantCharacter() {
            previousSignificantCharacter = nil
        }

        mutating func consume(_ ch: Character) {
            if let currentQuote = quote {
                consumeQuoted(ch, quote: currentQuote)
                return
            }
            if inRegexLiteral {
                consumeRegexLiteral(ch)
                return
            }

            if ch == "'" || ch == "\"" || ch == "`" {
                quote = ch
                previousSignificantCharacter = ch
                return
            }
            if ch == "/", canStartRegexLiteral(after: previousSignificantCharacter) {
                inRegexLiteral = true
                escaped = false
                regexCharClassDepth = 0
                previousSignificantCharacter = ch
                return
            }

            switch ch {
            case "[": bracketDepth += 1
            case "]": bracketDepth = max(0, bracketDepth - 1)
            case "(": parenDepth += 1
            case ")": parenDepth = max(0, parenDepth - 1)
            case "{": braceDepth += 1
            case "}": braceDepth = max(0, braceDepth - 1)
            default: break
            }
            if !ch.isWhitespace {
                previousSignificantCharacter = ch
            }
        }

        private mutating func consumeQuoted(_ ch: Character, quote currentQuote: Character) {
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == currentQuote {
                quote = nil
                escaped = false
            }
            if !ch.isWhitespace {
                previousSignificantCharacter = ch
            }
        }

        private mutating func consumeRegexLiteral(_ ch: Character) {
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "[" {
                regexCharClassDepth += 1
            } else if ch == "]" {
                regexCharClassDepth = max(0, regexCharClassDepth - 1)
            } else if ch == "/", regexCharClassDepth == 0 {
                inRegexLiteral = false
            }
            if !ch.isWhitespace {
                previousSignificantCharacter = ch
            }
        }

        private func canStartRegexLiteral(after previous: Character?) -> Bool {
            guard let previous else { return true }
            return "([{=,:;!&|?+-*%^~<>".contains(previous)
        }
    }

    private func applyReplaceRule(_ input: String, replaceRule: LegadoReplaceRule?) -> String {
        guard let replaceRule, !replaceRule.pattern.isEmpty else {
            return input
        }
        let regex: NSRegularExpression
        if let cached = regexCache[replaceRule.pattern] {
            regex = cached
        } else if let compiled = try? NSRegularExpression(pattern: replaceRule.pattern) {
            cacheSet(compiled, for: replaceRule.pattern, in: &regexCache)
            regex = compiled
        } else {
            if replaceRule.replaceFirst {
                // Android returns the replacement text directly when the
                // replace-first pattern cannot be compiled.
                return replaceRule.replacement
            }
            return input.replacingOccurrences(of: replaceRule.pattern, with: replaceRule.replacement)
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        guard let firstMatch = regex.firstMatch(in: input, range: range) else {
            return replaceRule.replaceFirst ? "" : input
        }
        if replaceRule.replaceFirst {
            guard let matchRange = Range(firstMatch.range, in: input) else {
                return ""
            }
            let matched = String(input[matchRange])
            let matchedRange = NSRange(matched.startIndex..<matched.endIndex, in: matched)
            let replacement = regex.replacementString(
                for: regex.firstMatch(in: matched, range: matchedRange) ?? firstMatch,
                in: matched,
                offset: 0,
                template: replaceRule.replacement
            )
            return replacement
        }
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: replaceRule.replacement)
    }

    private func expandInlineJS(
        in rule: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        preferHTML: Bool,
        state: LegadoRuleEvaluationState? = nil
    ) throws -> (value: String, didExpand: Bool) {
        var output = rule
        let matches = inlineTemplateMatches(in: output)
        var didExpand = false
        for match in matches.reversed() {
            let script = match.body
            let replacement: String
            if isInlineLegadoRule(script) {
                let value = try string(rule: script, node: node, params: params, preferHTML: preferHTML, state: state)
                if !value.isEmpty {
                    replacement = value
                } else if let key = simpleJSONPathContextKey(script),
                          let contextValue = bookContextValue(for: key, params: params) {
                    replacement = contextValue
                } else {
                    replacement = value
                }
            } else {
                let value = try evaluateLegadoJS(script: script, result: node.value, params: params, state: state)
                replacement = stringValue(value)
            }
            output.replaceSubrange(match.range, with: replacement)
            didExpand = true
        }
        return (output, didExpand)
    }

    private func inlineTemplateMatches(in text: String) -> [(range: Range<String.Index>, body: String)] {
        var matches: [(range: Range<String.Index>, body: String)] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let open = text.range(of: "{{", range: searchStart..<text.endIndex) {
            var index = open.upperBound
            var braceDepth = 0
            var quote: Character?
            var escaped = false
            var didClose = false

            while index < text.endIndex {
                let ch = text[index]
                if let currentQuote = quote {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == currentQuote {
                        quote = nil
                    }
                    index = text.index(after: index)
                    continue
                }

                if ch == "\"" || ch == "'" || ch == "`" {
                    quote = ch
                    index = text.index(after: index)
                    continue
                }
                if ch == "{" {
                    braceDepth += 1
                    index = text.index(after: index)
                    continue
                }
                if ch == "}" {
                    if braceDepth > 0 {
                        braceDepth -= 1
                        index = text.index(after: index)
                        continue
                    }
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "}" {
                        let closeEnd = text.index(after: next)
                        let body = String(text[open.upperBound..<index])
                        matches.append((open.lowerBound..<closeEnd, body))
                        searchStart = closeEnd
                        didClose = true
                        break
                    }
                }
                index = text.index(after: index)
            }

            if !didClose {
                break
            }
        }
        return matches
    }

    private func isInlineLegadoRule(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("@")
            || trimmed.hasPrefix("$.")
            || trimmed.hasPrefix("$[")
            || (trimmed.hasPrefix("//") && !looksLikeProtocolRelativeURL(trimmed))
    }

    private func simpleJSONPathContextKey(_ expression: String) -> String? {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("$.") {
            let body = String(trimmed.dropFirst(2))
            return body.split(whereSeparator: { $0 == "." || $0 == "[" }).first.map(String.init)
        }
        if trimmed.hasPrefix("$[") {
            let pattern = #"^\$\[['"]([^'"]+)['"]\]"#
            guard let range = trimmed.range(of: pattern, options: .regularExpression) else {
                return nil
            }
            let matched = String(trimmed[range])
            return matched
                .replacingOccurrences(of: #"^\$\[['"]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"['"]\]$"#, with: "", options: .regularExpression)
        }
        return nil
    }

    private func bookContextValue(for key: String, params: LegadoRuntimeParams) -> String? {
        var candidates = [key]
        if let alias = contextAlias(for: key), !candidates.contains(alias) {
            candidates.append(alias)
        }
        let lowered = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["id", "bookid", "book_id", "novelid", "novel_id", "articleid", "article_id", "aid", "bid"].contains(lowered) {
            candidates.append(contentsOf: [
                "book_id", "bookId", "bookID", "bookid",
                "novel_id", "novelId", "novelID",
                "article_id", "articleId", "articleID",
                "id", "aid", "bid"
            ])
        }
        for candidate in candidates {
            if let value = params.book[candidate]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func contextAlias(for key: String) -> String? {
        switch key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bookid", "book_id", "novelid", "novel_id":
            return "bookId"
        case "chapterid", "chapter_id":
            return "chapterId"
        default:
            return nil
        }
    }

    private func looksLikeProtocolRelativeURL(_ value: String) -> Bool {
        guard value.hasPrefix("//") else { return false }
        let remainder = value.dropFirst(2)
        guard let first = remainder.first,
              first.isLetter || first.isNumber || first == "[" else {
            return false
        }
        guard let components = URLComponents(string: "https:\(value)"),
              let host = components.host,
              !host.isEmpty else {
            return false
        }
        return host == "localhost"
            || host.contains(".")
            || components.port != nil
            || (host.hasPrefix("[") && host.hasSuffix("]"))
    }

    private func isLiteralURLValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        return lowered.hasPrefix("http://")
            || lowered.hasPrefix("https://")
            || looksLikeProtocolRelativeURL(trimmed)
    }

    private func legadoBootstrap(
        params: [String: Any],
        executionContext: LegadoJavaExecutionContext,
        isolateSourceBinding: Bool
    ) -> String {
        """
        (function(__legadoBindings, __legadoPublicGlobal) {
          var __legadoPublicNames = [
            "key", "page", "index", "baseUrl", "book", "chapter", "chapters", "filters", "title",
            "content", "src", "rssArticle", "nextChapterUrl", "speakText", "speakSpeed", "voice", "source", "requestInfo",
            "responseUrl", "responseURL", "redirectUrl", "redirectURL", "queryInfo", "cookie", "cache",
            "java", "__legadoContentWasSet", "__legadoInitialResult",
            "__normalizeAndroidLegacyJSLib", "__promoteAndroidLegacyJSLibLexicals"
          ];
          for (var __legadoNameIndex = 0; __legadoNameIndex < __legadoPublicNames.length; __legadoNameIndex++) {
            (function(__legadoName) {
              // Android shared-library functions do not lexically inherit
              // the current source binding. Direct rules and implicit `this`
              // calls see the per-evaluation object instead. Other bindings
              // retain their existing behavior; no package/scope emulation.
              if (\(isolateSourceBinding ? "true" : "false") && __legadoName === "source") return;
              var __legadoExistingDescriptor = Object.getOwnPropertyDescriptor(__legadoPublicGlobal, __legadoName);
              if (__legadoExistingDescriptor && __legadoExistingDescriptor.configurable === false) {
                // JSRuntime's base bootstrap declares `java` and `cache` as
                // writable global vars.  They cannot be replaced by an
                // accessor, but assigning the private closure's value keeps
                // their existing observable surface intact.
                if (typeof __legadoExistingDescriptor.set === "function") {
                  __legadoExistingDescriptor.set.call(__legadoPublicGlobal, __legadoBindings[__legadoName]);
                } else if (__legadoExistingDescriptor.writable === true) {
                  __legadoPublicGlobal[__legadoName] = __legadoBindings[__legadoName];
                }
                return;
              }
              try { delete __legadoPublicGlobal[__legadoName]; } catch (_) {}
              Object.defineProperty(__legadoPublicGlobal, __legadoName, {
                configurable: true,
                enumerable: true,
                get: function() { return __legadoBindings[__legadoName]; },
                set: function(value) { __legadoBindings[__legadoName] = value; }
              });
            })(__legadoPublicNames[__legadoNameIndex]);
          }
          try { delete __legadoPublicGlobal.params; } catch (_) {}
          \(isolateSourceBinding ? "return Object.setPrototypeOf(__legadoBindings, __legadoPublicGlobal);" : "")
        })(
        (function(__legadoRuntimeParams, __legadoPublicGlobal) {
        var __legadoJavaExecutionContext = "\(executionContext.rawValue)";
        // 每次求值重新置位：只有这次创建过 jsoup Elements，JSRuntime 才请 __legadoExportForSwift 还原结果。
        Object.defineProperty(__legadoPublicGlobal, "__legadoJsoupElementsCreated", {
          value: false, writable: true, configurable: true, enumerable: false
        });
        var key = __legadoRuntimeParams.key || __legadoRuntimeParams.keyWord || "";
        var page = __legadoRuntimeParams.page || __legadoRuntimeParams.pageIndex || 1;
        var index = __legadoRuntimeParams.index || 0;
        var baseUrl = __legadoRuntimeParams.baseUrl || "";
        var book = __legadoRuntimeParams.book || {};
        var __legadoBook = book;
        var chapter = __legadoRuntimeParams.chapter || {};
        var __legadoChapter = chapter;
        var chapters = __legadoRuntimeParams.chapters || (__legadoRuntimeParams.extras && __legadoRuntimeParams.extras.chapters) || [];
        var filters = __legadoRuntimeParams.filters || {};
        var title = __legadoRuntimeParams.title || __legadoChapter.title || __legadoBook.title || __legadoBook.bookName || __legadoBook.name || "";
        var content = __legadoRuntimeParams.content !== undefined && __legadoRuntimeParams.content !== null ? __legadoRuntimeParams.content : (__legadoRuntimeParams.src || result);
        var src = __legadoRuntimeParams.src !== undefined && __legadoRuntimeParams.src !== null ? __legadoRuntimeParams.src : content;
        var __legadoContentWasSet = false;
        var rssArticle = __legadoRuntimeParams.rssArticle || __legadoRuntimeParams.article || {};
        var nextChapterUrl = __legadoRuntimeParams.nextChapterUrl || __legadoRuntimeParams.nextChapterURL || __legadoChapter.nextChapterUrl || __legadoChapter.nextChapterURL || "";
        var speakText = (__legadoRuntimeParams.speakText !== undefined && __legadoRuntimeParams.speakText !== null)
          ? String(__legadoRuntimeParams.speakText)
          : "";
        var speakSpeed = (__legadoRuntimeParams.speakSpeed !== undefined && __legadoRuntimeParams.speakSpeed !== null && isFinite(Number(__legadoRuntimeParams.speakSpeed)))
          ? Number(__legadoRuntimeParams.speakSpeed)
          : 10;
        var voice = (__legadoRuntimeParams.voice !== undefined && __legadoRuntimeParams.voice !== null)
          ? String(__legadoRuntimeParams.voice)
          : "";
        if (Array.prototype.toArray === undefined) {
          Object.defineProperty(Array.prototype, "toArray", {
            value: function() { return this.slice(); },
            enumerable: false,
            configurable: true,
            writable: true
          });
        }
        var source = config || {};
        if (__legadoRuntimeParams.runtimeSourceFields && typeof __legadoRuntimeParams.runtimeSourceFields === "object") {
          for (var __sourceFieldKey in __legadoRuntimeParams.runtimeSourceFields) {
            if (Object.prototype.hasOwnProperty.call(__legadoRuntimeParams.runtimeSourceFields, __sourceFieldKey)) {
              source[__sourceFieldKey] = __legadoRuntimeParams.runtimeSourceFields[__sourceFieldKey];
            }
          }
        }
        var requestInfo = String(__legadoRuntimeParams.requestInfo || __legadoRuntimeParams.responseUrl || __legadoRuntimeParams.responseURL || baseUrl || "");
        var responseUrl = String(__legadoRuntimeParams.responseUrl || __legadoRuntimeParams.responseURL || requestInfo || baseUrl || "");
        var responseURL = responseUrl;
        var redirectUrl = String(__legadoRuntimeParams.redirectUrl || __legadoRuntimeParams.redirectURL || responseUrl || baseUrl || "");
        var redirectURL = redirectUrl;
        __legadoRuntimeParams.requestInfo = requestInfo;
        __legadoRuntimeParams.responseUrl = responseUrl;
        __legadoRuntimeParams.responseURL = responseUrl;
        if (!__legadoRuntimeParams.queryInfo || typeof __legadoRuntimeParams.queryInfo !== "object") __legadoRuntimeParams.queryInfo = {};
        __legadoRuntimeParams.queryInfo.url = String(__legadoRuntimeParams.queryInfo.url || requestInfo || responseUrl || baseUrl || "");
        __legadoRuntimeParams.queryInfo.requestInfo = String(__legadoRuntimeParams.queryInfo.requestInfo || requestInfo || __legadoRuntimeParams.queryInfo.url || "");
        __legadoRuntimeParams.queryInfo.detailUrl = String(__legadoRuntimeParams.queryInfo.detailUrl || __legadoBook.detailUrl || __legadoBook.bookUrl || __legadoBook.url || __legadoRuntimeParams.queryInfo.url || "");
        var queryInfo = __legadoRuntimeParams.queryInfo;
        function __normalizeAndroidLegacyJSLib(script) {
          var text = String(script || "");
          var names = {};
          text.replace(/\\bfunction\\s+[A-Za-z_$][A-Za-z0-9_$]*\\s*\\(([^)]*)\\)\\s*\\{/g, function(_, rawParameters) {
            String(rawParameters || "").split(",").forEach(function(parameter) {
              var name = String(parameter || "").trim().replace(/^\\.\\.\\./, "");
              var equals = name.indexOf("=");
              if (equals >= 0) name = name.slice(0, equals).trim();
              if (/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(name)) names[name] = true;
            });
            return _;
          });
          Object.keys(names).forEach(function(name) {
            var escaped = name.replace(/[.*+?^${}()|[\\]\\\\]/g, "\\\\$&");
            text = text.replace(new RegExp("\\\\b(?:let|const)\\\\s+" + escaped + "\\\\b", "g"), "var " + name);
          });
          return text;
        }
        // JavaScriptCore does not retain top-level lexical declarations made
        // by an indirect eval for the next evaluation, while Android's
        // SharedJsScope does.  Promote only declarations in the jsLib's
        // top-level lexical scope; declarations inside functions/blocks keep
        // their original lexical behavior.  This is intentionally a small
        // compatibility boundary, not a JavaScript parser.
        function __promoteAndroidLegacyJSLibLexicals(script) {
          var text = String(script || "");
          var output = "";
          var quote = "";
          var escaped = false;
          var lineComment = false;
          var blockComment = false;
          var regexLiteral = false;
          var regexCharacterClass = false;
          var curlyDepth = 0;
          var parenDepth = 0;
          var bracketDepth = 0;
          for (var i = 0; i < text.length; i++) {
            var character = text.charAt(i);
            var next = i + 1 < text.length ? text.charAt(i + 1) : "";
            if (lineComment) {
              output += character;
              if (character === String.fromCharCode(10) || character === String.fromCharCode(13)) lineComment = false;
              continue;
            }
            if (blockComment) {
              output += character;
              if (character === "*" && next === "/") {
                output += next;
                i++;
                blockComment = false;
              }
              continue;
            }
            if (quote) {
              output += character;
              if (escaped) {
                escaped = false;
              } else if (character === String.fromCharCode(92)) {
                escaped = true;
              } else if (character === quote) {
                quote = "";
              }
              continue;
            }
            if (regexLiteral) {
              output += character;
              if (escaped) {
                escaped = false;
              } else if (character === String.fromCharCode(92)) {
                escaped = true;
              } else if (character === "[" && !regexCharacterClass) {
                regexCharacterClass = true;
              } else if (character === "]" && regexCharacterClass) {
                regexCharacterClass = false;
              } else if (character === "/" && !regexCharacterClass) {
                regexLiteral = false;
              }
              continue;
            }
            if (character === "/" && next === "/") {
              output += character + next;
              i++;
              lineComment = true;
              continue;
            }
            if (character === "/" && next === "*") {
              output += character + next;
              i++;
              blockComment = true;
              continue;
            }
            if (character === "/") {
              var trimmedOutput = output.trim();
              var previous = trimmedOutput.slice(-1);
              var canStartRegex = previous === ""
                || "({[=,:;!?&|+-*%^~<>".indexOf(previous) >= 0;
              if (!canStartRegex) {
                var regexKeywords = ["return", "case", "throw", "else", "do", "typeof", "void", "delete", "in", "of", "yield", "await"];
                for (var keywordIndex = 0; keywordIndex < regexKeywords.length; keywordIndex++) {
                  var keyword = regexKeywords[keywordIndex];
                  var keywordStart = trimmedOutput.length - keyword.length;
                  var keywordPrefix = keywordStart > 0 ? trimmedOutput.charAt(keywordStart - 1) : "";
                  if (keywordStart >= 0
                      && trimmedOutput.slice(keywordStart) === keyword
                      && (keywordPrefix === "" || !/[A-Za-z0-9_$]/.test(keywordPrefix))) {
                    canStartRegex = true;
                    break;
                  }
                }
              }
              if (canStartRegex) {
                output += character;
                regexLiteral = true;
                regexCharacterClass = false;
                escaped = false;
                continue;
              }
            }
            if (character === String.fromCharCode(39) || character === String.fromCharCode(34) || character === String.fromCharCode(96)) {
              output += character;
              quote = character;
              escaped = false;
              continue;
            }
            if (curlyDepth === 0 && parenDepth === 0 && bracketDepth === 0
                && (character === "l" || character === "c")
                && (i === 0 || !/[A-Za-z0-9_$.]/.test(text.charAt(i - 1)))) {
              var word = text.substr(i, 5);
              var wordLength = word === "const" ? 5 : 3;
              if (word === "const" || text.substr(i, 3) === "let") {
                var wordEnd = i + wordLength;
                if (wordEnd >= text.length || !/[A-Za-z0-9_$]/.test(text.charAt(wordEnd))) {
                  output += "var";
                  i = wordEnd - 1;
                  continue;
                }
              }
            }
            output += character;
            if (character === "{") curlyDepth++;
            else if (character === "}" && curlyDepth > 0) curlyDepth--;
            else if (character === "(") parenDepth++;
            else if (character === ")" && parenDepth > 0) parenDepth--;
            else if (character === "[") bracketDepth++;
            else if (character === "]" && bracketDepth > 0) bracketDepth--;
          }
          return output;
        }
        var __legadoGlobal = (function() { return this; })();
        function __attachLegadoCallableStringMethods(fn, text) {
          var stringMethods = [
            "replace", "replaceAll", "match", "matchAll", "search", "split",
            "slice", "substring", "substr", "indexOf", "lastIndexOf", "includes",
            "startsWith", "endsWith", "trim", "trimStart", "trimEnd",
            "toLowerCase", "toUpperCase", "charAt", "charCodeAt", "codePointAt",
            "concat", "padStart", "padEnd", "repeat", "normalize", "localeCompare"
          ];
          for (var i = 0; i < stringMethods.length; i++) {
            (function(methodName) {
              var protoFn = String.prototype[methodName];
              if (typeof protoFn !== "function") return;
              Object.defineProperty(fn, methodName, {
                value: function() { return protoFn.apply(text, arguments); },
                enumerable: false,
                configurable: true,
                writable: true
              });
            })(stringMethods[i]);
          }
          Object.defineProperty(fn, "getBytes", {
            value: function(charset) { return _nativeStrToBytes(text, charset || "UTF-8"); },
            enumerable: false,
            configurable: true,
            writable: true
          });
          try {
            Object.defineProperty(fn, "length", {
              value: text.length,
              enumerable: false,
              configurable: true
            });
          } catch (_) {}
          return fn;
        }
        function __legadoCallableString(value) {
          var text = String(value === undefined || value === null ? "" : value);
          var fn = function() { return text; };
          fn.toString = function() { return text; };
          fn.valueOf = function() { return text; };
          return __attachLegadoCallableStringMethods(fn, text);
        }
        function __legadoCallableNullableString(value) {
          var isNull = value === null;
          var text = isNull ? "" : String(value === undefined ? "" : value);
          var fn = function() { return isNull ? null : text; };
          fn.toString = function() { return text; };
          fn.valueOf = function() { return isNull ? null : text; };
          return __attachLegadoCallableStringMethods(fn, text);
        }
        function __legadoCallableNumber(value) {
          var number = Number(value || 0);
          var fn = function() { return number; };
          fn.toString = function() { return String(number); };
          fn.valueOf = function() { return number; };
          return fn;
        }
        function __legadoRawResponseObject(bodyText, urlText) {
          bodyText = String(bodyText === undefined || bodyText === null ? "" : bodyText);
          urlText = String(urlText === undefined || urlText === null ? "" : urlText);
          var request = {
            url: function() { return urlText; },
            toString: function() { return urlText; },
            valueOf: function() { return urlText; }
          };
          return {
            request: function() { return request; },
            toString: function() { return bodyText; },
            valueOf: function() { return bodyText; }
          };
        }
        function __normalizeLegadoRawResponse(raw, bodyText, urlText) {
          if (!raw || typeof raw !== "object") return __legadoRawResponseObject(bodyText, urlText);
          var nativeRequest = typeof raw.request === "function" ? raw.request : null;
          raw.request = function() {
            var fallbackRequest = __legadoRawResponseObject(bodyText, urlText).request();
            var request = null;
            if (nativeRequest) {
              try { request = nativeRequest.call(raw); } catch (_) { request = null; }
            }
            if (!request || typeof request !== "object") return fallbackRequest;
            var nativeURL = typeof request.url === "function" ? request.url : null;
            var staticURL = request.urlText !== undefined && request.urlText !== null
              ? request.urlText
              : (typeof request.url === "string" ? request.url : "");
            request.url = function() {
              if (nativeURL) {
                try {
                  var value = nativeURL.call(request);
                  if (value !== undefined && value !== null && String(value) !== "") return value;
                } catch (_) {}
              }
              if (staticURL !== undefined && staticURL !== null && String(staticURL) !== "") return staticURL;
              return urlText;
            };
            request.urlText = staticURL !== undefined && staticURL !== null && String(staticURL) !== "" ? staticURL : urlText;
            request.toString = function() { return String(request.url()); };
            request.valueOf = function() { return String(request.url()); };
            return request;
          };
          raw.toString = function() { return String(bodyText || ""); };
          raw.valueOf = function() { return String(bodyText || ""); };
          return raw;
        }
        function __legadoResponsePlainObject(value) {
          if (!value || typeof value !== "object" || !value.__legadoResponse) return value;
          var bodyText = value.bodyText !== undefined && value.bodyText !== null
            ? String(value.bodyText)
            : (typeof value.body === "function" ? String(value.body()) : String(value.body || ""));
          var urlText = value.urlText !== undefined && value.urlText !== null
            ? String(value.urlText)
            : (typeof value.url === "function" ? String(value.url()) : String(value.url || ""));
          return {
            body: bodyText,
            bodyText: bodyText,
            rawText: bodyText,
            rawBody: bodyText,
            raw: function() { return __legadoRawResponseObject(bodyText, urlText); },
            text: bodyText,
            url: urlText,
            urlText: urlText,
            statusCode: value.statusCode,
            statusMessage: value.statusMessage,
            headers: value.__headers || value.headersMap || {}
          };
        }
        function __wrapLegadoResponse(value, fallbackURL) {
          if (!value || typeof value !== "object" || !value.__legadoResponse) return value;
          var nativeRaw = typeof value.raw === "function" ? value.raw : null;
          var bodyValue = value.bodyText !== undefined
            ? value.bodyText
            : (value.body !== undefined ? value.body : value.text);
          var bodyText = bodyValue === null
            ? null
            : String(bodyValue === undefined ? "" : bodyValue);
          var urlText = value.urlText !== undefined && value.urlText !== null ? String(value.urlText) : String(value.url || "");
          if (!urlText && fallbackURL !== undefined && fallbackURL !== null) {
            urlText = __legadoRequestURLText(fallbackURL);
          }
          var statusCodeNumber = Number(typeof value.statusCode === "function" ? value.statusCode() : (value.statusCode || 0));
          if (!isFinite(statusCodeNumber)) statusCodeNumber = 0;
          value.bodyText = bodyText;
          value.text = bodyText;
          value.urlText = urlText;
          value.body = __legadoCallableNullableString(bodyText);
          value.url = __legadoCallableString(urlText);
          value.raw = function() {
            if (nativeRaw) {
              try {
                return __normalizeLegadoRawResponse(nativeRaw.call(value), bodyText, urlText);
              } catch (_) {}
            }
            return __legadoRawResponseObject(bodyText, urlText);
          };
          value.rawText = __legadoCallableString(bodyText);
          value.rawBody = __legadoCallableString(bodyText);
          value.statusCode = __legadoCallableNumber(statusCodeNumber);
          value.code = __legadoCallableNumber(statusCodeNumber);
          var callTimeNumber = Number(
            typeof value.callTime === "function" ? value.callTime() :
            (value.callTimeNumber !== undefined ? value.callTimeNumber : (value.callTime || 0))
          );
          if (!isFinite(callTimeNumber)) callTimeNumber = 0;
          value.callTime = __legadoCallableNumber(callTimeNumber);
          value.putCallTime = function(t) {
            callTimeNumber = Number(t || 0);
            value.callTime = __legadoCallableNumber(callTimeNumber);
          };
          var statusMessageText = value.statusMessage !== undefined && value.statusMessage !== null
            ? String(typeof value.statusMessage === "function" ? value.statusMessage() : value.statusMessage)
            : "OK";
          value.statusMessage = __legadoCallableString(statusMessageText);
          value.message = __legadoCallableString(statusMessageText);
          value.toString = function() {
            return "Response{protocol=http/1.1, code=" + String(statusCodeNumber) +
              ", message=" + statusMessageText + ", url=" + urlText + "}";
          };
          value.valueOf = value.toString;
          if (typeof value.errorBody !== "function") {
            value.errorBody = function() { return null; };
          }
          value.isSuccessful = function() {
            var code = Number(statusCodeNumber || 0);
            return code >= 200 && code < 300;
          };
          value.header = function(name) {
            var target = String(name || "").toLowerCase();
            var headers = value.__headers || value.headersMap || {};
            for (var key in headers) {
              if (String(key).toLowerCase() === target) return String(headers[key]);
            }
            return "";
          };
          value.headers = function(name) {
            if (arguments.length > 0) return value.header(name);
            return __wrapJavaMap(value.__headers || value.headersMap || {}, null);
          };
          if (typeof value.cookies !== "function") {
            value.cookies = function() {
              var output = {};
              var headers = value.__headers || value.headersMap || {};
              for (var headerKey in headers) {
                if (String(headerKey).toLowerCase() !== "set-cookie") continue;
                var raw = String(headers[headerKey] || "");
                var pairs = raw.match(/(?:^|,\\s*)([A-Za-z0-9_\\-]+)=([^;\\s,]+)/g) || [];
                for (var pairIndex = 0; pairIndex < pairs.length; pairIndex++) {
                  var pair = pairs[pairIndex].replace(/^,\\s*/, "");
                  var separator = pair.indexOf("=");
                  if (separator <= 0) continue;
                  output[pair.slice(0, separator).trim()] = pair.slice(separator + 1).trim();
                }
              }
              var cookieMap = __wrapJavaMap(output);
              // Jsoup's response cookies are a Java Map. Its string form is used by source rules.
              Object.defineProperty(cookieMap, "toString", {
                configurable: true,
                value: function() {
                  return "{" + Object.keys(output).map(function(key) {
                    return key + "=" + String(output[key]);
                  }).join(", ") + "}";
                }
              });
              return cookieMap;
            };
          }
          return value;
        }
        result = __wrapLegadoResponse(result);
        // Android parity: at element scope `result` is a live Jsoup Element
        // (with .select() etc.), while at page scope it stays a plain string.
        // Bridge the gap with a String object carrying element methods, so
        // both `result.match(...)` (string) and `result.select(...)` (element)
        // work. Full documents are left alone (Android page scope is String).
        // Non-enumerable methods keep JSON.stringify/toString behavior intact,
        // and the native converter unwraps String instances back to primitives.
        if (typeof result === "string" && __looksLikeElementFragment(result)) result = __hybridJsoupString(result);
        function __looksLikeElementFragment(value) {
          var text = String(value === undefined || value === null ? "" : value).replace(/^\\s+/, "");
          if (!text || text.charAt(0) !== "<") return false;
          if (/^<(!DOCTYPE|html|head|body)\\b/i.test(text)) return false;
          return true;
        }
        function __hybridJsoupString(html) {
          var text = String(html === undefined || html === null ? "" : html);
          var obj = new String(text);
          var owner = { html: text };
          function def(name, fn) {
            Object.defineProperty(obj, name, { value: fn, writable: true, configurable: true, enumerable: false });
          }
          function element() { return __jsoupElement(text, owner); }
          def("select", function(selector) { return element().select(selector); });
          def("selectFirst", function(selector) { return element().selectFirst(selector); });
          def("attr", function(name) { return element().attr(name); });
          def("hasClass", function(className) { return element().hasClass(className); });
          def("id", function() { return element().id(); });
          def("text", function() { return element().text(); });
          def("ownText", function() { return element().ownText(); });
          def("html", function() { return element().html(); });
          def("outerHtml", function() { return element().outerHtml(); });
          def("attributes", function() { return element().attributes(); });
          def("parents", function() { return element().parents(); });
          return obj;
        }
        var __legadoInitialResult = result;
        var __sourceKey = String(source.bookSourceUrl || source.sourceUrl || baseUrl || "");
        var __sourceHeaders = {};
        try {
          if (typeof source.header === "string" && source.header.trim()) {
            __sourceHeaders = JSON.parse(source.header);
          } else if (source.header && typeof source.header === "object") {
            __sourceHeaders = source.header;
          }
        } catch (_) {
          __sourceHeaders = {};
        }
        if (source.enabledCookieJar === true || source.enabledCookieJar === "true" || source.enabledCookieJar === 1 || source.enabledCookieJar === "1") {
          __sourceHeaders.CookieJar = "1";
        }
        function __jsonString(value) {
          if (value === undefined || value === null) return "";
          if (typeof value === "string") return value;
          if (typeof value === "object") {
            try { return JSON.stringify(value); } catch (_) { return String(value); }
          }
          return String(value);
        }
        function __headersFromAny(headers) {
          if (headers === undefined || headers === null) return {};
          if (typeof headers === "string") {
            var text = headers.trim();
            if (!text) return {};
            try {
              var parsed = JSON.parse(text);
              return __headersFromAny(parsed);
            } catch (_) {
              return {};
            }
          }
          if (typeof headers === "object") {
            var copied = {};
            for (var key in headers) {
              if (!Object.prototype.hasOwnProperty.call(headers, key)) continue;
              if (headers[key] === undefined || headers[key] === null) continue;
              copied[key] = String(headers[key]);
            }
            return copied;
          }
          return {};
        }
        function __currentSourceHeaders() {
          var current = {};
          try {
            if (typeof source.header === "string" && source.header.trim()) {
              current = JSON.parse(source.header);
            } else if (source.header && typeof source.header === "object") {
              current = source.header;
            }
          } catch (_) {
            current = {};
          }
          var normalized = __headersFromAny(current);
          if (source.enabledCookieJar === true || source.enabledCookieJar === "true" || source.enabledCookieJar === 1 || source.enabledCookieJar === "1") {
            normalized.CookieJar = "1";
          }
          return normalized;
        }
        function __coerceRequestURLFromValue(value, depth) {
          if (depth > 6) return "";
          if (!value) return "";
          if (Array.isArray(value)) return __coerceRequestURLFromValue(value[0], depth + 1);
          if (typeof value === "function") {
            try { return __coerceRequestURLFromValue(value(), depth + 1); } catch (_) { return ""; }
          }
          if (typeof value !== "object") return value;
          if (value.response && typeof value.response === "object") {
            return __coerceRequestURLFromValue(value.response, depth + 1);
          }
          if (value.queryInfo && typeof value.queryInfo === "object") {
            var queryURL = __coerceRequestURLFromValue(value.queryInfo, depth + 1);
            if (queryURL !== undefined && queryURL !== null && String(queryURL) !== "") return queryURL;
          }
          var keyNames = ["url", "href", "URL", "requestInfo", "responseUrl", "responseURL", "urlText", "path", "responseText"];
          for (var i = 0; i < keyNames.length; i++) {
            var key = keyNames[i];
            if (value[key] === undefined || value[key] === null) continue;
            var result = __coerceRequestURLFromValue(value[key], depth + 1);
            if (result !== undefined && result !== null && String(result) !== "") {
              return result;
            }
          }
          return "";
        }
        function __legadoRequestURLText(value) {
          var syntax = __splitLegadoURLSyntax(__coerceRequestURLFromValue(value, 0));
          return __absoluteLegadoURL(syntax.url);
        }
        function __ensureLegadoResponse(response, fallbackURL) {
          if (response && typeof response === "object" && response.__legadoError) {
            throw new Error(String(response.errorMessage || "Java HTTP request failed"));
          }
          if (response && typeof response === "object" && response.__legadoResponse) {
            return __wrapLegadoResponse(response, fallbackURL);
          }
          var targetURL = __legadoRequestURLText(fallbackURL);
          return __wrapLegadoResponse({
            __legadoResponse: true,
            body: "",
            bodyText: "",
            rawText: "",
            rawBody: "",
            raw: function() { return ""; },
            text: "",
            url: targetURL,
            urlText: targetURL,
            statusCode: 0,
            __headers: {}
          });
        }
        function __ensureLegadoResponseArray(response, fallbackURLs) {
          if (response && typeof response === "object" && response.__legadoError) {
            throw new Error(String(response.errorMessage || "Java HTTP request failed"));
          }
          var output = [];
          if (!response || typeof response.length !== "number") return output;
          for (var i = 0; i < response.length; i++) {
            output.push(__ensureLegadoResponse(response[i], fallbackURLs[i]));
          }
          return output;
        }
        function __requestURLFromAny(value) {
          if (typeof value !== "object" || value === null || Array.isArray(value)) {
            return __absoluteLegadoURLSyntax(__coerceRequestURLFromValue(value, 0));
          }
          var target = __absoluteLegadoURLSyntax(__coerceRequestURLFromValue(value, 0));
          var options = {};
          for (var key in value) {
            if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
            if (
              key === "url" ||
              key === "href" ||
              key === "URL" ||
              key === "requestInfo" ||
              key === "responseUrl" ||
              key === "responseURL" ||
              key === "urlText" ||
              key === "path" ||
              key === "responseText" ||
              key === "response" ||
              key === "queryInfo"
            ) continue;
            if (value[key] === undefined || value[key] === null) continue;
            options[key] = value[key];
          }
          if (options.headers !== undefined) options.headers = __headersFromAny(options.headers);
          if (options.header !== undefined) options.header = __headersFromAny(options.header);
          if (options.body !== undefined) options.body = __jsonString(options.body);
          if (!Object.keys(options).length) return target;
          return target + "," + JSON.stringify(options);
        }
        function __mergeSourceHeaders(headers) {
          var merged = {};
          var currentSourceHeaders = __currentSourceHeaders();
          for (var sourceHeaderKey in currentSourceHeaders) merged[sourceHeaderKey] = currentSourceHeaders[sourceHeaderKey];
          headers = __headersFromAny(headers);
          for (var headerKey in headers) merged[headerKey] = headers[headerKey];
          return merged;
        }
        function __connectHeaders(headerJson) {
          var currentSourceHeaders = __currentSourceHeaders();
          if (headerJson === undefined || headerJson === null) {
            return { headers: currentSourceHeaders, replaceSourceHeaders: false };
          }
          if (typeof headerJson === "string") {
            var text = headerJson.trim();
            if (!text) return { headers: currentSourceHeaders, replaceSourceHeaders: false };
            try {
              var parsed = JSON.parse(text);
              if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
                return { headers: currentSourceHeaders, replaceSourceHeaders: false };
              }
              return { headers: __headersFromAny(parsed), replaceSourceHeaders: true };
            } catch (_) {
              return { headers: currentSourceHeaders, replaceSourceHeaders: false };
            }
          }
          // Android resolves this overload as connect(String, String?).
          // Rhino stringifies NativeObject/NativeArray/primitives before the
          // JSON parser sees them; non-JSON values therefore fall back to the
          // source headers instead of becoming a header map.
          return { headers: currentSourceHeaders, replaceSourceHeaders: false };
        }
        function __lowLevelHeaders(headers) {
          var copied = __headersFromAny(headers);
          if (source.enabledCookieJar === true || source.enabledCookieJar === "true" || source.enabledCookieJar === 1 || source.enabledCookieJar === "1") {
            copied.CookieJar = "1";
          }
          return copied;
        }
        function __absoluteLegadoURL(url, explicitBase) {
          var text = String(url || "");
          var resolutionBase = String(explicitBase || redirectUrl || baseUrl || "");
          if (typeof _nativeAbsoluteURL === "function") {
            return _nativeAbsoluteURL(resolutionBase, text);
          }
          if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text)) return text;
          if (text.indexOf("//") === 0) return "https:" + text;
          if (text.charAt(0) === "/") {
            var match = resolutionBase.match(/^([a-zA-Z][a-zA-Z0-9+.-]*:\\/\\/[^\\/]+)/);
            return (match ? match[1] : resolutionBase.replace(/\\/?$/, "")) + text;
          }
          return text;
        }
        function __splitLegadoURLSyntax(value) {
          var text = String(value === undefined || value === null ? "" : value);
          var optionMatch = text.match(/\\s*,\\s*(?=\\{)/);
          if (optionMatch && optionMatch.index > 0) {
            return {
              url: text.slice(0, optionMatch.index).trim(),
              options: text.slice(optionMatch.index + optionMatch[0].length).trim()
            };
          }
          return { url: text.trim(), options: "" };
        }
        function __absoluteLegadoURLSyntax(value) {
          var syntax = __splitLegadoURLSyntax(value);
          var target = __absoluteLegadoURL(syntax.url);
          return syntax.options ? target + "," + syntax.options : target;
        }
        source.key = source.key || __sourceKey;
        source.bookSourceUrl = source.bookSourceUrl || __sourceKey;
        source.bookSourceName = source.bookSourceName || "";
        function __sourceVariableObject() {
          var raw = "";
          try { raw = String(_nativeSourceGetVariable(__sourceKey) || ""); } catch (_) { raw = ""; }
          if (!raw.trim()) return {};
          try { return JSON.parse(raw); } catch (_) { return {}; }
        }
        function Map(k) {
          var keyText = String(k || "");
          var stored = _nativeLegadoGet(__sourceKey, keyText);
          if (stored !== undefined && stored !== null && String(stored) !== "") return stored;
          var object = __sourceVariableObject();
          return object[keyText] === undefined || object[keyText] === null ? "" : object[keyText];
        }
        function Get(k) { return Map(k); }
        function __scopeID(scopeName) {
          if (scopeName === "book") {
            return String(__legadoRuntimeParams.bookScopeID || (__sourceKey + "::book::" + String(__legadoBook.bookUrl || __legadoBook.url || __legadoBook.name || __legadoBook.title || "")));
          }
          if (scopeName === "chapter") {
            return String(__legadoRuntimeParams.chapterScopeID || (__sourceKey + "::chapter::" + String(__legadoChapter.url || __legadoChapter.chapterUrl || __legadoChapter.chapterURL || __legadoChapter.title || "")));
          }
          if (scopeName === "ruleData") {
            return String(__legadoRuntimeParams.ruleDataScopeID || (__sourceKey + "::ruleData::" + String(__legadoRuntimeParams.ruleDataObjectScopeID || "")));
          }
          return __sourceKey;
        }
        function __objectScopeID(scopeName) {
          if (scopeName === "book" && __legadoRuntimeParams.bookObjectScopeID) return String(__legadoRuntimeParams.bookObjectScopeID);
          if (scopeName === "chapter" && __legadoRuntimeParams.chapterObjectScopeID) return String(__legadoRuntimeParams.chapterObjectScopeID);
          if (scopeName === "source" && __legadoRuntimeParams.sourceObjectScopeID) return String(__legadoRuntimeParams.sourceObjectScopeID);
          if (scopeName === "ruleData" && __legadoRuntimeParams.ruleDataObjectScopeID) return String(__legadoRuntimeParams.ruleDataObjectScopeID);
          return __scopeID(scopeName);
        }
        function __putScoped(scopeName, k, v) {
          var keyText = String(k || "");
          if (v === undefined || v === null) {
            if (typeof _nativeLegadoRemove === "function") {
              return _nativeLegadoRemove(__scopeID(scopeName), keyText);
            }
            return false;
          }
          return _nativeLegadoPut(__scopeID(scopeName), keyText, String(v));
        }
        function __putVariableScoped(scopeName, k, v) {
          var keyText = String(k || "");
          if (v === undefined || v === null) {
            if (typeof _nativeLegadoRemove === "function") {
              _nativeLegadoRemove(__scopeID(scopeName), keyText);
            }
            // BaseBook/BaseBookChapter putVariable() return true even when
            // a nullable value removes a key that was not present.
            return true;
          }
          _nativeLegadoPut(__scopeID(scopeName), keyText, String(v));
          return true;
        }
        function __androidCoerceModelField(scopeName, fieldName, value) {
          var stringFields = {
            book: {name:1, author:1, bookUrl:1, bookName:1, url:1, kind:1, wordCount:1, infoHtml:1, tocHtml:1, variable:1, coverUrl:1, intro:1, latestChapterTitle:1, latestChapterUrl:1, lastChapterTitle:1, lastChapterUrl:1, title:1},
            chapter: {url:1, title:1, baseUrl:1, bookUrl:1, resourceUrl:1, tag:1, wordCount:1, startFragmentId:1, endFragmentId:1, variable:1, nextChapterUrl:1, nextChapterURL:1},
            source: {concurrentRate:1, loginUrl:1, loginUi:1, header:1, jsLib:1, bookSourceGroup:1, bookSourceComment:1, variableComment:1, exploreUrl:1, searchUrl:1, bookSourceName:1}
          };
          var intFields = {book: {type:1}, chapter: {index:1, start:1, end:1}, source: {}};
          var boolFields = {
            book: {reverseToc:1, useReplaceRule:1},
            chapter: {isVolume:1, isVip:1, isPay:1},
            source: {enabledCookieJar:1}
          };
          if (value === undefined) return null;
          if (value === null) return null;
          if (stringFields[scopeName] && stringFields[scopeName][fieldName]) return String(value);
          if (intFields[scopeName] && intFields[scopeName][fieldName]) {
            var number = Number(value);
            return isFinite(number) ? Math.round(number) : 0;
          }
          if (boolFields[scopeName] && boolFields[scopeName][fieldName]) {
            if (typeof value === "string") {
              var lowered = value.trim().toLowerCase();
              if (lowered === "false" || lowered === "0" || lowered === "") return false;
              if (lowered === "true" || lowered === "1") return true;
            }
            return !!value;
          }
          return value;
        }
        function __getScoped(scopeName, k) {
          return _nativeLegadoGet(__scopeID(scopeName), String(k || ""));
        }
        function __androidObjectFieldJSON(value) {
          if (value === undefined) return "null";
          try { return JSON.stringify(value); } catch (_) { return JSON.stringify(String(value)); }
        }
        function __bindAndroidMutableFields(object, scopeName, fieldNames) {
          if (!object || typeof object !== "object") return object;
          var scopeID = __objectScopeID(scopeName);
          var values = {};
          var persisted = {};
          try {
            var raw = _nativeLegadoObjectFieldsGet(scopeID);
            if (raw) persisted = JSON.parse(String(raw)) || {};
          } catch (_) { persisted = {}; }
          for (var persistedKey in persisted) {
            if (Object.prototype.hasOwnProperty.call(persisted, persistedKey)) {
              values[persistedKey] = persisted[persistedKey];
            }
          }
          for (var fieldIndex = 0; fieldIndex < fieldNames.length; fieldIndex++) {
            var fieldName = String(fieldNames[fieldIndex] || "");
            if (!fieldName) continue;
            if (!Object.prototype.hasOwnProperty.call(values, fieldName)
                && object[fieldName] !== undefined) {
              values[fieldName] = object[fieldName];
            }
            try {
              Object.defineProperty(object, fieldName, {
                configurable: true,
                enumerable: true,
                get: (function(name) {
                  return function() { return values[name]; };
                })(fieldName),
                set: (function(name) {
                  return function(value) {
                    var coerced = __androidCoerceModelField(scopeName, name, value);
                    values[name] = coerced;
                    try {
                      _nativeLegadoObjectFieldPut(scopeID, name, __androidObjectFieldJSON(coerced));
                    } catch (_) {}
                  };
                })(fieldName)
              });
            } catch (_) {}
          }
          return object;
        }
        __bindAndroidMutableFields(__legadoBook, "book", [
          "name", "author", "bookUrl", "bookName", "url", "kind", "wordCount",
          "infoHtml", "tocHtml", "variable", "coverUrl", "intro", "latestChapterTitle",
          "latestChapterUrl", "lastChapterTitle", "lastChapterUrl", "title", "reverseToc",
          "useReplaceRule", "readConfig", "type"
        ]);
        __bindAndroidMutableFields(__legadoChapter, "chapter", [
          "url", "title", "baseUrl", "bookUrl", "index", "isVolume", "isVip", "isPay",
          "resourceUrl", "tag", "wordCount", "start", "end", "startFragmentId",
          "endFragmentId", "variable", "nextChapterUrl", "nextChapterURL"
        ]);
        __bindAndroidMutableFields(source, "source", [
          "concurrentRate", "loginUrl", "loginUi", "header", "enabledCookieJar", "jsLib",
          "bookSourceGroup", "bookSourceComment", "variableComment", "exploreUrl", "searchUrl",
          "bookSourceName"
        ]);
        function __javaVariableScopes() {
          var scopes = [];
          if (__legadoJavaExecutionContext === "base-source") {
            return ["source"];
          }
          if (__legadoRuntimeParams.hasChapterContext === true) scopes.push("chapter");
          if (__legadoJavaExecutionContext === "analyze-url") {
            if (__legadoRuntimeParams.hasRuleDataContext === true) scopes.push("ruleData");
            return scopes;
          }
          if (__legadoRuntimeParams.hasBookContext === true) scopes.push("book");
          if (__legadoRuntimeParams.hasRuleDataContext === true
              && !(__legadoRuntimeParams.hasBookContext === true
                   && __legadoRuntimeParams.ruleDataObjectScopeID === __legadoRuntimeParams.bookObjectScopeID)) {
            scopes.push("ruleData");
          }
          scopes.push("source");
          return scopes;
        }
        function __javaVariableScope() {
          var scopes = __javaVariableScopes();
          return scopes.length > 0 ? scopes[0] : null;
        }
        function __ensureFunction(target, key, fallback) {
          if (typeof target[key] !== "function") {
            target[key] = fallback;
          }
        }
        __ensureFunction(source, "getVariable", function() {
          return _nativeSourceGetVariable(__sourceKey);
        });
        __ensureFunction(source, "putVariable", function(value) {
          if (value === undefined || value === null) {
            return typeof _nativeSourceRemoveVariable === "function"
              ? _nativeSourceRemoveVariable(__sourceKey)
              : false;
          }
          _nativeSourcePutVariable(__sourceKey, String(value === undefined || value === null ? "" : value));
          return true;
        });
        __ensureFunction(source, "setVariable", function(value) {
          if (value === undefined || value === null) {
            if (typeof _nativeSourceRemoveVariable === "function") {
              _nativeSourceRemoveVariable(__sourceKey);
            }
            return;
          }
          // BaseSource has setVariable but no putVariable. Call the native
          // store directly so the BaseSource surface can hide that alias.
          _nativeSourcePutVariable(__sourceKey, String(value));
        });
        // Legado's `source` is a Kotlin BookSource; Rhino exposes every property as a JavaBean
        // getter too, so scripts such as `{{source.getBookSourceUrl()}}` must keep working.
        (function __installSourceBeanGetters() {
          var beanFields = {
            bookSourceUrl: "", bookSourceName: "", bookSourceGroup: null, bookSourceType: 0,
            bookUrlPattern: null, customOrder: 0, enabled: true, enabledExplore: true,
            jsLib: null, enabledCookieJar: true, concurrentRate: null, header: null,
            loginUrl: null, loginUi: null, loginCheckJs: null, coverDecodeJs: null,
            bookSourceComment: null, variableComment: null, lastUpdateTime: 0,
            respondTime: 180000, weight: 0, exploreUrl: null, exploreScreen: null,
            searchUrl: null
          };
          Object.keys(beanFields).forEach(function(field) {
            var getter = "get" + field.charAt(0).toUpperCase() + field.slice(1);
            __ensureFunction(source, getter, function() {
              var value = source[field];
              return value === undefined ? beanFields[field] : value;
            });
          });
          __ensureFunction(source, "isEnabled", function() {
            return source.enabled === undefined ? true : !!source.enabled;
          });
        })();
        __ensureFunction(source, "getKey", function() {
          return source.key || __sourceKey;
        });
        __ensureFunction(source, "setKey", function(key) {
          // Source identity is native-bound for the lifetime of this evaluation.
          // Keep the compatibility API, but never allow script code to retarget
          // another source's credential namespace.
          source.key = __sourceKey;
          return source.key;
        });
        __ensureFunction(source, "getLoginHeader", function() {
          return _nativeSourceGetLoginHeader(__sourceKey);
        });
        __ensureFunction(source, "putLoginHeader", function(header) {
          return _nativeSourcePutLoginHeader(__sourceKey, String(header === undefined || header === null ? "" : header));
        });
        __ensureFunction(source, "removeLoginHeader", function() {
          return _nativeSourceRemoveLoginHeader(__sourceKey);
        });
        __ensureFunction(source, "getLoginInfo", function() {
          return _nativeSourceGetLoginInfo(__sourceKey);
        });
        __ensureFunction(source, "getLoginInfoMap", function() {
          var raw = _nativeSourceGetLoginInfoMap(__sourceKey);
          try { return __wrapJavaMap(JSON.parse(String(raw || "{}"))); } catch (_) { return __wrapJavaMap({}); }
        });
        __ensureFunction(source, "getLoginHeaderMap", function() {
          var raw = source.getLoginHeader();
          try { return __wrapJavaMap(JSON.parse(String(raw || "{}"))); } catch (_) { return __wrapJavaMap({}); }
        });
        __ensureFunction(source, "putLoginInfo", function(info) {
          if (typeof info === "object" && info !== null) {
            try { info = JSON.stringify(info); } catch (_) { info = String(info); }
          }
          return _nativeSourcePutLoginInfo(__sourceKey, String(info === undefined || info === null ? "" : info));
        });
        __ensureFunction(source, "removeLoginInfo", function() {
          return _nativeSourceRemoveLoginInfo(__sourceKey);
        });
        __ensureFunction(source, "login", function() {
          // BaseSource.login() takes no arguments; Rhino finds no overload.
          if (arguments.length > 0) throw new Error("Can't find method login with arguments");
          // The login may run in this very context (the source's jsLib realm)
          // and rebind config/result/java and the other globals. Put every
          // global back as it was; objects keep what the login did to them.
          var loginGlobal = (function() { return this; })();
          var savedNames = Object.getOwnPropertyNames(loginGlobal);
          var savedGlobals = Object.create(null);
          for (var savedIndex = 0; savedIndex < savedNames.length; savedIndex++) {
            savedGlobals[savedNames[savedIndex]] = Object.getOwnPropertyDescriptor(loginGlobal, savedNames[savedIndex]);
          }
          var failure;
          try {
            failure = _nativeSourceLogin();
          } finally {
            var addedNames = Object.getOwnPropertyNames(loginGlobal);
            for (var addedIndex = 0; addedIndex < addedNames.length; addedIndex++) {
              if (!(addedNames[addedIndex] in savedGlobals)) {
                try { delete loginGlobal[addedNames[addedIndex]]; } catch (_) {}
              }
            }
            for (var restoreIndex = 0; restoreIndex < savedNames.length; restoreIndex++) {
              var savedName = savedNames[restoreIndex];
              var savedDescriptor = savedGlobals[savedName];
              try {
                Object.defineProperty(loginGlobal, savedName, savedDescriptor);
              } catch (_) {
                try { if ("value" in savedDescriptor) loginGlobal[savedName] = savedDescriptor.value; } catch (__) {}
              }
            }
          }
          if (failure === undefined || failure === null) return;
          // Keep toString() to the message so a login that fails inside a
          // nested source.login() does not gain one "Error: " per level.
          var error = new Error(String(failure));
          error.toString = function() { return error.message; };
          throw error;
        });
        __ensureFunction(source, "refreshExplore", function() {
          if (typeof _nativeLog === "function") _nativeLog("[refreshExplore] requested");
          return true;
        });
        __ensureFunction(source, "refreshBookInfo", function() {
          if (typeof _nativeLog === "function") _nativeLog("[refreshBookInfo] requested");
          return true;
        });
        __ensureFunction(source, "refreshBookToc", function() {
          if (typeof _nativeLog === "function") _nativeLog("[refreshBookToc] requested");
          return true;
        });
        __ensureFunction(source, "refreshJSLib", function() {
          if (typeof _nativeIsMainThread === "function" && _nativeIsMainThread()) {
            throw new Error("refreshJSLib must be called on a background thread");
          }
          if (typeof _nativeSourceRefreshJSLib === "function") {
            _nativeSourceRefreshJSLib(__sourceKey, String(source.jsLib || ""));
          }
        });
        __ensureFunction(source, "putConcurrent", function(rate) {
          var rateStr = String(rate === undefined || rate === null ? "" : rate);
          source.concurrentRate = rateStr;
          if (typeof _nativeSourcePutConcurrent === "function") {
            _nativeSourcePutConcurrent(__sourceKey, rateStr);
          }
        });
        __ensureFunction(source, "put", function(k, v) {
          return __putScoped("source", k, v);
        });
        __ensureFunction(source, "get", function(k) {
          return __getScoped("source", k);
        });
        __ensureFunction(__legadoBook, "put", function(k, v) { return __putScoped("book", k, v); });
        __ensureFunction(__legadoBook, "get", function(k) { return __getScoped("book", k); });
        __ensureFunction(__legadoBook, "putVariable", function(k, v) {
          return __putVariableScoped("book", k, v);
        });
        __ensureFunction(__legadoBook, "getVariable", function(k) { return __getScoped("book", k); });
        __ensureFunction(__legadoBook, "setVariable", function(value) {
          __legadoBook.variable = value;
        });
        __ensureFunction(__legadoBook, "putCustomVariable", function(value) {
          return __putVariableScoped("book", "custom", value);
        });
        // PR-B/096: Rhino exposes the Java Book.setType(int) method. Persist
        // through the book scope (readable back via book.get('type')) so a
        // set media type is honored downstream instead of throwing.
        __ensureFunction(__legadoBook, "setType", function(value) {
          var typeNumber = Math.trunc(Number(value));
          if (isNaN(typeNumber)) typeNumber = 0;
          __putScoped("book", "type", typeNumber);
        });
        __ensureFunction(__legadoBook, "getCustomVariable", function() {
          return __getScoped("book", "custom");
        });
        __ensureFunction(__legadoBook, "setReverseToc", function(reverseToc) {
          __legadoBook.reverseToc = !!reverseToc;
          return __legadoBook.reverseToc;
        });
        __ensureFunction(__legadoBook, "getReverseToc", function() {
          return !!__legadoBook.reverseToc;
        });
        if (!__legadoBook.readConfig || typeof __legadoBook.readConfig !== "object") {
          __legadoBook.readConfig = {};
        }
        if (__legadoBook.readConfig.useReplaceRule === undefined && __legadoBook.useReplaceRule !== undefined) {
          __legadoBook.readConfig.useReplaceRule = !!__legadoBook.useReplaceRule;
        }
        __ensureFunction(__legadoBook, "setUseReplaceRule", function(useReplaceRule) {
          __legadoBook.useReplaceRule = !!useReplaceRule;
          if (!__legadoBook.readConfig || typeof __legadoBook.readConfig !== "object") {
            __legadoBook.readConfig = {};
          }
          __legadoBook.readConfig.useReplaceRule = __legadoBook.useReplaceRule;
          return __legadoBook.useReplaceRule;
        });
        __ensureFunction(__legadoBook, "getUseReplaceRule", function() {
          if (__legadoBook.readConfig && __legadoBook.readConfig.useReplaceRule !== undefined && __legadoBook.readConfig.useReplaceRule !== null) {
            return !!__legadoBook.readConfig.useReplaceRule;
          }
          return !!__legadoBook.useReplaceRule;
        });
        __legadoChapter.put = __legadoChapter.put || function(k, v) { return __putScoped("chapter", k, v); };
        __legadoChapter.get = __legadoChapter.get || function(k) { return __getScoped("chapter", k); };
        __legadoChapter.putVariable = __legadoChapter.putVariable || function(k, v) {
          return __putVariableScoped("chapter", k, v);
        };
        __legadoChapter.getVariable = __legadoChapter.getVariable || function(k) { return __getScoped("chapter", k); };
        __legadoChapter.setVariable = __legadoChapter.setVariable || function(value) {
          __legadoChapter.variable = value;
        };
        __legadoChapter.putCustomVariable = __legadoChapter.putCustomVariable || function(value) {
          return __putVariableScoped("chapter", "custom", value);
        };
        __legadoChapter.getCustomVariable = __legadoChapter.getCustomVariable || function() {
          return __getScoped("chapter", "custom");
        };
        var __legadoGlobal = (function() { return this; })();
        if (typeof __legadoGlobal.getArguments !== "function") {
          __legadoGlobal.getArguments = function(raw, name) {
            var text = String(raw || "");
            var keyName = String(name || "");
            if (!text.trim() || !keyName) return "";
            try {
              var parsed = JSON.parse(text);
              if (Array.isArray(parsed)) parsed = parsed[0] || {};
              if (parsed && typeof parsed === "object" && parsed[keyName] !== undefined && parsed[keyName] !== null) {
                return parsed[keyName];
              }
            } catch (_) {}
            var query = text.charAt(0) === "?" ? text.slice(1) : text;
            var parts = query.split(/[&;]/);
            for (var i = 0; i < parts.length; i++) {
              var eq = parts[i].indexOf("=");
              if (eq <= 0) continue;
              var k = decodeURIComponent(parts[i].slice(0, eq));
              if (k === keyName) return decodeURIComponent(parts[i].slice(eq + 1));
            }
            return "";
          };
        }
        function __cookiePairs(raw) {
          return String(raw || "").split(";").map(function(pair) { return pair.trim(); }).filter(Boolean);
        }
        function __cookieValue(raw, key) {
          var pairs = __cookiePairs(raw);
          for (var i = 0; i < pairs.length; i++) {
            var eq = pairs[i].indexOf("=");
            if (eq > 0 && pairs[i].slice(0, eq).trim() === key) {
              return pairs[i].slice(eq + 1).trim();
            }
          }
          return "";
        }
        function __cookieWithout(raw, key) {
          return __cookiePairs(raw).filter(function(pair) {
            var eq = pair.indexOf("=");
            return !(eq > 0 && pair.slice(0, eq).trim() === key);
          }).join("; ");
        }
        var cookie = {
          getCookie: function(url, key) {
            var all = _nativeCookieGet(String(url || ""));
            if (arguments.length < 2 || key === undefined || key === null || !String(key)) return all;
            return __cookieValue(all, String(key));
          },
          getKey: function(url, key) {
            return __cookieValue(_nativeCookieGet(String(url || "")), String(key || ""));
          },
          setCookie: function(url, cookieStr) { return _nativeCookieSet(String(url || ""), String(cookieStr || "")); },
          replaceCookie: function(url, cookies) { return _nativeCookieReplace(String(url || ""), String(cookies || "")); },
          removeCookie: function(url, key) {
            if (arguments.length < 2 || key === undefined || key === null || !String(key)) {
              return _nativeCookieRemove(String(url || ""));
            }
            var filtered = __cookieWithout(_nativeCookieGet(String(url || "")), String(key));
            return _nativeCookieReplace(String(url || ""), filtered);
          },
          mapToCookie: function(value) {
            if (value === undefined || value === null) return null;
            if (typeof value === "string") return value;
            var output = [];
            if (Array.isArray(value)) {
              for (var i = 0; i < value.length; i++) {
                var item = value[i];
                if (item && item.name !== undefined && item.value !== undefined) {
                  output.push(String(item.name) + "=" + String(item.value));
                }
              }
            } else if (typeof value === "object") {
              for (var key in value) {
                if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
                if (value[key] === undefined || value[key] === null) continue;
                output.push(String(key) + "=" + String(value[key]));
              }
            }
            return output.length ? output.join("; ") : null;
          },
          getAll: function(url) { return _nativeCookieGetAll(String(url || "")); }
        };
        var webView = {
          load: function(html, url, js) {
            var args = __webViewArgs(arguments, "document.documentElement.outerHTML");
            return _nativeWebView(args.html, args.url, args.js);
          },
          getSource: function(html, url, js, sourceRegex) {
            var args = __webViewArgs(arguments, "document.documentElement.outerHTML");
            return _nativeWebViewGetSource(args.html, args.url, args.js, args.regex);
          },
          getOverrideUrl: function(html, url, js, overrideUrlRegex) {
            var args = __webViewArgs(arguments, "window.location.href");
            return _nativeWebViewGetOverrideUrlWithJS(args.html, args.url, args.js, args.regex);
          }
        };
        function __decodeURLComponentPart(value) {
          var text = String(value === undefined || value === null ? "" : value).replace(/\\+/g, "%20");
          try { return decodeURIComponent(text); } catch (_) { return text; }
        }
        function __legadoURLSearchParams(query) {
          var raw = String(query === undefined || query === null ? "" : query);
          if (raw.charAt(0) === "?") raw = raw.slice(1);
          this.__pairs = [];
          if (!raw) return;
          var parts = raw.split("&");
          for (var i = 0; i < parts.length; i++) {
            if (!parts[i]) continue;
            var eq = parts[i].indexOf("=");
            var key = eq >= 0 ? parts[i].slice(0, eq) : parts[i];
            var value = eq >= 0 ? parts[i].slice(eq + 1) : "";
            this.__pairs.push([__decodeURLComponentPart(key), __decodeURLComponentPart(value)]);
          }
        }
        __legadoURLSearchParams.prototype.get = function(name) {
          var key = String(name || "");
          for (var i = 0; i < this.__pairs.length; i++) {
            if (this.__pairs[i][0] === key) return this.__pairs[i][1];
          }
          return null;
        };
        __legadoURLSearchParams.prototype.has = function(name) {
          return this.get(name) !== null;
        };
        __legadoURLSearchParams.prototype.toString = function() {
          return this.__pairs.map(function(pair) {
            return encodeURIComponent(pair[0]) + "=" + encodeURIComponent(pair[1]);
          }).join("&");
        };
        if (typeof __legadoGlobal.URLSearchParams !== "function") {
          __legadoGlobal.URLSearchParams = __legadoURLSearchParams;
        }
        if (typeof __legadoGlobal.URL !== "function") {
          __legadoGlobal.URL = function(input, base) {
            var text = String(input === undefined || input === null ? "" : input);
            if (base !== undefined && base !== null && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text)) {
              var oldBaseUrl = baseUrl;
              baseUrl = String(base || oldBaseUrl || "");
              text = __absoluteLegadoURL(text, baseUrl);
              baseUrl = oldBaseUrl;
            }
            var hashIndex = text.indexOf("#");
            this.hash = hashIndex >= 0 ? text.slice(hashIndex) : "";
            var withoutHash = hashIndex >= 0 ? text.slice(0, hashIndex) : text;
            var queryIndex = withoutHash.indexOf("?");
            this.search = queryIndex >= 0 ? withoutHash.slice(queryIndex) : "";
            var withoutQuery = queryIndex >= 0 ? withoutHash.slice(0, queryIndex) : withoutHash;
            var schemeMatch = withoutQuery.match(/^([a-zA-Z][a-zA-Z0-9+.-]*:)/);
            this.protocol = schemeMatch ? schemeMatch[1] : "";
            var authorityStart = withoutQuery.indexOf("//");
            authorityStart = authorityStart >= 0 ? authorityStart + 2 : (this.protocol ? this.protocol.length : 0);
            var pathStart = withoutQuery.indexOf("/", authorityStart);
            this.host = pathStart >= 0 ? withoutQuery.slice(authorityStart, pathStart) : withoutQuery.slice(authorityStart);
            var at = this.host.lastIndexOf("@");
            if (at >= 0) this.host = this.host.slice(at + 1);
            this.hostname = this.host.split(":")[0] || "";
            this.pathname = pathStart >= 0 ? withoutQuery.slice(pathStart) : "";
            this.origin = this.protocol && this.host ? this.protocol + "//" + this.host : "";
            this.href = text;
            this.searchParams = new __legadoGlobal.URLSearchParams(this.search);
            this.toString = function() { return this.href; };
            this.valueOf = function() { return this.href; };
          };
        }
        function __looksLikeURL(value) {
          var text = String(value === undefined || value === null ? "" : value).trim();
          return /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text) || text.indexOf("//") === 0 || text.charAt(0) === "/";
        }
        function __webViewArgs(args, defaultJS) {
          var html = "";
          var url = "";
          var js = defaultJS || "document.documentElement.outerHTML";
          var regex = "";
          if (args.length >= 3 && !__looksLikeURL(args[0])) {
            html = String(args[0] || "");
            url = __absoluteLegadoURL(args[1]);
            js = String(args[2] || js);
            regex = String(args[3] || "");
          } else {
            url = __absoluteLegadoURL(args[0]);
            js = String(args[1] || js);
            regex = String(args[2] || "");
          }
          return { html: html, url: url, js: js, regex: regex };
        }
        function __applyTextRegex(text, regex) {
          var source = String(text === undefined || text === null ? "" : text);
          var pattern = String(regex || "").trim();
          if (!pattern) return source;
          try {
            var match = source.match(new RegExp(pattern, "is"));
            return match ? String(match.length > 1 ? match[1] : match[0]) : "";
          } catch (_) {
            return source;
          }
        }
        function __queryTTFObject(id) {
          id = String(id || "");
          if (!id) return null;
          return {
            __ttfId: id,
            getGlyfByUnicode: function(code) { return _nativeTTFGetGlyfByUnicode(id, Number(code || 0)); },
            getGlyfIdByUnicode: function(code) { return _nativeTTFGetGlyfIdByUnicode(id, Number(code || 0)); },
            getUnicodeByGlyf: function(glyf) { return _nativeTTFGetUnicodeByGlyf(id, String(glyf || "")); },
            isBlankUnicode: function(code) { return _nativeTTFIsBlankUnicode(Number(code || 0)); }
          };
        }
        function __queryTTFID(value) {
          if (!value) return "";
          if (typeof value === "string") return value;
          if (value.__ttfId) return String(value.__ttfId || "");
          return "";
        }
        var cache = {
          put: function(key, value) { return _nativeCachePutFile(String(key || ""), String(value === undefined || value === null ? "" : value)); },
          get: function(key) { return _nativeCacheGetFile(String(key || "")); },
          delete: function(key) { return _nativeCacheDeleteFile(String(key || "")); },
          putFile: function(key, value) { return _nativeCachePutFile(String(key || ""), String(value === undefined || value === null ? "" : value)); },
          getFile: function(key) { return _nativeCacheGetFile(String(key || "")); },
          readTxtFile: function(path, charsetName) {
            return _nativeReadTxtFile(String(path || ""), String(charsetName || ""));
          },
          cacheFile: function(url, saveTime) { return _nativeCacheCacheFile(String(url || ""), Number(saveTime || 0)); },
          importScript: function(urlOrKey) { return _nativeCacheImportScript(String(urlOrKey || "")); },
          exists: function(key) { return _nativeCacheExists(String(key || "")); },
          fileSize: function(key) { return _nativeCacheFileSize(String(key || "")); },
          putMemory: function(key, value) { return _nativeCachePutFile("__memory__:" + String(key || ""), String(value === undefined || value === null ? "" : value)); },
          putToMemory: function(key, value) { return _nativeCachePutFile("__memory__:" + String(key || ""), String(value === undefined || value === null ? "" : value)); },
          getMemory: function(key) { return _nativeCacheGetFile("__memory__:" + String(key || "")); },
          getFromMemory: function(key) { return _nativeCacheGetFile("__memory__:" + String(key || "")); },
          deleteMemory: function(key) { return _nativeCacheDeleteFile("__memory__:" + String(key || "")); }
        };
        function __isNativeJsoupNode(value) {
          return value && typeof value === "object" && value.__nativeCssNode;
        }
        function __htmlTextFromString(html) {
          return String(html || "")
            .replace(/<script[\\s\\S]*?<\\/script>/ig, "")
            .replace(/<style[\\s\\S]*?<\\/style>/ig, "")
            .replace(/<[^>]+>/g, "")
            .replace(/&nbsp;/g, " ")
            .replace(/&amp;/g, "&")
            .replace(/&lt;/g, "<")
            .replace(/&gt;/g, ">")
            .trim();
        }
        function __htmlText(html) {
          if (__isNativeJsoupNode(html)) return String(html.__text || "");
          return __htmlTextFromString(html);
        }
        function __htmlAttrFromString(html, name) {
          var target = String(name || "").replace(/[.*+?^${}()|[\\]\\\\]/g, "\\\\$&");
          var pattern = new RegExp("\\\\b" + target + "\\\\s*=\\\\s*(?:\\"([^\\"]*)\\"|'([^']*)'|([^\\\\s>]+))", "i");
          var match = String(html || "").match(pattern);
          return match ? (match[1] || match[2] || match[3] || "") : "";
        }
        function __htmlAttr(html, name) {
          var key = String(name || "");
          if (__isNativeJsoupNode(html)) {
            var attrs = html.__attrs || {};
            if (attrs[key] !== undefined && attrs[key] !== null) return String(attrs[key]);
            var lower = key.toLowerCase();
            for (var attrName in attrs) {
              if (String(attrName).toLowerCase() === lower) return String(attrs[attrName]);
            }
            return "";
          }
          return __htmlAttrFromString(html, key);
        }
        function __htmlAttrs(html) {
          if (__isNativeJsoupNode(html)) {
            var copied = {};
            var nativeAttrs = html.__attrs || {};
            for (var nativeKey in nativeAttrs) {
              if (!Object.prototype.hasOwnProperty.call(nativeAttrs, nativeKey)) continue;
              if (nativeAttrs[nativeKey] === undefined || nativeAttrs[nativeKey] === null) continue;
              copied[nativeKey] = String(nativeAttrs[nativeKey]);
            }
            return copied;
          }
          var text = String(html || "");
          var tagMatch = text.match(/<[^>]+>/);
          if (!tagMatch) return {};
          var tag = tagMatch[0];
          var attrs = {};
          var matcher = /([A-Za-z_:][-A-Za-z0-9_:.]*)\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))/g;
          var match;
          while ((match = matcher.exec(tag)) !== null) {
            attrs[match[1]] = match[2] || match[3] || match[4] || "";
          }
          return attrs;
        }
        function __htmlAttributeList(html) {
          var attrs = __htmlAttrs(html);
          return __wrapJavaList(Object.keys(attrs).map(function(key) {
            var value = String(attrs[key] === undefined || attrs[key] === null ? "" : attrs[key]);
            return {
              key: key,
              value: value,
              getKey: function() { return key; },
              getValue: function() { return value; },
              toString: function() { return key + "=\\"" + value + "\\""; },
              valueOf: function() { return key + "=\\"" + value + "\\""; }
            };
          }));
        }
        function __htmlNodeHTML(value) {
          if (__isNativeJsoupNode(value)) return String(value.__html || "");
          if (value && typeof value.outerHtml === "function") return String(value.outerHtml() || "");
          return String(value || "");
        }
        function __normalizedIndex(index, length) {
          var value = Number(index);
          if (!isFinite(value)) value = 0;
          value = Math.trunc(value);
          if (value < 0) value = Math.max(length + value, 0);
          return Math.min(Math.max(value, 0), Math.max(length, 0));
        }
        function __wrapJavaMap(map, missingValue) {
          if (missingValue === undefined) missingValue = "";
          var object = map && typeof map === "object" && !Array.isArray(map) ? map : {};
          function define(name, value) {
            try {
              Object.defineProperty(object, name, { value: value, enumerable: false, configurable: true });
            } catch (_) {
              object[name] = value;
            }
          }
          define("get", function(key) {
            key = String(key === undefined || key === null ? "" : key);
            var value = object[key];
            return value === undefined || value === null ? missingValue : value;
          });
          define("getOrDefault", function(key, defaultValue) {
            key = String(key === undefined || key === null ? "" : key);
            var value = object[key];
            return value === undefined || value === null ? defaultValue : value;
          });
          define("put", function(key, value) {
            key = String(key === undefined || key === null ? "" : key);
            var previous = object[key];
            object[key] = value;
            return previous === undefined || previous === null ? "" : previous;
          });
          define("putAll", function(values) {
            values = values && typeof values === "object" ? values : {};
            var keys = Object.keys(values);
            for (var i = 0; i < keys.length; i++) object[keys[i]] = values[keys[i]];
          });
          define("remove", function(key) {
            key = String(key === undefined || key === null ? "" : key);
            var previous = object[key];
            delete object[key];
            return previous === undefined || previous === null ? "" : previous;
          });
          define("containsKey", function(key) {
            key = String(key === undefined || key === null ? "" : key);
            return Object.prototype.hasOwnProperty.call(object, key);
          });
          define("containsValue", function(value) {
            var needle = String(value === undefined || value === null ? "" : value);
            return Object.keys(object).some(function(key) {
              return String(object[key] === undefined || object[key] === null ? "" : object[key]) === needle;
            });
          });
          define("isEmpty", function() { return Object.keys(object).length === 0; });
          define("size", function() { return Object.keys(object).length; });
          define("clear", function() {
            Object.keys(object).forEach(function(key) { delete object[key]; });
          });
          define("keySet", function() { return __wrapJavaList(Object.keys(object)); });
          define("values", function() {
            return __wrapJavaList(Object.keys(object).map(function(key) { return object[key]; }));
          });
          define("entrySet", function() {
            return __wrapJavaList(Object.keys(object).map(function(key) {
              return __wrapJavaMap({ key: key, value: object[key] });
            }));
          });
          define("toString", function() {
            try { return JSON.stringify(object); } catch (_) { return String(object); }
          });
          define("valueOf", function() { return object.toString(); });
          return object;
        }
        function __wrapJavaList(items, view) {
          var list = Array.isArray(items) ? items : [];
          view = view || null;
          function define(name, value) {
            try {
              Object.defineProperty(list, name, { value: value, enumerable: false, configurable: true });
            } catch (_) {
              list[name] = value;
            }
          }
          define("size", function() { return list.length; });
          define("get", function(index) {
            var targetIndex = __normalizedIndex(index, list.length);
            return targetIndex < list.length ? list[targetIndex] : undefined;
          });
          define("isEmpty", function() { return list.length === 0; });
          define("add", function(value) { list.push(value); return true; });
          define("addAll", function(values) {
            var source = Array.isArray(values) ? values : (values && typeof values.size === "function" && typeof values.get === "function" ? values : []);
            if (Array.isArray(source)) {
              for (var i = 0; i < source.length; i++) list.push(source[i]);
            } else {
              for (var x = 0; x < source.size(); x++) list.push(source.get(x));
            }
            return true;
          });
          define("clear", function() {
            if (view && view.parentList) {
              var start = __normalizedIndex(view.start, view.parentList.length);
              var end = __normalizedIndex(view.end, view.parentList.length);
              view.parentList.splice(start, Math.max(end - start, 0));
            }
            list.length = 0;
          });
          define("contains", function(value) {
            var needle = String(value === undefined || value === null ? "" : value);
            return list.some(function(item) { return String(item === undefined || item === null ? "" : item) === needle; });
          });
          define("indexOf", function(value) {
            var needle = String(value === undefined || value === null ? "" : value);
            for (var i = 0; i < list.length; i++) {
              if (String(list[i] === undefined || list[i] === null ? "" : list[i]) === needle) return i;
            }
            return -1;
          });
          define("remove", function(value) {
            var index = -1;
            if (typeof value === "number" || (typeof value === "string" && /^-?\\d+$/.test(value))) {
              index = __normalizedIndex(value, list.length);
            } else {
              index = list.indexOf(value);
              if (index < 0) index = list.indexOf(String(value));
            }
            if (index < 0 || index >= list.length) return false;
            var removed = list.splice(index, 1)[0];
            if (view && view.parentList) {
              var parentIndex = view.parentList.indexOf(removed);
              if (parentIndex >= 0) view.parentList.splice(parentIndex, 1);
            }
            return removed;
          });
          define("subList", function(from, to) {
            var start = __normalizedIndex(from, list.length);
            var end = to === undefined || to === null ? list.length : __normalizedIndex(to, list.length);
            if (end < start) end = start;
            return __wrapJavaList(list.slice(start, end), { parentList: list, start: start, end: end });
          });
          define("join", function(separator) { return list.map(function(item) { return String(item || ""); }).join(String(separator === undefined ? "," : separator)); });
          define("toString", function() { return list.map(function(item) { return String(item || ""); }).join(""); });
          define("valueOf", function() { return list.toString(); });
          return list;
        }
        function __splitRuleCandidates(rule) {
          var text = String(rule || "");
          var parts = [];
          var buffer = "";
          var bracketDepth = 0;
          var parenDepth = 0;
          var quote = "";
          for (var i = 0; i < text.length; i++) {
            var ch = text.charAt(i);
            if (quote) {
              buffer += ch;
              if (ch === quote && text.charCodeAt(i - 1) !== 92) quote = "";
              continue;
            }
            if (ch === '"' || ch === "'") {
              quote = ch;
              buffer += ch;
              continue;
            }
            if (ch === "[") bracketDepth++;
            else if (ch === "]") bracketDepth = Math.max(0, bracketDepth - 1);
            else if (ch === "(") parenDepth++;
            else if (ch === ")") parenDepth = Math.max(0, parenDepth - 1);
            if (ch === "|" && text.charAt(i + 1) === "|" && bracketDepth === 0 && parenDepth === 0) {
              if (buffer.trim()) parts.push(buffer.trim());
              buffer = "";
              i++;
              continue;
            }
            buffer += ch;
          }
          if (buffer.trim()) parts.push(buffer.trim());
          return parts.length ? parts : [text.trim()];
        }
        function __looksLikeParseInput(value) {
          var text = String(value === undefined || value === null ? "" : value).trim();
          if (!text) return false;
          return text.charAt(0) === "<"
            || text.charAt(0) === "{"
            || text.charAt(0) === "["
            || /<\\s*[a-zA-Z][\\w:-]*(\\s|>|\\/)/.test(text);
        }
        function __looksLikeRule(value) {
          var text = String(value === undefined || value === null ? "" : value).trim();
          if (!text) return false;
          return text.charAt(0) === "$"
            || text.charAt(0) === "/"
            || text.indexOf("@") >= 0
            || text.indexOf(".") === 0
            || text.indexOf("#") === 0
            || /^[a-zA-Z][\\w-]*(?:[.#\\[\\s]|$)/.test(text);
        }
        function __javaTextRuleArgs(args) {
          if (args.length < 2) {
            return {
              text: result === undefined || result === null ? "" : result,
              rule: String(args[0] === undefined || args[0] === null ? "" : args[0]),
              isURL: false,
              unescape: true
            };
          }
          var first = args[0];
          var second = args[1];
          var third = args[2];
          if (second === true || second === false) {
            return {
              text: result === undefined || result === null ? "" : result,
              rule: String(first === undefined || first === null ? "" : first),
              isURL: false,
              // Android's two-argument getString(rule, unescape) overload
              // uses the boolean as HTML-unescape control, not isUrl.
              unescape: second === true
            };
          }
          // AnalyzeRule accepts any JSON-compatible object as mContent. Keep
          // typed JavaScript objects/arrays intact so JSONPath can read them
          // directly instead of seeing "[object Object]".
          if (first && typeof first === "object" && __looksLikeRule(second)) {
            return {
              text: first,
              rule: String(second === undefined || second === null ? "" : second),
              isURL: third === true,
              unescape: true
            };
          }
          if (__looksLikeRule(first) && second && typeof second === "object") {
            return {
              text: second,
              rule: String(first === undefined || first === null ? "" : first),
              isURL: third === true,
              unescape: true
            };
          }
          if (__looksLikeParseInput(first) && __looksLikeRule(second)) {
            return {
              text: first === undefined || first === null ? result : first,
              rule: String(second === undefined || second === null ? "" : second),
              isURL: third === true,
              unescape: true
            };
          }
          return {
              text: second === undefined || second === null ? result : second,
              rule: String(first === undefined || first === null ? "" : first),
              isURL: third === true,
              unescape: true
          };
        }
        function __jsonPathTokens(rule) {
          var text = String(rule || "").trim();
          if (text.indexOf("@json:") === 0) text = text.slice(6).trim();
          if (text.charAt(0) !== "$") return null;
          var tokens = [];
          var rest = text.slice(1);
          var index = 0;
          var matcher = /\\.([A-Za-z_$][\\w$-]*)|\\[['"]([^'"]+)['"]\\]|\\[(\\d+)\\]|\\[\\*\\]/g;
          while (index < rest.length) {
            matcher.lastIndex = index;
            var match = matcher.exec(rest);
            if (!match || match.index !== index) return null;
            if (match[1] !== undefined) tokens.push({ kind: "prop", value: match[1] });
            else if (match[2] !== undefined) tokens.push({ kind: "prop", value: match[2] });
            else if (match[3] !== undefined) tokens.push({ kind: "index", value: Number(match[3]) });
            else tokens.push({ kind: "all" });
            index = matcher.lastIndex;
          }
          return tokens;
        }
        function __stringifyRuleValue(value) {
          if (value === undefined || value === null) return "";
          if (typeof value === "object") {
            try { return JSON.stringify(value); } catch (_) { return String(value); }
          }
          return String(value);
        }
        function __unescapeAndroidHtml(value) {
          return String(value === undefined || value === null ? "" : value)
            .replace(/&nbsp;/gi, "\\u00a0")
            .replace(/&amp;/gi, "&")
            .replace(/&lt;/gi, "<")
            .replace(/&gt;/gi, ">")
            .replace(/&quot;/gi, '"')
            .replace(/&#39;|&apos;/gi, "'")
            .replace(/&#(\\d+);/g, function(_, code) { return String.fromCharCode(Number(code)); })
            .replace(/&#x([0-9a-f]+);/gi, function(_, code) { return String.fromCharCode(parseInt(code, 16)); });
        }
        function __jsonRuleObjects(text, rule) {
          var tokens = __jsonPathTokens(rule);
          if (!tokens) return [];
          var root;
          if (text && typeof text === "object") {
            root = text;
          } else {
            try {
              root = JSON.parse(String(text === undefined || text === null ? "" : text));
            } catch (_) {
              return [];
            }
          }
          var values = [root];
          for (var i = 0; i < tokens.length; i++) {
            var token = tokens[i];
            var next = [];
            for (var v = 0; v < values.length; v++) {
              var value = values[v];
              if (token.kind === "all") {
                if (Array.isArray(value)) next = next.concat(value);
              } else if (token.kind === "index") {
                if (Array.isArray(value) && value[token.value] !== undefined) next.push(value[token.value]);
              } else if (Array.isArray(value)) {
                for (var a = 0; a < value.length; a++) {
                  if (value[a] && value[a][token.value] !== undefined) next.push(value[a][token.value]);
                }
              } else if (value && typeof value === "object" && value[token.value] !== undefined) {
                next.push(value[token.value]);
              }
            }
            values = next;
          }
          if (values.length === 1 && Array.isArray(values[0])) return values[0];
          return values;
        }
        function __jsonRuleValues(text, rule) {
          return __jsonRuleObjects(text, rule).map(__stringifyRuleValue).filter(function(item) {
            return String(item || "").trim().length > 0;
          });
        }
        function __selectorWithoutAttribute(rule) {
          var selector = String(rule || "").trim();
          var attrIndex = selector.lastIndexOf("@");
          if (attrIndex > 0) selector = selector.slice(0, attrIndex).trim();
          return selector;
        }
        function __javaStringRuleValues(text, rule, isURL, unescape) {
          var values = [];
          var candidates = __splitRuleCandidates(rule);
          for (var c = 0; c < candidates.length; c++) {
            var selector = String(candidates[c] || "").trim();
            if (!selector) continue;
            if (selector.charAt(0) === "$" || selector.indexOf("@json:") === 0) {
              values = __jsonRuleValues(text, selector);
            } else if (/^(\\/|\\.\\/|\\.\\.\\/)/.test(selector)) {
              values = _nativeXPathValues(String(text || ""), selector) || [];
            } else if (selector.charAt(0) === "@") {
              // Android's JsExtensions accepts output-only rules against the
              // current result, e.g. java.getString("@href", result, true).
              // The selector@attribute form is handled below, but a leading
              // @ means the current element itself and must not be sent to
              // the CSS selector parser as a tag name.
              var currentOutput = selector.slice(1).trim();
              if (currentOutput === "text") {
                values = [__htmlText(text)];
              } else if (currentOutput === "html" || currentOutput === "outerHtml" || currentOutput === "all") {
                values = [__htmlNodeHTML(text)];
              } else if (currentOutput === "ownText" || currentOutput === "textNodes") {
                values = [__htmlText(text)];
              } else {
                values = [__htmlAttr(text, currentOutput)];
              }
            } else if (selector === "text") {
              values = [__htmlText(text)];
            } else if (selector === "html") {
              values = [__htmlNodeHTML(text)];
            } else {
              var attr = "";
              var attrIndex = selector.lastIndexOf("@");
              if (attrIndex > 0) {
                attr = selector.slice(attrIndex + 1).trim();
                selector = selector.slice(0, attrIndex).trim();
              }
              var nodes = __htmlSelect(text, selector);
              values = [];
              for (var i = 0; i < nodes.length; i++) {
                if (attr === "text") {
                  values.push(__htmlText(nodes[i]));
                } else if (attr === "html" || attr === "outerHtml") {
                  values.push(__htmlNodeHTML(nodes[i]));
                } else {
                  values.push(attr ? __htmlAttr(nodes[i], attr) : __htmlText(nodes[i]));
                }
              }
            }
            values = (values || []).map(function(item) { return String(item || ""); })
              .filter(function(item) { return item.trim().length > 0; });
            if (unescape) values = values.map(__unescapeAndroidHtml);
            if (isURL) {
              values = values.reduce(function(output, item) {
                return output.concat(String(item).split(/\\r?\\n/));
              }, []).map(function(item) { return __absoluteLegadoURL(item.trim()); })
                .filter(function(item) { return item.trim().length > 0; })
                .filter(function(item, index, list) { return list.indexOf(item) === index; });
            }
            if (values.length) return values;
          }
          return [];
        }
        function __javaElementRuleValues(text, rule) {
          var candidates = __splitRuleCandidates(rule);
          for (var c = 0; c < candidates.length; c++) {
            var selector = String(candidates[c] || "").trim();
            if (!selector) continue;
            if (selector.charAt(0) === "$" || selector.indexOf("@json:") === 0) {
              var jsonValues = __jsonRuleObjects(text, selector);
              if (jsonValues.length) return __wrapJavaList(jsonValues);
              continue;
            }
            if (/^(\\/|\\.\\/|\\.\\.\\/)/.test(selector)) {
              var xpathValues = _nativeXPathValues(String(text || ""), selector) || [];
              if (xpathValues.length) return __wrapJavaList(xpathValues);
              continue;
            }
            var nodes = __htmlSelect(text, __selectorWithoutAttribute(selector));
            if (nodes.length) return __wrapJsoupElements(nodes, { html: String(text || "") });
          }
          return __wrapJsoupElements([], { html: String(text || "") });
        }
        function __nativeHTMLSelect(html, selector) {
          try {
            if (typeof _nativeCSSSelect !== "function") return null;
            var response = _nativeCSSSelect(String(html || ""), String(selector || ""));
            if (!response || !response.ok) return null;
            var nodes = response.nodes || [];
            var list = [];
            for (var i = 0; i < nodes.length; i++) list.push(nodes[i]);
            return list;
          } catch (_) {
            return null;
          }
        }
        function __htmlSelect(html, selector) {
          var text = __htmlNodeHTML(html);
          var sel = String(selector || "").trim();
          if (!sel) return [];
          var nativeNodes = __nativeHTMLSelect(text, sel);
          if (nativeNodes !== null) return nativeNodes;
          if (sel.indexOf(" ") >= 0 || sel.indexOf(">") >= 0) {
            var pieces = sel.split(/\\s+|\\s*>\\s*/).filter(Boolean);
            var current = [text];
            for (var p = 0; p < pieces.length; p++) {
              var next = [];
              for (var c = 0; c < current.length; c++) {
                next = next.concat(__htmlSelect(current[c], pieces[p]));
              }
              current = next;
            }
            return current;
          }
          var attrName = "", attrValue = null;
          var attrMatch = sel.match(/\\[\\s*([\\w:-]+)(?:\\s*=\\s*["']?([^\\]"']*)["']?)?\\s*\\]/);
          if (attrMatch) {
            attrName = attrMatch[1];
            attrValue = attrMatch[2] === undefined ? null : attrMatch[2];
            sel = sel.replace(attrMatch[0], "");
          }
          var id = "";
          var idMatch = sel.match(/#([\\w-]+)/);
          if (idMatch) {
            id = idMatch[1];
            sel = sel.replace(idMatch[0], "");
          }
          var cls = "";
          var classMatch = sel.match(/\\.([\\w-]+)/);
          if (classMatch) {
            cls = classMatch[1];
            sel = sel.replace(classMatch[0], "");
          }
          var tagName = (sel.match(/[a-zA-Z][\\w-]*/) || ["*"])[0] || "*";
          var tag = tagName === "*" ? "[a-zA-Z][\\\\w-]*" : tagName.replace(/[.*+?^${}()|[\\]\\\\]/g, "\\\\$&");
          var paired = new RegExp("<" + tag + "\\\\b[\\\\s\\\\S]*?<\\\\/" + tag + ">", "ig");
          var nodes = text.match(paired) || [];
          var single = new RegExp("<" + tag + "\\\\b[^>]*\\/?>", "ig");
          nodes = nodes.concat(text.match(single) || []);
          return nodes.filter(function(node) {
            if (id && __htmlAttr(node, "id") !== id) return false;
            if (cls) {
              var classes = (" " + __htmlAttr(node, "class") + " ").replace(/\\s+/g, " ");
              if (classes.indexOf(" " + cls + " ") < 0) return false;
            }
            if (attrName) {
              var attr = __htmlAttr(node, attrName);
              if (!attr) return false;
              if (attrValue !== null && attr !== attrValue) return false;
            }
            return true;
          });
        }
        function __removeHTMLNodeFromOwner(owner, node) {
          if (!owner || owner.html === undefined || owner.html === null) return;
          owner.html = __surgeryReplaceHTMLNode(owner.html, node, "", true);
        }
        // PR-B/056: value-model DOM mutation coherence. Element snapshots
        // freeze HTML at creation; every mutation below refreshes registered
        // snapshots sharing the owner (first occurrence; mirrors surgery).
        function __registerLiveElement(owner, getHTML, setHTML) {
          if (!owner) return;
          try {
            var live = owner.__liveElements;
            if (!live || !live.push) {
              Object.defineProperty(owner, "__liveElements", { value: [], enumerable: false, configurable: true, writable: true });
              live = owner.__liveElements;
            }
            live.push({ getHTML: getHTML, setHTML: setHTML });
          } catch (_) {}
        }
        function __broadcastOwnerMutation(owner, oldHTML, newHTML, replaceAll) {
          if (!owner) return;
          // Native CSS selections are bridged as objects. Normalize those
          // snapshots to their HTML before synchronizing sibling/ancestor
          // views; String(object) would be "[object Object]" and could erase
          // an entire live parent when the same marker appears in its value.
          var needle = __htmlNodeHTML(oldHTML);
          if (!needle) return;
          var live;
          try { live = owner.__liveElements; } catch (_) { return; }
          if (!live || !live.length) return;
          var replacement = String(newHTML === undefined || newHTML === null ? "" : newHTML);
          for (var i = 0; i < live.length; i++) {
            try {
              var current = __htmlNodeHTML(live[i].getHTML());
              var updated = __surgeryReplaceHTMLNode(current, oldHTML, replacement, replaceAll);
              if (updated !== current) live[i].setHTML(updated);
            } catch (_) {}
          }
        }
        function __surgeryReplaceFirst(text, oldHTML, newHTML) {
          var source = String(text);
          var needle = String(oldHTML);
          if (!needle) return source;
          var at = source.indexOf(needle);
          if (at < 0) return source;
          return source.slice(0, at) + String(newHTML) + source.slice(at + needle.length);
        }
        function __nativeElementTagName(node) {
          if (!__isNativeJsoupNode(node)) return "";
          var match = String(node.__html || "").match(/^\\s*<([a-zA-Z][\\w:-]*)\\b/);
          return match ? match[1] : "";
        }
        function __nativeElementStartMatches(openTag, node) {
          var actual = __htmlAttrs(openTag);
          var expected = node.__attrs || {};
          var identityKeys = Object.keys(expected).filter(function(key) {
            var lower = key.toLowerCase();
            return lower === "id" || lower === "class"
              || lower.indexOf("data-") === 0 || lower.indexOf("aria-") === 0;
          });
          if (!identityKeys.length) return true;
          return identityKeys.every(function(key) {
            if (actual[key] === undefined) return false;
            var actualValue = String(actual[key]).replace(/\\s+/g, " ").trim();
            var expectedValue = String(expected[key]).replace(/\\s+/g, " ").trim();
            return actualValue === expectedValue;
          });
        }
        function __nativeElementRangeEnd(source, openStart, openEnd, tagName) {
          var voidTags = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"];
          var opening = source.slice(openStart, openEnd).replace(/\\s+$/, "");
          if (voidTags.indexOf(tagName.toLowerCase()) >= 0 || opening.slice(-2) === "/>") return openEnd;
          var matcher = new RegExp("</?" + tagName + "\\\\b[^>]*>", "ig");
          matcher.lastIndex = openStart;
          var depth = 0;
          var match;
          while ((match = matcher.exec(source)) !== null) {
            if (match[0].slice(0, 2) === "</") depth--;
            else if (match[0].slice(-2) !== "/>") depth++;
            if (depth === 0) return matcher.lastIndex;
          }
          return openEnd;
        }
        function __nativeElementRanges(source, node) {
          var tagName = __nativeElementTagName(node);
          if (!tagName) return [];
          var matcher = new RegExp("<" + tagName + "\\\\b[^>]*>", "ig");
          var ranges = [];
          var match;
          while ((match = matcher.exec(source)) !== null) {
            if (!__nativeElementStartMatches(match[0], node)) continue;
            ranges.push({
              start: match.index,
              end: __nativeElementRangeEnd(source, match.index, matcher.lastIndex, tagName)
            });
          }
          return ranges;
        }
        function __surgeryReplaceHTMLNode(text, oldNode, newHTML, replaceAll) {
          var source = String(text);
          var needle = __htmlNodeHTML(oldNode);
          if (!needle) return source;
          var replacement = String(newHTML === undefined || newHTML === null ? "" : newHTML);
          if (replaceAll) {
            if (source.indexOf(needle) >= 0) return source.split(needle).join(replacement);
          } else {
            var exact = __surgeryReplaceFirst(source, needle, replacement);
            if (exact !== source) return exact;
          }
          if (!__isNativeJsoupNode(oldNode)) return source;
          var ranges = __nativeElementRanges(source, oldNode);
          if (!ranges.length) return source;
          if (!replaceAll) ranges = [ranges[0]];
          for (var index = ranges.length - 1; index >= 0; index--) {
            var range = ranges[index];
            source = source.slice(0, range.start) + replacement + source.slice(range.end);
          }
          return source;
        }
        function __jsoupEscapeText(text) {
          return String(text === undefined || text === null ? "" : text).split("&").join("&amp;").split("<").join("&lt;").split(">").join("&gt;");
        }
        function __jsoupSetText(html, text) {
          var source = __htmlNodeHTML(html);
          var openEnd = source.indexOf(">");
          if (openEnd < 0) return source;
          var openTag = source.slice(0, openEnd + 1);
          var tagMatch = openTag.match(/^<\\s*([A-Za-z][A-Za-z0-9:_-]*)\\b/);
          if (!tagMatch) return source;
          var tagName = String(tagMatch[1]);
          var close = source.toLowerCase().lastIndexOf("</" + tagName.toLowerCase());
          if (close < openEnd) return source;
          var closeEnd = source.indexOf(">", close);
          if (closeEnd < 0) return source;
          return openTag + __jsoupEscapeText(text) + source.slice(close);
        }
        function __jsoupSetAttr(html, name, attrValue) {
          var text = __htmlNodeHTML(html);
          var rawName = String(name || "");
          var safeName = "";
          for (var ni = 0; ni < rawName.length; ni++) {
            var nc = rawName.charCodeAt(ni);
            if ((nc >= 97 && nc <= 122) || (nc >= 65 && nc <= 90) || (nc >= 48 && nc <= 57) || nc === 45 || nc === 95 || nc === 58 || nc === 46) safeName += rawName.charAt(ni);
          }
          if (!safeName) return text;
          var safeValue = String(attrValue === undefined || attrValue === null ? "" : attrValue).split("&").join("&amp;").split('"').join("&quot;");
          var tagEnd = -1;
          var inSingle = false;
          var inDouble = false;
          for (var i = 0; i < text.length; i++) {
            var ch = text.charAt(i);
            if (ch === "'" && !inDouble) { inSingle = !inSingle; continue; }
            if (ch === '"' && !inSingle) { inDouble = !inDouble; continue; }
            if (ch === ">" && !inSingle && !inDouble) { tagEnd = i; break; }
          }
          if (text.charAt(0) !== "<" || tagEnd < 0) return text;
          var openTag = text.slice(0, tagEnd);
          var searchPos = 0;
          while (true) {
            var at = openTag.indexOf(safeName, searchPos);
            if (at < 0) break;
            var beforeCode = at === 0 ? 32 : openTag.charCodeAt(at - 1);
            var beforeIsSpace = beforeCode === 32 || beforeCode === 9 || beforeCode === 10 || beforeCode === 13 || beforeCode === 47;
            var afterPos = at + safeName.length;
            var afterCode = afterPos >= openTag.length ? 62 : openTag.charCodeAt(afterPos);
            var afterIsBoundary = afterPos >= openTag.length || afterCode === 61 || afterCode === 32 || afterCode === 9 || afterCode === 10 || afterCode === 13 || afterCode === 47;
            if (beforeIsSpace && afterIsBoundary) {
              var cursor = afterPos;
              while (cursor < openTag.length) {
                var spaceCode = openTag.charCodeAt(cursor);
                if (spaceCode !== 32 && spaceCode !== 9 && spaceCode !== 10 && spaceCode !== 13) break;
                cursor++;
              }
              var spanEnd = cursor;
              if (openTag.charAt(cursor) === "=") {
                cursor++;
                while (cursor < openTag.length) {
                  var spaceCode2 = openTag.charCodeAt(cursor);
                  if (spaceCode2 !== 32 && spaceCode2 !== 9 && spaceCode2 !== 10 && spaceCode2 !== 13) break;
                  cursor++;
                }
                var quoteChar = openTag.charAt(cursor);
                if (quoteChar === '"' || quoteChar === "'") {
                  var closeAt = openTag.indexOf(quoteChar, cursor + 1);
                  spanEnd = closeAt >= 0 ? closeAt + 1 : openTag.length;
                } else {
                  spanEnd = cursor;
                  while (spanEnd < openTag.length) {
                    var tokenCode = openTag.charCodeAt(spanEnd);
                    if (tokenCode === 32 || tokenCode === 9 || tokenCode === 10 || tokenCode === 13 || tokenCode === 47) break;
                    spanEnd++;
                  }
                }
              }
              var quoteCharCode = String.fromCharCode(34);
              return openTag.slice(0, at) + safeName + "=" + quoteCharCode + safeValue + quoteCharCode + openTag.slice(spanEnd) + text.slice(tagEnd);
            }
            searchPos = at + 1;
          }
          var quoteCharCode = String.fromCharCode(34);
          return openTag + " " + safeName + "=" + quoteCharCode + safeValue + quoteCharCode + text.slice(tagEnd);
        }
        function __jsoupAppendInner(html, childHTML) {
          var text = String(html || "");
          var child = String(childHTML === undefined || childHTML === null ? "" : childHTML);
          var at = text.lastIndexOf("</");
          if (at >= 0) {
            var gt = text.indexOf(">", at + 2);
            if (gt >= 0) {
              var blank = true;
              for (var bi = gt + 1; bi < text.length; bi++) {
                var bc = text.charCodeAt(bi);
                if (bc !== 32 && bc !== 9 && bc !== 10 && bc !== 13) { blank = false; break; }
              }
              if (blank) return text.slice(0, at) + child + text.slice(at);
            }
          }
          return text + child;
        }
        function __ancestorNodes(owner, node) {
          if (!owner || owner.html === undefined || owner.html === null) return [];
          var nodeHTML = __htmlNodeHTML(node);
          if (!nodeHTML) return [];
          var html = String(owner.html || "");
          var output = [];
          var seen = {};
          var paired = /<([a-zA-Z][\\w:-]*)\\b[^>]*>/g;
          var match;
          while ((match = paired.exec(html)) !== null) {
            var closePattern = new RegExp("<\\\\/" + String(match[1]).replace(/[.*+?^${}()|[\\]\\\\]/g, "\\\\$&") + "\\\\s*>", "ig");
            closePattern.lastIndex = paired.lastIndex;
            var close = closePattern.exec(html);
            if (!close) continue;
            var candidate = html.slice(match.index, close.index + close[0].length);
            if (candidate === nodeHTML || candidate.indexOf(nodeHTML) < 0) continue;
            if (!seen[candidate]) {
              seen[candidate] = true;
              output.push(candidate);
            }
          }
          output.sort(function(a, b) { return a.length - b.length; });
          return output;
        }
        function __jsoupElement(html, owner, detachedOwner) {
          var value = html || "";
          function __currentValue() {
            if (detachedOwner && detachedOwner.html !== undefined && detachedOwner.html !== null) {
              return String(detachedOwner.html || "");
            }
            return value;
          }
          function __writeElementHTML(newHTML) {
            if (detachedOwner) { detachedOwner.html = newHTML; }
            else { value = newHTML; }
          }
          function __commitElementHTML(oldHTML, newHTML) {
            if (oldHTML === newHTML) return;
            var needle = __htmlNodeHTML(oldHTML);
            var target = detachedOwner || owner;
            if (!target || target.html === undefined || target.html === null || !needle) {
              __writeElementHTML(newHTML);
              return;
            }
            target.html = __surgeryReplaceHTMLNode(target.html, oldHTML, newHTML, false);
            __broadcastOwnerMutation(target, oldHTML, newHTML, false);
          }
          __registerLiveElement(detachedOwner || owner, __currentValue, __writeElementHTML);
          var element = {
            __legadoJavaElement: true,
            backend: "css",
            attr: function(name, attrValue) {
              if (attrValue === undefined) return __htmlAttr(__currentValue(), name);
              var current = __currentValue();
              __commitElementHTML(current, __jsoupSetAttr(current, name, attrValue));
              return this;
            },
            hasClass: function(className) {
              var expected = String(className === undefined || className === null ? "" : className);
              var classes = String(__htmlAttr(__currentValue(), "class") || "").split(/\\s+/);
              for (var classIndex = 0; classIndex < classes.length; classIndex++) {
                if (classes[classIndex] === expected) return true;
              }
              return false;
            },
            id: function() { return __htmlAttr(__currentValue(), "id"); },
            tagName: function() {
              var match = __htmlNodeHTML(__currentValue()).match(/^<\\s*([A-Za-z][A-Za-z0-9:_-]*)\\b/);
              return match ? String(match[1]).toLowerCase() : "";
            },
            text: function(textValue) {
              if (arguments.length === 0) return __htmlText(__currentValue());
              var current = __currentValue();
              __commitElementHTML(current, __jsoupSetText(current, textValue));
              return this;
            },
            ownText: function() { return __htmlText(__currentValue()); },
            html: function() { return __htmlNodeHTML(__currentValue()); },
            outerHtml: function() { return __htmlNodeHTML(__currentValue()); },
            attributes: function() { return __htmlAttributeList(__currentValue()); },
            clone: function() {
              var cloneOwner = { html: __htmlNodeHTML(__currentValue()) };
              return __jsoupElement(cloneOwner.html, cloneOwner, cloneOwner);
            },
            select: function(selector) { return __wrapJsoupElements(__htmlSelect(__currentValue(), selector), detachedOwner || owner); },
            selectFirst: function(selector) { return this.select(selector).first(); },
            parents: function() { return __wrapJsoupElements(__ancestorNodes(owner, __currentValue()), owner); },
            remove: function() {
              var removedHTML = __currentValue();
              __removeHTMLNodeFromOwner(owner, removedHTML);
              if (detachedOwner) detachedOwner.html = "";
              value = "";
              __broadcastOwnerMutation(detachedOwner || owner, removedHTML, "", true);
              return this;
            },
            appendChild: function(child) {
              var current = __currentValue();
              var childHTML = (child && typeof child.outerHtml === "function") ? child.outerHtml() : String(child === undefined || child === null ? "" : child);
              __commitElementHTML(current, __jsoupAppendInner(current, childHTML));
              return this;
            },
            appendText: function(text) {
              var current = __currentValue();
              __commitElementHTML(current, __jsoupAppendInner(current, __jsoupEscapeText(text)));
              return this;
            },
            replaceWith: function(node) {
              var current = __currentValue();
              var replacement = (node && typeof node.outerHtml === "function") ? node.outerHtml() : String(node === undefined || node === null ? "" : node);
              __commitElementHTML(current, replacement);
            },
            toString: function() { return __htmlNodeHTML(__currentValue()); },
            valueOf: function() { return __htmlNodeHTML(__currentValue()); }
          };
          try {
            Object.defineProperty(element, "outerHTML", {
              enumerable: true,
              configurable: true,
              get: function() { return __htmlNodeHTML(__currentValue()); }
            });
          } catch (_) { element.outerHTML = __htmlNodeHTML(__currentValue()); }
          return element;
        }
        function __wrapJsoupElements(nodes, owner, view) {
          var list = Array.isArray(nodes) ? nodes : [];
          view = view || null;
          var nullWhenEmpty = !!(view && view.nullWhenEmpty);
          function syncIndexes(elements) {
            for (var oldIndex = 0; oldIndex < elements.length; oldIndex++) delete elements[oldIndex];
            for (var elementIndex = 0; elementIndex < list.length; elementIndex++) {
              elements[elementIndex] = __jsoupElement(list[elementIndex], owner);
            }
            elements.length = list.length;
          }
          function removeAt(index) {
            var targetIndex = __normalizedIndex(index, list.length);
            if (targetIndex < 0 || targetIndex >= list.length) return null;
            var removed = list[targetIndex];
            __removeHTMLNodeFromOwner(owner, removed);
            __broadcastOwnerMutation(owner, removed, "", true);
            list.splice(targetIndex, 1);
            if (view && view.parentList) {
              var parentIndex = view.parentList.indexOf(removed);
              if (parentIndex >= 0) view.parentList.splice(parentIndex, 1);
            }
            return removed;
          }
          function clearAll() {
            for (var i = 0; i < list.length; i++) {
              __removeHTMLNodeFromOwner(owner, list[i]);
              __broadcastOwnerMutation(owner, list[i], "", true);
            }
            if (view && view.parentList) {
              var start = __normalizedIndex(view.start, view.parentList.length);
              var end = __normalizedIndex(view.end, view.parentList.length);
              view.parentList.splice(start, Math.max(end - start, 0));
            }
            list.length = 0;
          }
          var elements = {
            __legadoJavaElementCollection: true,
            __legadoJavaElementBackend: "css",
            first: function() { return list.length ? __jsoupElement(list[0], owner) : (nullWhenEmpty ? null : __jsoupElement("", owner)); },
            last: function() { return list.length ? __jsoupElement(list[list.length - 1], owner) : (nullWhenEmpty ? null : __jsoupElement("", owner)); },
            get: function(index) { return __jsoupElement(list[Number(index) || 0] || "", owner); },
            size: function() { return list.length; },
            toArray: function() { return list.map(function(node) { return __jsoupElement(node, owner); }); },
            // jsoup Elements.hasClass：任意一个元素带这个 class 就是 true（单元素包装上本来就有，
            // 集合上漏了，真实书源 `result.select('img').hasClass('x')` 会直接抛 TypeError）。
            hasClass: function(className) {
              for (var hasClassIndex = 0; hasClassIndex < list.length; hasClassIndex++) {
                var candidate = __jsoupElement(list[hasClassIndex], owner);
                if (candidate && typeof candidate.hasClass === "function" && candidate.hasClass(className)) {
                  return true;
                }
              }
              return false;
            },
            // java.lang.Iterable.forEach(Consumer): Rhino adapts the script function, which only receives the element.
            forEach: function(consumer) {
              if (typeof consumer !== "function") return;
              var snapshot = list.slice();
              for (var forEachIndex = 0; forEachIndex < snapshot.length; forEachIndex++) {
                consumer(__jsoupElement(snapshot[forEachIndex], owner));
              }
            },
            isEmpty: function() { return list.length === 0; },
            id: function() { return list.length ? __htmlAttr(list[0], "id") : ""; },
            text: function() {
              var out = "";
              for (var i = 0; i < list.length; i++) {
                var itemText = __htmlText(list[i]);
                if (out.length !== 0) out += " ";
                out += itemText;
              }
              return out;
            },
            html: function() { return list.map(function(node) { return __htmlNodeHTML(node); }).join(""); },
            outerHtml: function() { return list.map(function(node) { return __htmlNodeHTML(node); }).join(""); },
            attr: function(name) { return list.length ? __htmlAttr(list[0], name) : ""; },
            attributes: function() { return list.length ? __htmlAttributeList(list[0]) : __wrapJavaList([]); },
            eachText: function() { return __wrapJavaList(list.map(function(node) { return __htmlText(node); }).filter(function(text) { return text.trim().length > 0; })); },
            clone: function() {
              var clonedList = list.map(function(node) { return __htmlNodeHTML(node); });
              return __wrapJsoupElements(clonedList, { html: clonedList.join("") });
            },
            select: function(selector) {
              var output = [];
              for (var i = 0; i < list.length; i++) output = output.concat(__htmlSelect(list[i], selector));
              return __wrapJsoupElements(output, owner, nullWhenEmpty ? { nullWhenEmpty: true } : null);
            },
            selectFirst: function(selector) { return this.select(selector).first(); },
            eq: function(index) {
              var targetIndex = __normalizedIndex(index, list.length);
              return __wrapJsoupElements(targetIndex < list.length ? [list[targetIndex]] : [], owner);
            },
            subList: function(from, to) {
              var start = __normalizedIndex(from, list.length);
              var end = to === undefined || to === null ? list.length : __normalizedIndex(to, list.length);
              if (end < start) end = start;
              return __wrapJsoupElements(list.slice(start, end), owner, { parentList: list, start: start, end: end });
            },
            clear: function() {
              clearAll();
              syncIndexes(this);
            },
            add: function(element) {
              list.push(__htmlNodeHTML(element));
              syncIndexes(this);
              return true;
            },
            addAll: function(elementsToAdd) {
              var items = elementsToAdd && elementsToAdd.__jsoupItems;
              if (!items && Array.isArray(elementsToAdd)) items = elementsToAdd;
              if (!items && elementsToAdd && typeof elementsToAdd[Symbol.iterator] === "function") {
                items = [];
                var iterator = elementsToAdd[Symbol.iterator]();
                var step;
                while (!(step = iterator.next()).done) items.push(step.value);
              }
              if (!items && elementsToAdd && typeof elementsToAdd.iterator === "function") {
                var javaIterator = elementsToAdd.iterator();
                items = [];
                while (javaIterator.hasNext()) items.push(javaIterator.next());
              }
              items = items || [];
              var initialSize = list.length;
              for (var addIndex = 0; addIndex < items.length; addIndex++) list.push(__htmlNodeHTML(items[addIndex]));
              syncIndexes(this);
              return list.length !== initialSize;
            },
            iterator: function() {
              var iteratorIndex = 0;
              return {
                hasNext: function() { return iteratorIndex < list.length; },
                next: function() {
                  if (iteratorIndex >= list.length) return null;
                  return __jsoupElement(list[iteratorIndex++], owner);
                }
              };
            },
            remove: function(index) {
              if (index === undefined || index === null) {
                clearAll();
              } else {
                var targetIndex = -1;
                if (typeof index === "number" || (typeof index === "string" && /^-?\\d+$/.test(index))) {
                  targetIndex = __normalizedIndex(index, list.length);
                } else {
                  var needle = __htmlNodeHTML(index);
                  for (var r = 0; r < list.length; r++) {
                    if (__htmlNodeHTML(list[r]) === needle) {
                      targetIndex = r;
                      break;
                    }
                  }
                }
                if (targetIndex >= 0) removeAt(targetIndex);
              }
              return this;
            },
            contains: function(element) {
              var needle = __htmlNodeHTML(element);
              return list.some(function(node) { return __htmlNodeHTML(node) === needle; });
            },
            toString: function() { return list.map(function(node) { return __htmlNodeHTML(node); }).join(""); },
            valueOf: function() { return list.map(function(node) { return __htmlNodeHTML(node); }).join(""); }
          };
          Object.defineProperty(elements, "__jsoupItems", { value: list, enumerable: false, configurable: true });
          syncIndexes(elements);
          try {
            Object.defineProperty(elements, "__legadoJavaElementItems", {
              enumerable: true,
              configurable: true,
              get: function() {
                return list.map(function(node) {
                  return {
                    __legadoJavaElement: true,
                    backend: "css",
                    outerHTML: __htmlNodeHTML(node)
                  };
                });
              }
            });
          } catch (_) {
            elements.__legadoJavaElementItems = list.map(function(node) {
              return { __legadoJavaElement: true, backend: "css", outerHTML: __htmlNodeHTML(node) };
            });
          }
          if (typeof Symbol !== "undefined" && Symbol.iterator) {
            try {
              Object.defineProperty(elements, Symbol.iterator, {
                enumerable: false,
                configurable: true,
                value: function() {
                  var iteratorIndex = 0;
                  return {
                    next: function() {
                      if (iteratorIndex >= list.length) return { done: true };
                      return { value: __jsoupElement(list[iteratorIndex++], owner), done: false };
                    }
                  };
                }
              });
            } catch (_) {}
          }
          // Rhino 里 `for (i in elements)` 只给下标（Elements extends ArrayList）。这里的方法和标记默认可枚举，
          // 书源写 `for (i in $) $[i].select(...)` 会枚举到 first/select/__legadoJavaElementCollection，
          // 抛 TypeError（起点中文网目录）。除下标外全部改成不可枚举；交回 Swift 时由 __legadoExportForSwift
          // 还原成原来的带标记对象，Swift 侧拿到的结构不变。
          Object.getOwnPropertyNames(elements).forEach(function(key) {
            if (/^\\d+$/.test(key)) return;
            var descriptor = Object.getOwnPropertyDescriptor(elements, key);
            if (!descriptor || !descriptor.enumerable || !descriptor.configurable) return;
            descriptor.enumerable = false;
            try { Object.defineProperty(elements, key, descriptor); } catch (_) {}
          });
          __legadoPublicGlobal.__legadoJsoupElementsCreated = true;
          return elements;
        }
        // 把仍是活包装的 jsoup Elements（含嵌在数组/普通对象里的）换回旧的可枚举标记对象：
        // 与改成不可枚举之前 JavaScriptCore toObject() 得到的键完全一样（下标 + 标记 + 条目）。
        // 只在本次求值创建过 Elements 时由 JSRuntime 调用，其他结果原样交回。
        Object.defineProperty(__legadoPublicGlobal, "__legadoExportForSwift", {
          enumerable: false,
          configurable: true,
          writable: true,
          value: function(value) {
            var seen = [];
            function containsElements(v, depth) {
              if (!v || typeof v !== "object" || depth > 24 || seen.indexOf(v) >= 0) return false;
              if (v.__jsoupItems && v.__legadoJavaElementCollection === true) return true;
              seen.push(v);
              if (Array.isArray(v)) {
                for (var i = 0; i < v.length; i++) if (containsElements(v[i], depth + 1)) return true;
                return false;
              }
              if (Object.getPrototypeOf(v) !== Object.prototype) return false;
              for (var key in v) if (containsElements(v[key], depth + 1)) return true;
              return false;
            }
            function exported(v, depth) {
              if (!v || typeof v !== "object" || depth > 24) return v;
              if (v.__jsoupItems && v.__legadoJavaElementCollection === true) {
                var plain = {};
                for (var index = 0; index < v.length; index++) plain[index] = v[index];
                plain.__legadoJavaElementCollection = true;
                plain.__legadoJavaElementBackend = v.__legadoJavaElementBackend;
                plain.length = v.length;
                plain.__legadoJavaElementItems = v.__legadoJavaElementItems;
                return plain;
              }
              if (Array.isArray(v)) return v.map(function(item) { return exported(item, depth + 1); });
              if (Object.getPrototypeOf(v) !== Object.prototype) return v;
              var copy = {};
              for (var key in v) copy[key] = exported(v[key], depth + 1);
              return copy;
            }
            return containsElements(value, 0) ? exported(value, 0) : value;
          }
        });
        if (result && typeof result === "object"
            && Array.isArray(result.__legadoJsoupElements)) {
          var __legadoElementHTML = result.__legadoJsoupElements;
          var __legadoElementOwner = {
            html: String(result.__legadoJsoupOwnerHTML || __legadoElementHTML.join(""))
          };
          result = __wrapJsoupElements(__legadoElementHTML, __legadoElementOwner);
          __legadoInitialResult = result;
        }
        function __jsoupDocument(html) {
          var document = { html: String(html === undefined || html === null ? "" : html) };
          return {
            select: function(selector) { return __wrapJsoupElements(__htmlSelect(document.html, selector), document); },
            selectFirst: function(selector) { return this.select(selector).first(); },
            body: function() {
              return {
                child: function(index) {
                  var children = __htmlSelect(document.html, "body > *");
                  var childIndex = Number(index);
                  return childIndex >= 0 && childIndex < children.length
                    ? __jsoupElement(children[Math.trunc(childIndex)], document)
                    : null;
                }
              };
            },
            text: function() { return _nativeJsoupDocumentText(document.html); },
            html: function() { return document.html; },
            toString: function() { return document.html; },
            valueOf: function() { return document.html; }
          };
        }
        var org = {
          jsoup: {
            Jsoup: {
              parse: function(html) {
                var document = __jsoupDocument(html);
                document.createElement = function(tag) {
                    var tagName = String(tag || "").trim().toLowerCase();
                    var valid = tagName.length > 0;
                    if (valid) {
                      var firstCode = tagName.charCodeAt(0);
                      valid = firstCode >= 97 && firstCode <= 122;
                      for (var ci = 1; valid && ci < tagName.length; ci++) {
                        var code = tagName.charCodeAt(ci);
                        if (!((code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code === 45 || code === 95 || code === 58)) valid = false;
                      }
                    }
                    if (!valid) return __jsoupElement("", { html: "" }, { html: "" });
                    var voids = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"];
                    var initial = voids.indexOf(tagName) >= 0 ? "<" + tagName + ">" : "<" + tagName + "></" + tagName + ">";
                    var store = { html: initial };
                    return __jsoupElement(initial, store, store);
                };
                return document;
              },
              parseBodyFragment: function(html) {
                return __jsoupDocument(html);
              }
            }
          }
        };
        if (typeof Packages !== "object" || Packages === null) {
          var Packages = {};
        }
        function __legadoPackageNode(name) {
          return {
            __packageName: name,
            toString: function() { return name; },
            valueOf: function() { return name; }
          };
        }
        function __attachLegadoPackageIdentity(target, name) {
          if (!target || (typeof target !== "object" && typeof target !== "function")) return target;
          Object.defineProperties(target, {
            __packageName: { value: name, enumerable: false, configurable: true, writable: true },
            toString: { value: function() { return name; }, enumerable: false, configurable: true, writable: true },
            valueOf: { value: function() { return name; }, enumerable: false, configurable: true, writable: true }
          });
          return target;
        }
        function __ensurePackagePath(path) {
          var parts = String(path || "").split(".");
          var current = Packages;
          var prefix = "";
          for (var i = 0; i < parts.length; i++) {
            if (!parts[i]) continue;
            prefix = prefix ? prefix + "." + parts[i] : parts[i];
            if (!current[parts[i]] || (typeof current[parts[i]] !== "object" && typeof current[parts[i]] !== "function")) {
              current[parts[i]] = __legadoPackageNode(prefix);
            }
            current = current[parts[i]];
          }
          return current;
        }
        [
          "okhttp3",
          "okhttp3.OkHttpClient",
          "okhttp3.Request",
          "okhttp3.FormBody",
          "okhttp3.MediaType",
          "okhttp3.RequestBody",
          "android.os",
          "android.os.Build",
          "android.os.Build.VERSION",
          "java",
          "java.lang",
          "java.lang.String",
          "java.lang.System",
          "java.util",
          "java.util.HashMap",
          "java.util.concurrent",
          "java.util.concurrent.locks",
          "java.util.concurrent.locks.ReentrantLock",
          "java.net",
          "java.io",
          "java.util",
          "java.security",
          "java.security.interfaces",
          "java.security.spec",
          "javax.crypto",
          "javax.crypto.spec",
          "android.util",
          "android.util.Base64",
          "android.text",
          "cn.hutool.core.util",
          "cn.hutool.core.util.StrUtil",
          "cn.hutool.core.util.ZipUtil",
          "cn.hutool.core.codec",
          "cn.hutool.core.codec.Base64",
          "cn.hutool.crypto.digest",
          "cn.hutool.crypto.digest.DigestUtil",
          "cn.hutool.crypto.symmetric",
          "cn.hutool.crypto.asymmetric",
          "cn.hutool.crypto.asymmetric.Sign",
          "cn.hutool.crypto.asymmetric.AsymmetricCrypto",
          "io.legado.app.help.crypto",
          "io.legado.app.help.http",
          "io.legado.app.help.http.StrResponse",
          "io.legado.app.help.crypto.Sign",
          "io.legado.app.help.crypto.AsymmetricCrypto",
          "org",
          "org.jsoup",
          "org.jsoup.Jsoup",
          "org.jsoup.select",
          "org.jsoup.select.Elements",
          "org.jsoup.parser",
          "org.jsoup.parser.Parser"
        ].forEach(__ensurePackagePath);

        // The Android runtime exposes a small set of Java classes to source
        // scripts. JavaScriptCore cannot construct the placeholder package
        // nodes above, so provide compatible wrappers for the classes that
        // occur frequently in imported Legado sources.
        if (String.prototype.getBytes === undefined) {
          Object.defineProperty(String.prototype, "getBytes", {
            value: function(charset) {
              return _nativeStrToBytes(this.toString(), charset || "UTF-8");
            },
            writable: true,
            configurable: true,
            enumerable: false
          });
        }
        function __legadoCharsetName(charset) {
          if (charset === undefined || charset === null) return "UTF-8";
          if (typeof charset === "object") {
            if (typeof charset.name === "function") return String(charset.name() || "UTF-8");
            if (typeof charset.name === "string") return charset.name || "UTF-8";
          }
          return String(charset || "UTF-8");
        }
        function __legadoJavaString(value, arg1, arg2, arg3) {
          var text;
          if (Array.isArray(value) || (typeof ArrayBuffer !== "undefined" && ArrayBuffer.isView && ArrayBuffer.isView(value))) {
            var bytes = Array.prototype.slice.call(value);
            var charset = "UTF-8";
            if (arguments.length >= 3 && typeof arg1 === "number" && typeof arg2 === "number") {
              var offset = Math.max(0, arg1 | 0);
              var count = Math.max(0, arg2 | 0);
              bytes = bytes.slice(offset, offset + count);
              if (arguments.length >= 4 && arg3 !== undefined && arg3 !== null) {
                charset = __legadoCharsetName(arg3);
              }
            } else if (arguments.length >= 2 && arg1 !== undefined && arg1 !== null) {
              charset = __legadoCharsetName(arg1);
            }
            text = _nativeBytesToStr(bytes, charset);
          } else {
            text = String(value === undefined || value === null ? "" : value);
          }
          if (this instanceof __legadoJavaString) {
            var s = new String(text);
            s.getBytes = function(charset) { return _nativeStrToBytes(text, __legadoCharsetName(charset)); };
            s.toString = function() { return text; };
            s.valueOf = function() { return text; };
            return s;
          }
          return text;
        }
        __legadoJavaString.valueOf = function(value) {
          if (Array.isArray(value)) {
            return _nativeBytesToStr(value, "UTF-8");
          }
          return String(value === undefined || value === null ? "" : value);
        };
        __legadoJavaString.__packageName = "java.lang.String";
        Packages.java.lang.String = __legadoJavaString;
        Packages.java.lang.Thread = {
          __packageName: "java.lang.Thread",
          sleep: function(ms) {
            var duration = Number(ms);
            if (!isFinite(duration) || duration <= 0) return true;
            if (typeof _nativeThreadSleep === "function") {
              return _nativeThreadSleep(duration);
            }
            return true;
          }
        };
        Packages.java.lang.System = {
          __packageName: "java.lang.System",
          nanoTime: function() { return _nativeSystemNanoTime(); },
          currentTimeMillis: function() { return Date.now(); },
          arraycopy: function(src, srcPos, dst, dstPos, count) {
            if (src == null || dst == null) throw new Error("java.lang.NullPointerException");
            if (!Array.isArray(src) || !Array.isArray(dst)) throw new Error("java.lang.ArrayStoreException");
            if (![srcPos, dstPos, count].every(Number.isSafeInteger) ||
                srcPos < 0 || dstPos < 0 || count < 0 ||
                srcPos + count > src.length || dstPos + count > dst.length) {
              throw new Error("java.lang.ArrayIndexOutOfBoundsException");
            }
            var values = src.slice(srcPos, srcPos + count);
            for (var i = 0; i < count; i++) dst[dstPos + i] = values[i];
          }
        };
        Packages.android.os.Build = {
          __packageName: "android.os.Build",
          BRAND: "google",
          MODEL: "Pixel 7",
          MANUFACTURER: "Google",
          DEVICE: "panther",
          PRODUCT: "panther",
          HARDWARE: "panther",
          BOARD: "panther",
          DISPLAY: "UP1A.231005.007",
          ID: "UP1A.231005.007",
          TAGS: "release-keys",
          TYPE: "user",
          USER: "android-build",
          HOST: "abfarm-release",
          FINGERPRINT: "google/panther/panther:14/UP1A.231005.007/10754064:user/release-keys",
          VERSION: {
            __packageName: "android.os.Build.VERSION",
            SDK: "34",
            SDK_INT: 34,
            RELEASE: "14",
            CODENAME: "REL",
            INCREMENTAL: "10754064"
          }
        };
        Packages.java.util.HashMap = function(initial) {
          var target = {};
          var backing = Object.create(null);
          function defineHidden(name, fn) {
            Object.defineProperty(target, name, {
              value: fn,
              enumerable: false,
              configurable: true,
              writable: true
            });
          }
          function putEntry(key, value) {
            var k = String(key === undefined || key === null ? "" : key);
            backing[k] = value;
            if (!Object.prototype.hasOwnProperty.call(target, k) || Object.getOwnPropertyDescriptor(target, k).enumerable) {
              target[k] = value;
            }
          }
          defineHidden("__legadoHashMap", function() { return true; });
          defineHidden("__legadoToPlainObject", function() {
            var copy = {};
            var keys = Object.keys(backing);
            for (var i = 0; i < keys.length; i++) copy[keys[i]] = backing[keys[i]];
            return copy;
          });
          defineHidden("put", function(key, value) {
            var k = String(key === undefined || key === null ? "" : key);
            var prev = Object.prototype.hasOwnProperty.call(backing, k) ? backing[k] : null;
            putEntry(k, value);
            return prev;
          });
          defineHidden("get", function(key) {
            var k = String(key === undefined || key === null ? "" : key);
            return Object.prototype.hasOwnProperty.call(backing, k) ? backing[k] : null;
          });
          defineHidden("getOrDefault", function(key, fallback) {
            var k = String(key === undefined || key === null ? "" : key);
            return Object.prototype.hasOwnProperty.call(backing, k) ? backing[k] : fallback;
          });
          defineHidden("containsKey", function(key) {
            var k = String(key === undefined || key === null ? "" : key);
            return Object.prototype.hasOwnProperty.call(backing, k);
          });
          defineHidden("containsValue", function(value) {
            var keys = Object.keys(backing);
            for (var i = 0; i < keys.length; i++) {
              if (backing[keys[i]] === value) return true;
            }
            return false;
          });
          defineHidden("remove", function(key) {
            var k = String(key === undefined || key === null ? "" : key);
            var prev = Object.prototype.hasOwnProperty.call(backing, k) ? backing[k] : null;
            delete backing[k];
            if (Object.prototype.hasOwnProperty.call(target, k) && Object.getOwnPropertyDescriptor(target, k).enumerable) {
              delete target[k];
            }
            return prev;
          });
          defineHidden("clear", function() {
            var keys = Object.keys(backing);
            for (var i = 0; i < keys.length; i++) {
              var k = keys[i];
              delete backing[k];
              if (Object.prototype.hasOwnProperty.call(target, k) && Object.getOwnPropertyDescriptor(target, k).enumerable) {
                delete target[k];
              }
            }
          });
          defineHidden("size", function() { return Object.keys(backing).length; });
          defineHidden("isEmpty", function() { return Object.keys(backing).length === 0; });
          defineHidden("keySet", function() {
            var keys = Object.keys(backing);
            Object.defineProperty(keys, "toArray", { value: function() { return this.slice(); }, enumerable: false });
            Object.defineProperty(keys, "size", { value: function() { return this.length; }, enumerable: false });
            return keys;
          });
          defineHidden("values", function() {
            var keys = Object.keys(backing);
            var vals = [];
            for (var i = 0; i < keys.length; i++) vals.push(backing[keys[i]]);
            Object.defineProperty(vals, "toArray", { value: function() { return this.slice(); }, enumerable: false });
            Object.defineProperty(vals, "size", { value: function() { return this.length; }, enumerable: false });
            return vals;
          });
          defineHidden("entrySet", function() {
            var keys = Object.keys(backing);
            var list = [];
            for (var i = 0; i < keys.length; i++) {
              (function(k, v) {
                list.push({
                  key: k,
                  value: v,
                  getKey: function() { return k; },
                  getValue: function() { return v; }
                });
              })(keys[i], backing[keys[i]]);
            }
            Object.defineProperty(list, "toArray", { value: function() { return this.slice(); }, enumerable: false });
            Object.defineProperty(list, "size", { value: function() { return this.length; }, enumerable: false });
            return list;
          });
          defineHidden("putAll", function(other) {
            if (!other || typeof other !== "object") return;
            var sourceObj = typeof other.__legadoToPlainObject === "function" ? other.__legadoToPlainObject() : other;
            for (var k in sourceObj) {
              if (Object.prototype.hasOwnProperty.call(sourceObj, k)) putEntry(k, sourceObj[k]);
            }
          });
          defineHidden("forEach", function(cb) {
            if (typeof cb !== "function") return;
            var keys = Object.keys(backing);
            for (var i = 0; i < keys.length; i++) cb(keys[i], backing[keys[i]]);
          });
          defineHidden("toString", function() { return JSON.stringify(target); });
          if (initial && typeof initial === "object") target.putAll(initial);
          return target;
        };
        Packages.java.util.HashMap.__packageName = "java.util.HashMap";
        Packages.java.util.UUID = { __packageName: "java.util.UUID", randomUUID: function() { return _nativeRandomUUID(); } };
        // java.util.Base64 — Java 8 standard library Base64 (used by 七猫 and other sources via JavaImporter)
        // API: Base64.getDecoder().decode(string) -> byte[]
        //      Base64.getEncoder().encodeToString(byte[]) -> string
        Packages.java.util.Base64 = {
          __packageName: "java.util.Base64",
          getDecoder: function() {
            return {
              decode: function(value) {
                // Input may be String or byte[]. Normalise to string then decode.
                var s = (value === undefined || value === null) ? "" : String(value);
                return _nativeBase64DecodeToByteArray(s, 0);
              }
            };
          },
          getUrlDecoder: function() {
            return {
              decode: function(value) {
                var s = (value === undefined || value === null) ? "" : String(value);
                // Android URL_SAFE flag = 8
                return _nativeBase64DecodeToByteArray(s, 8);
              }
            };
          },
          getEncoder: function() {
            return {
              encodeToString: function(bytes) {
                if (Array.isArray(bytes)) return _nativeBase64EncodeBytes(bytes, 2); // NO_WRAP
                return _nativeBase64Encode(String(bytes === undefined || bytes === null ? "" : bytes), 2);
              },
              encode: function(bytes) {
                var encoded = this.encodeToString(bytes);
                return _nativeStrToBytes(encoded, "UTF-8");
              }
            };
          },
          getMimeEncoder: function() { return Packages.java.util.Base64.getEncoder(); },
          getMimeDecoder: function() { return Packages.java.util.Base64.getDecoder(); },
        };
        // java.util.Arrays — subset needed by javax.crypto consumers (copyOfRange)
        Packages.java.util.Arrays = {
          __packageName: "java.util.Arrays",
          copyOfRange: function(src, from, to) {
            if (!src || !Array.isArray(src)) return [];
            var end = Math.min(Number(to), src.length);
            var result = [];
            for (var i = Number(from); i < end; i++) result.push(src[i]);
            return result;
          },
          copyOf: function(src, newLength) {
            if (!src || !Array.isArray(src)) return [];
            var result = [];
            for (var i = 0; i < Number(newLength); i++) result.push(i < src.length ? src[i] : 0);
            return result;
          }
        };
        // java.security.MessageDigest — standard Java MessageDigest facade
        Packages.java.security = Packages.java.security || {};
        Packages.java.security.MessageDigest = {
          __packageName: "java.security.MessageDigest",
          getInstance: function(algorithm) {
            var algo = String(algorithm || "").trim().toUpperCase();
            var validAlgos = ["MD5", "SHA1", "SHA-1", "SHA256", "SHA-256", "SHA224", "SHA-224", "SHA384", "SHA-384", "SHA512", "SHA-512"];
            if (validAlgos.indexOf(algo) === -1) {
              throw new Error("java.security.NoSuchAlgorithmException: " + algorithm + " MessageDigest not available");
            }
            var buffer = [];
            function _validateJavaByteArray(input) {
              if (input === null || input === undefined) {
                throw new Error("java.lang.NullPointerException");
              }
              var isArray = Array.isArray(input) || (typeof ArrayBuffer !== "undefined" && ArrayBuffer.isView && ArrayBuffer.isView(input));
              if (!isArray) {
                throw new Error("org.mozilla.javascript.EvaluatorException: Cannot convert " + input + " to byte[]");
              }
              for (var i = 0; i < input.length; i++) {
                var v = input[i];
                if (typeof v !== "number" || !Number.isInteger(v) || v < -128 || v > 127) {
                  throw new Error("org.mozilla.javascript.EvaluatorException: Cannot convert org.mozilla.javascript.NativeArray to byte[]");
                }
              }
              return input;
            }
            return {
              __packageName: "java.security.MessageDigest",
              algorithm: algorithm,
              update: function(input) {
                var validated = _validateJavaByteArray(input);
                for (var i = 0; i < validated.length; i++) {
                  buffer.push(validated[i]);
                }
              },
              digest: function(input) {
                if (input !== undefined && input !== null) {
                  this.update(input);
                }
                var currentBuffer = buffer;
                buffer = [];
                return _nativeMessageDigestBytes(algorithm, currentBuffer);
              },
              reset: function() {
                buffer = [];
              },
              getAlgorithm: function() {
                return algorithm;
              },
              getDigestLength: function() {
                if (algo === "MD5") return 16;
                if (algo === "SHA1" || algo === "SHA-1") return 20;
                if (algo === "SHA224" || algo === "SHA-224") return 28;
                if (algo === "SHA256" || algo === "SHA-256") return 32;
                if (algo === "SHA384" || algo === "SHA-384") return 48;
                if (algo === "SHA512" || algo === "SHA-512") return 64;
                return 0;
              }
            };
          }
        };
        // javax.crypto.spec.SecretKeySpec — wraps a raw byte[] key for use with Cipher
        Packages.javax = Packages.javax || {};
        Packages.javax.crypto = Packages.javax.crypto || {};
        Packages.javax.crypto.spec = Packages.javax.crypto.spec || {};
        Packages.javax.crypto.spec.SecretKeySpec = function(keyBytes, algorithm) {
          return { __legadoSecretKey: true, bytes: keyBytes, algorithm: String(algorithm || "AES") };
        };
        Packages.javax.crypto.spec.SecretKeySpec.__packageName = "javax.crypto.spec.SecretKeySpec";
        // javax.crypto.spec.IvParameterSpec — wraps raw IV bytes
        Packages.javax.crypto.spec.IvParameterSpec = function(ivBytes) {
          return { __legadoIvSpec: true, bytes: ivBytes };
        };
        Packages.javax.crypto.spec.IvParameterSpec.__packageName = "javax.crypto.spec.IvParameterSpec";
        Packages.javax.crypto.spec.GCMParameterSpec = function(tagLength, ivBytes) {
          return { __legadoGcmSpec: true, tagLength: Number(tagLength), bytes: ivBytes };
        };
        Packages.javax.crypto.spec.GCMParameterSpec.__packageName = "javax.crypto.spec.GCMParameterSpec";
        // javax.crypto.Cipher — subset of the JCE Cipher API used in book source JS
        // Supported modes: getInstance(transformation).init(mode, key, iv).doFinal(bytes)
        Packages.javax.crypto.Cipher = {
          __packageName: "javax.crypto.Cipher",
          ENCRYPT_MODE: 1,
          DECRYPT_MODE: 2,
          getInstance: function(transformation) {
            var trans = String(transformation || "AES/CBC/PKCS5Padding");
            var isGCM = trans.trim().toUpperCase() === "AES/GCM/NOPADDING";
            var _key = null;
            var _iv = null;
            return {
              init: function(mode, keySpec, ivSpec) {
                _key = keySpec && keySpec.__legadoSecretKey ? keySpec.bytes : (Array.isArray(keySpec) ? keySpec : null);
                if (isGCM) {
                  if (mode !== 2 || !ivSpec || !ivSpec.__legadoGcmSpec || ivSpec.tagLength !== 128) {
                    throw new Error("Unsupported AES-GCM mode or tag length");
                  }
                  _iv = ivSpec.bytes;
                  return this;
                }
                _iv  = ivSpec  && ivSpec.__legadoIvSpec  ? ivSpec.bytes  : (Array.isArray(ivSpec)  ? ivSpec  : []);
                return this;
              },
              doFinal: function(inputBytes) {
                if (!_key) return [];
                var output = _nativeSymmetricDecryptBytes(inputBytes, trans, _key, _iv);
                if (isGCM && output === undefined) throw new Error("javax.crypto.AEADBadTagException");
                return output;
              }
            };
          }
        };
        Packages.java.net.URLEncoder = {
          __packageName: "java.net.URLEncoder",
          encode: function(value, charset) {
            return _nativeURLEncoderEncode(
              String(value === undefined || value === null ? "" : value),
              String(charset || "UTF-8")
            );
          }
        };
        Packages.android.util.Base64 = {
          __packageName: "android.util.Base64",
          DEFAULT: 0,
          NO_PADDING: 1,
          NO_WRAP: 2,
          CRLF: 4,
          URL_SAFE: 8,
          encodeToString: function(bytes, flags) {
            var normalizedFlags = Number(flags || 0);
            if (Array.isArray(bytes)) {
              return _nativeBase64EncodeBytes(bytes, normalizedFlags);
            }
            return _nativeBase64Encode(String(bytes === undefined || bytes === null ? "" : bytes), normalizedFlags);
          },
          encode: function(bytes, flags) {
            var encoded = this.encodeToString(bytes, flags);
            return _nativeStrToBytes(encoded, "UTF-8");
          },
          decode: function(value, flags) {
            return _nativeBase64DecodeToByteArray(String(value === undefined || value === null ? "" : value), Number(flags || 0));
          }
        };
        Packages.cn.hutool.crypto.digest.DigestUtil = {
          __packageName: "cn.hutool.crypto.digest.DigestUtil",
          md5Hex: function(value) { return _nativeDigestHex(String(value || ""), "MD5"); },
          sha1Hex: function(value) { return _nativeDigestHex(String(value || ""), "SHA1"); },
          sha256Hex: function(value) { return _nativeDigestHex(String(value || ""), "SHA256"); },
          digestHex: function(algorithm, value) { return _nativeDigestHex(String(value || ""), String(algorithm || "MD5")); },
          md5: function(value) { return _nativeDigestHex(String(value || ""), "MD5"); },
          sha1: function(value) { return _nativeDigestHex(String(value || ""), "SHA1"); },
          sha256: function(value) { return _nativeDigestHex(String(value || ""), "SHA256"); }
        };
        Packages.io.legado.app.help.http.StrResponse = function(url, body) {
          var responseURL = String(url === undefined || url === null ? "" : url);
          var responseBody = body === null ? null : String(body === undefined ? "" : body);
          return __ensureLegadoResponse({
            __legadoResponse: true,
            body: responseBody,
            bodyText: responseBody,
            text: responseBody,
            url: responseURL,
            urlText: responseURL,
            statusCode: 200,
            __headers: {}
          }, responseURL);
        };
        Packages.io.legado.app.help.http.StrResponse.__packageName =
          "io.legado.app.help.http.StrResponse";
        Packages.java.util.concurrent = Packages.java.util.concurrent || {
          __packageName: "java.util.concurrent"
        };
        Packages.java.util.concurrent.locks = Packages.java.util.concurrent.locks || {
          __packageName: "java.util.concurrent.locks"
        };
        Packages.java.util.concurrent.locks.ReentrantLock = function() {
          var count = 0;
          return {
            lock: function() { count += 1; },
            unlock: function() { if (count > 0) count -= 1; },
            tryLock: function() { count += 1; return true; },
            isLocked: function() { return count > 0; },
            isHeldByCurrentThread: function() { return count > 0; }
          };
        };
        Packages.java.util.concurrent.locks.ReentrantLock.__packageName =
          "java.util.concurrent.locks.ReentrantLock";
        Packages.org = org;
        Packages.org.jsoup = org.jsoup;
        Packages.org.jsoup.Jsoup = org.jsoup.Jsoup;
        Packages.org.jsoup.select = {
          Elements: function() {
            return __wrapJsoupElements([], { html: "" }, { nullWhenEmpty: true });
          }
        };
        Packages.org.jsoup.parser = {
          Parser: {
            unescapeEntities: function(input, inAttribute) {
              return _nativeJsoupUnescapeEntities(
                String(input === undefined || input === null ? "" : input),
                Boolean(inAttribute)
              );
            }
          }
        };
        Packages.cn.hutool.crypto.symmetric.SymmetricCrypto = function(trans, key) {
          return java.createSymmetricCrypto(String(trans || ""), String(key || ""), "");
        };
        Packages.cn.hutool.crypto.symmetric.SymmetricCrypto.__packageName =
          "cn.hutool.crypto.symmetric.SymmetricCrypto";
        Packages.io.legado.app.help.crypto.SymmetricCryptoAndroid =
          Packages.cn.hutool.crypto.symmetric.SymmetricCrypto;
        Packages.cn.hutool.crypto.asymmetric.Sign = function(algorithm) {
          return java.createSign(String(algorithm || ""));
        };
        Packages.cn.hutool.crypto.asymmetric.Sign.__packageName =
          "cn.hutool.crypto.asymmetric.Sign";
        Packages.cn.hutool.crypto.asymmetric.AsymmetricCrypto = function(trans) {
          return java.createAsymmetricCrypto(String(trans || ""));
        };
        Packages.cn.hutool.crypto.asymmetric.AsymmetricCrypto.__packageName =
          "cn.hutool.crypto.asymmetric.AsymmetricCrypto";
        Packages.io.legado.app.help.crypto.Sign =
          Packages.cn.hutool.crypto.asymmetric.Sign;
        Packages.io.legado.app.help.crypto.AsymmetricCrypto =
          Packages.cn.hutool.crypto.asymmetric.AsymmetricCrypto;
        Packages.cn.hutool.core.util.StrUtil = {
          __packageName: "cn.hutool.core.util.StrUtil",
          reverse: function(str) {
            return Array.from(String(str === undefined || str === null ? "" : str)).reverse().join("");
          },
          isEmpty: function(str) { return str === undefined || str === null || String(str).length === 0; },
          isNotEmpty: function(str) { return str !== undefined && str !== null && String(str).length > 0; },
          isBlank: function(str) { return str === undefined || str === null || /^\\s*$/.test(String(str)); },
          isNotBlank: function(str) { return str !== undefined && str !== null && !/^\\s*$/.test(String(str)); },
          trim: function(str) { return str === undefined || str === null ? null : String(str).trim(); },
          subBetween: function(str, prefix, suffix) {
            var s = String(str === undefined || str === null ? "" : str);
            var p = String(prefix === undefined || prefix === null ? "" : prefix);
            var q = String(suffix === undefined || suffix === null ? "" : suffix);
            var start = s.indexOf(p);
            if (start < 0) return null;
            start += p.length;
            var end = s.indexOf(q, start);
            return end < 0 ? null : s.slice(start, end);
          }
        };
        Packages.cn.hutool.core.util.ZipUtil = {
          __packageName: "cn.hutool.core.util.ZipUtil",
          gzip: function(data, charset) {
            return _nativeGzip(data === undefined ? "" : data, String(charset || ""));
          },
          unGzip: function(data, charset) {
            return _nativeUnGzip(data === undefined ? [] : data, String(charset || ""));
          }
        };
        Packages.cn.hutool.core.codec.Base64 = {
          __packageName: "cn.hutool.core.codec.Base64",
          encode: function(value, charset) {
            if (Array.isArray(value)) return _nativeBase64EncodeBytes(value, 2);
            return _nativeBase64Encode(String(value === undefined || value === null ? "" : value), 2);
          },
          encodeStr: function(value, charset, isUrlSafe) {
            return _nativeBase64Encode(String(value === undefined || value === null ? "" : value), isUrlSafe ? 10 : 2);
          },
          encodeUrlSafe: function(value) {
            if (Array.isArray(value)) return _nativeBase64EncodeBytes(value, 11);
            return _nativeBase64Encode(String(value === undefined || value === null ? "" : value), 11);
          },
          decode: function(value) {
            return _nativeBase64DecodeToByteArray(String(value === undefined || value === null ? "" : value), 0);
          },
          decodeStr: function(value, charset) {
            var input = String(value === undefined || value === null ? "" : value);
            if (charset) return _nativeBase64DecodeWithCharset(input, String(charset));
            return _nativeBase64Decode(input);
          }
        };
        (function() {
          function MediaTypeValue(typeString) {
            this.__legadoMediaType = true;
            this.mediaType = String(typeString || "application/octet-stream");
            this.toString = function() { return this.mediaType; };
          }
          var MediaType = {
            __packageName: "okhttp3.MediaType",
            parse: function(str) { return str === undefined || str === null ? null : new MediaTypeValue(str); },
            get: function(str) { return new MediaTypeValue(str); }
          };
          var RequestBody = {
            __packageName: "okhttp3.RequestBody",
            create: function(arg1, arg2) {
              var mediaType = null;
              var content = arg1;
              if (arg1 && arg1.__legadoMediaType) {
                mediaType = arg1.mediaType;
                content = arg2;
              } else if (arg2 && arg2.__legadoMediaType) {
                mediaType = arg2.mediaType;
                content = arg1;
              } else if (typeof arg1 === "string" && arg2 !== undefined && arg1.indexOf("/") >= 0 && typeof arg2 !== "object") {
                mediaType = arg1;
                content = arg2;
              } else if (typeof arg2 === "string" && arg2.indexOf("/") >= 0 && arg1 !== undefined) {
                mediaType = arg2;
                content = arg1;
              }
              return {
                __legadoRequestBody: true,
                contentType: mediaType,
                data: content === undefined || content === null ? "" : content
              };
            }
          };
          function FormBodyBuilder() {
            var pairs = [];
            this.add = function(name, value) {
              pairs.push(encodeURIComponent(String(name || "")) + "=" + encodeURIComponent(String(value === undefined || value === null ? "" : value)));
              return this;
            };
            this.addEncoded = function(name, value) {
              pairs.push(String(name || "") + "=" + String(value === undefined || value === null ? "" : value));
              return this;
            };
            this.build = function() {
              return {
                __legadoRequestBody: true,
                contentType: "application/x-www-form-urlencoded",
                data: pairs.join("&")
              };
            };
          }
          var FormBody = {
            __packageName: "okhttp3.FormBody",
            Builder: FormBodyBuilder
          };
          function setHeaderCaseInsensitive(headers, name, value) {
            var key = String(name || "");
            if (!key) return;
            var lower = key.toLowerCase();
            for (var existing in headers) {
              if (Object.prototype.hasOwnProperty.call(headers, existing) && existing.toLowerCase() === lower) {
                delete headers[existing];
              }
            }
            headers[key] = String(value === undefined || value === null ? "" : value);
          }
          function lookupHeaderCaseInsensitive(headers, name, fallback) {
            if (!headers || typeof headers !== "object") return fallback === undefined ? null : fallback;
            var lower = String(name || "").toLowerCase();
            for (var existing in headers) {
              if (Object.prototype.hasOwnProperty.call(headers, existing) && existing.toLowerCase() === lower) {
                return headers[existing];
              }
            }
            return fallback === undefined ? null : fallback;
          }
          function RequestBuilder() {
            var _url = "";
            var _method = "GET";
            var _body = null;
            var _headers = {};
            this.url = function(u) { _url = String(u === undefined || u === null ? "" : u); return this; };
            this.get = function() { _method = "GET"; _body = null; return this; };
            this.head = function() { _method = "HEAD"; _body = null; return this; };
            this.post = function(body) { _method = "POST"; _body = body || null; return this; };
            this.put = function(body) { _method = "PUT"; _body = body || null; return this; };
            this.patch = function(body) { _method = "PATCH"; _body = body || null; return this; };
            this.delete = function(body) { _method = "DELETE"; _body = body || null; return this; };
            this.method = function(m, body) { _method = String(m || "GET").toUpperCase(); _body = body || null; return this; };
            this.addHeader = function(name, value) { setHeaderCaseInsensitive(_headers, name, value); return this; };
            this.header = function(name, value) { setHeaderCaseInsensitive(_headers, name, value); return this; };
            this.headers = function(map) {
              if (map && typeof map === "object") {
                var plain = typeof map.__legadoToPlainObject === "function" ? map.__legadoToPlainObject() : map;
                for (var k in plain) {
                  if (Object.prototype.hasOwnProperty.call(plain, k)) setHeaderCaseInsensitive(_headers, k, plain[k]);
                }
              }
              return this;
            };
            this.build = function() {
              var finalHeaders = {};
              for (var k in _headers) {
                if (Object.prototype.hasOwnProperty.call(_headers, k)) finalHeaders[k] = _headers[k];
              }
              var bodyPayload = null;
              if (_body && _body.__legadoRequestBody) {
                bodyPayload = _body.data;
                if (_body.contentType && lookupHeaderCaseInsensitive(finalHeaders, "Content-Type") === null) {
                  finalHeaders["Content-Type"] = _body.contentType;
                }
              } else if (_body !== null && _body !== undefined) {
                bodyPayload = _body;
              }
              return { url: _url, method: _method, headers: finalHeaders, body: bodyPayload };
            };
          }
          var Request = {
            __packageName: "okhttp3.Request",
            Builder: RequestBuilder
          };
          function wrapOkHttpHeaders(headersMap) {
            var map = headersMap && typeof headersMap === "object" ? headersMap : {};
            return {
              names: function() {
                var keys = Object.keys(map);
                Object.defineProperty(keys, "toArray", { value: function() { return this.slice(); }, enumerable: false });
                Object.defineProperty(keys, "size", { value: function() { return this.length; }, enumerable: false });
                return keys;
              },
              get: function(name) { return lookupHeaderCaseInsensitive(map, name, null); },
              values: function(name) {
                var val = lookupHeaderCaseInsensitive(map, name, null);
                return val === null ? [] : [val];
              },
              size: function() { return Object.keys(map).length; },
              name: function(i) { return Object.keys(map)[i] || null; },
              value: function(i) { var k = Object.keys(map)[i]; return k ? map[k] : null; },
              toMultimap: function() {
                var out = {};
                for (var k in map) {
                  if (Object.prototype.hasOwnProperty.call(map, k)) out[k] = [map[k]];
                }
                return out;
              }
            };
          }
          function wrapOkHttpResponse(raw, req) {
            var bodyStr = String(raw && raw.body !== undefined && raw.body !== null ? raw.body : "");
            var status = Number(raw && raw.statusCode ? raw.statusCode : 0);
            var headersObj = wrapOkHttpHeaders(raw ? raw.headers : {});
            return {
              code: function() { return status; },
              isSuccessful: function() { return status >= 200 && status < 300; },
              message: function() { return raw && raw.error ? String(raw.error) : "OK"; },
              request: function() { return req; },
              headers: function() { return headersObj; },
              header: function(name, fallback) { return lookupHeaderCaseInsensitive(raw ? raw.headers : {}, name, fallback); },
              body: function() {
                return {
                  string: function() { return bodyStr; },
                  bytes: function() { return _nativeStrToBytes(bodyStr, "UTF-8"); },
                  close: function() {}
                };
              },
              close: function() {}
            };
          }
          function OkHttpClientCtor() {
            var client = {
              newCall: function(req) {
                return {
                  execute: function() {
                    var targetURL = __absoluteLegadoURL(req && req.url ? req.url : "");
                    var raw = _nativeOkHttpExecute(
                      targetURL || (req && req.url ? String(req.url) : ""),
                      req && req.method ? String(req.method) : "GET",
                      req ? req.body : null,
                      req ? req.headers : {}
                    );
                    return wrapOkHttpResponse(raw, req);
                  }
                };
              }
            };
            return client;
          }
          OkHttpClientCtor.__packageName = "okhttp3.OkHttpClient";
          OkHttpClientCtor.Builder = function() {
            var b = {
              connectTimeout: function() { return b; },
              readTimeout: function() { return b; },
              writeTimeout: function() { return b; },
              followRedirects: function() { return b; },
              followSslRedirects: function() { return b; },
              retryOnConnectionFailure: function() { return b; },
              addInterceptor: function() { return b; },
              build: function() { return new OkHttpClientCtor(); }
            };
            return b;
          };
          Packages.okhttp3.MediaType = MediaType;
          Packages.okhttp3.RequestBody = RequestBody;
          Packages.okhttp3.FormBody = FormBody;
          Packages.okhttp3.Request = Request;
          Packages.okhttp3.OkHttpClient = OkHttpClientCtor;
        })();
        \(LegadoJavaInteropScript.corePackagesScript)
        [
          "java.lang.System",
          "android.os.Build",
          "android.os.Build.VERSION",
          "java.util.HashMap",
          "java.util.concurrent.locks.ReentrantLock",
          "cn.hutool.core.util.StrUtil",
          "cn.hutool.core.util.ZipUtil",
          "cn.hutool.core.codec.Base64",
          "okhttp3.MediaType",
          "okhttp3.RequestBody",
          "okhttp3.FormBody",
          "okhttp3.Request",
          "okhttp3.OkHttpClient"
        ].forEach(function(__pkgPath) {
          var __parts = __pkgPath.split(".");
          var __cur = Packages;
          for (var __i = 0; __i < __parts.length && __cur; __i++) {
            __cur = __cur[__parts[__i]];
          }
          if (__cur) __attachLegadoPackageIdentity(__cur, __pkgPath);
        });
        function __mergePackageIntoImporter(output, source) {
          if (!source || (typeof source !== "object" && typeof source !== "function")) return;
          var packageName = String(source.__packageName || "");
          if (packageName) {
            var shortName = packageName.split(".").pop();
            if (shortName && output[shortName] === undefined) output[shortName] = source;
          }
          for (var key in source) {
            if (!Object.prototype.hasOwnProperty.call(source, key)) continue;
            if (key === "__packageName") continue;
            output[key] = source[key];
          }
        }
        function __legadoJavaImporter(argumentsObject) {
          var output = {};
          output.importPackage = function() { return output; };
          output.importClass = function() { return output; };
          output.toString = function() { return "[JavaImporter]"; };
          output.valueOf = output.toString;
          output.importPackage = function() {
            for (var i = 0; i < arguments.length; i++) {
              __mergePackageIntoImporter(output, arguments[i]);
            }
            return output;
          };
          output.importClass = function() {
            for (var i = 0; i < arguments.length; i++) {
              __mergePackageIntoImporter(output, arguments[i]);
            }
            return output;
          };
          if (argumentsObject) {
            for (var i = 0; i < argumentsObject.length; i++) {
              var source = argumentsObject[i];
              if (!source || (typeof source !== "object" && typeof source !== "function")) continue;
              if (source.__packageName) {
                __mergePackageIntoImporter(output, source);
                continue;
              }
              for (var key in source) {
                if (!Object.prototype.hasOwnProperty.call(source, key)) continue;
                if (key === "importPackage" || key === "importClass") continue;
                output[key] = source[key];
              }
            }
          }
          return output;
        }
        if (typeof JavaImporter !== "function") {
          var JavaImporter = function() {
            return __legadoJavaImporter(arguments);
          };
        }
        __legadoGlobal.Packages = Packages;
        __legadoGlobal.JavaImporter = JavaImporter;
        __legadoGlobal.org = org;
        function __javaGetterMContent(value) {
          if (value === undefined || value === null) return null;
          var arrayValue = __javaGetterArrayValue(value);
          if (arrayValue !== null) return arrayValue;
          var boxedPrimitive = __javaGetterBoxedPrimitive(value);
          if (boxedPrimitive !== null) return boxedPrimitive;
          return value;
        }
        function __javaGetterArrayValue(value) {
          if (!Array.isArray(value)) return null;
          return {
            __legadoJSArray: true,
            value: value,
            sourceType: "rhinoNativeArray"
          };
        }
        function __javaGetterBoxedPrimitive(value) {
          if (!value || typeof value !== "object") return null;
          var tag = Object.prototype.toString.call(value);
          if (tag === "[object Number]") {
            return { __legadoBoxedPrimitive: "number", value: Number(value) };
          }
          if (tag === "[object Boolean]") {
            return { __legadoBoxedPrimitive: "boolean", value: Boolean(value.valueOf()) };
          }
          return null;
        }
        function __javaGetterContentOrigin(value) {
          if (!value || typeof value !== "object") return null;
          if (value.__legadoJSArray === true) return "normal";
          var boxedPrimitive = Object.prototype.toString.call(value);
          if (boxedPrimitive === "[object String]" || boxedPrimitive === "[object Number]" || boxedPrimitive === "[object Boolean]") return null;
          if (value.__legadoJavaElement === true || value.__legadoJavaElementCollection === true) return "normal";
          if (value.__legadoJSONProviderObject === true) return "normal";
          if (!Array.isArray(value)) return "nativeObject";
          return null;
        }
        function __javaGetterNativePayload(argsObject) {
          var mContent = argsObject.mContent;
          var payload = {
            rule: argsObject.rule,
            hasExplicitContent: argsObject.hasExplicitContent ? 1 : 0,
            isURL: argsObject.isURL ? 1 : 0,
            unescape: argsObject.unescape ? 1 : 0,
            mContent: mContent === undefined ? null : mContent,
            contentOrigin: __javaGetterContentOrigin(mContent)
          };
          try {
            return JSON.stringify(payload);
          } catch (_) {
            payload.mContent = String(mContent);
            return JSON.stringify(payload);
          }
        }
        function __marshalJavaStringGetterArguments(args) {
          var rule = args[0];
          var ruleText = (rule === undefined || rule === null) ? "" : String(rule);
          if (args.length < 2) {
            return { rule: ruleText, mContent: null, hasExplicitContent: 0, isURL: 0, unescape: 1 };
          }
          var second = args[1];
          // getString(rule, Boolean) is the two-argument unescape overload.
          // With three arguments Android selects getString(rule, mContent,
          // isURL), even when mContent itself is a Boolean.
          if (args.length === 2 && typeof second === "boolean") {
            return { rule: ruleText, mContent: null, hasExplicitContent: 0, isURL: 0, unescape: second ? 1 : 0 };
          }
          return {
            rule: ruleText,
            mContent: __javaGetterMContent(second),
            hasExplicitContent: 1,
            isURL: args[2] === true ? 1 : 0,
            unescape: 1
          };
        }
        function __marshalJavaStringListGetterArguments(args) {
          var rule = args[0];
          var ruleText = (rule === undefined || rule === null) ? "" : String(rule);
          if (args.length < 2) {
            return { rule: ruleText, mContent: null, hasExplicitContent: 0, isURL: 0 };
          }
          return {
            rule: ruleText,
            mContent: __javaGetterMContent(args[1]),
            hasExplicitContent: 1,
            isURL: args[2] === true ? 1 : 0
          };
        }
        function __isNativeJavaElement(item) {
          return item && typeof item === "object" && item.__legadoJavaElement === true;
        }
        function __wrapJavaElement(item) {
          var payload = item && typeof item === "object" ? item : {};
          var backend = String(payload.backend || "css");
          var outerHTML = String(payload.outerHTML === undefined || payload.outerHTML === null ? "" : payload.outerHTML);
          var element = {
            __legadoJavaElement: true,
            __legadoJavaElementPayload: payload,
            toString: function() { return outerHTML; },
            valueOf: function() { return outerHTML; }
          };
          // Android JXNode does not expose Jsoup Element methods. Keep the
          // XPath item surface deliberately smaller than the CSS item surface.
          if (backend !== "xpath") {
            element.text = function() { return String(payload.text || ""); };
            element.html = function() { return String(payload.innerHTML || ""); };
            element.outerHtml = function() { return outerHTML; };
            // jsoup Element.hasClass：class 属性按空白拆开后精确匹配。
            element.hasClass = function(className) {
              var expected = String(className === undefined || className === null ? "" : className);
              if (!expected) return false;
              var attributes = payload.attributes && typeof payload.attributes === "object" ? payload.attributes : {};
              var classes = String(attributes["class"] || "").split(/\\s+/);
              for (var classIndex = 0; classIndex < classes.length; classIndex++) {
                if (classes[classIndex] === expected) return true;
              }
              return false;
            };
            element.attr = function(name) {
              var attributes = payload.attributes && typeof payload.attributes === "object"
                ? payload.attributes : {};
              var key = String(name === undefined || name === null ? "" : name);
              return attributes[key] === undefined || attributes[key] === null ? "" : String(attributes[key]);
            };
            element.attributes = function() {
              return payload.attributes && typeof payload.attributes === "object" ? payload.attributes : {};
            };
          }
          return element;
        }
        function __wrapJavaElementCollection(items, backend) {
          var list = Array.isArray(items) ? items : [];
          var collectionBackend = String(backend || (list.length ? list[0].backend : "css") || "css");
          function normalizedElementIndex(index) {
            var value = Number(index);
            if (!isFinite(value) || Math.floor(value) !== value || value < 0 || value >= list.length) {
              throw new Error("IndexOutOfBoundsException");
            }
            return value;
          }
          var collection = {
            __legadoJavaElementCollection: true,
            __legadoJavaElementItems: list,
            __legadoJavaElementBackend: collectionBackend,
            get: function(index) { return __wrapJavaElement(list[normalizedElementIndex(index)]); },
            size: function() { return list.length; },
            toString: function() {
              var values = list.map(function(item) {
                return String(item && item.outerHTML !== undefined && item.outerHTML !== null
                  ? item.outerHTML : "");
              });
              return collectionBackend === "xpath"
                ? "[" + values.join(", ") + "]"
                : values.join("\\n");
            },
            valueOf: function() { return this.toString(); }
          };
          collection.length = list.length;
          for (var i = 0; i < list.length; i++) {
            collection[i] = __wrapJavaElement(list[i]);
          }
          // Android 的 java.getElements 返回 org.jsoup.select.Elements，它继承 java.util.ArrayList，
          // 所以脚本里 `elements.forEach(fn)` / `isEmpty()` / `first()` / `eq(i)` / `attr(name)` /
          // `hasClass(name)` 都是常规写法（jsoup 1.16.2 的 Elements.class 里有 hasClass/isEmpty/eq/
          // first/last/attr/select，forEach 继承自 ArrayList）。这里按同一语义补上。
          collection.forEach = function(consumer) {
            if (typeof consumer !== "function") return;
            for (var forEachIndex = 0; forEachIndex < list.length; forEachIndex++) {
              consumer(__wrapJavaElement(list[forEachIndex]), forEachIndex, collection);
            }
          };
          collection.isEmpty = function() { return list.length === 0; };
          collection.first = function() { return list.length ? __wrapJavaElement(list[0]) : null; };
          collection.last = function() { return list.length ? __wrapJavaElement(list[list.length - 1]) : null; };
          collection.eq = function(index) {
            var position = Number(index);
            if (!isFinite(position) || Math.floor(position) !== position || position < 0 || position >= list.length) {
              return __wrapJavaElementCollection([], collectionBackend);
            }
            return __wrapJavaElementCollection([list[position]], collectionBackend);
          };
          // jsoup Elements.attr: 返回第一个带该属性的元素的值，都没有就是空串。
          collection.attr = function(name) {
            for (var attrIndex = 0; attrIndex < list.length; attrIndex++) {
              var wrapped = __wrapJavaElement(list[attrIndex]);
              var value = wrapped && typeof wrapped.attr === "function" ? wrapped.attr(name) : "";
              if (value) return value;
            }
            return "";
          };
          // jsoup Elements.hasClass: 任意一个元素命中即为 true。
          collection.hasClass = function(className) {
            for (var classIndex = 0; classIndex < list.length; classIndex++) {
              var element = __wrapJavaElement(list[classIndex]);
              if (element && typeof element.hasClass === "function" && element.hasClass(className)) return true;
            }
            return false;
          };
          // A real source calls text() directly on java.getElement(...).
          // Android's CSS Elements collection exposes this aggregate method;
          // keep the narrow, source-proven compatibility surface here.
          if (collectionBackend !== "xpath") {
            collection.text = function() {
              return list.map(function(item) {
                return String(item && item.text !== undefined && item.text !== null ? item.text : "");
              }).join(" ");
            };
          }
          return collection;
        }
        function __wrapNativeJavaElements(items) {
          if (items === undefined || items === null) return __wrapJavaList([]);
          if (items && typeof items === "object" && items.__legadoJavaElementCollection === true) {
            return __wrapJavaElementCollection(items.items, items.backend);
          }
          var list = Array.isArray(items) ? items : [items];
          if (list.length === 1
              && list[0]
              && typeof list[0] === "object"
              && list[0].__legadoJavaElementCollectionEmpty === true) {
            return __wrapJavaElementCollection([], list[0].backend);
          }
          if (!list.length) return __wrapJavaList([]);
          if (list.every(__isNativeJavaElement)) return __wrapJavaElementCollection(list);
          for (var i = 0; i < list.length; i++) {
            var item = list[i];
            if (item && typeof item === "object" && !Array.isArray(item)) {
              return __wrapJavaList(list);
            }
          }
          return __wrapJsoupElements(list, { html: String(content || "") });
        }
        function __wrapNativeJavaElement(value) {
          if (value === undefined || value === null) return null;
          if (value && typeof value === "object" && value.__legadoJavaElementCollection === true) {
            return __wrapJavaElementCollection(value.items, value.backend);
          }
          if (Array.isArray(value)) {
            if (!value.length) return null;
            var wrapped = __wrapNativeJavaElements(value);
            if (wrapped && wrapped.length !== undefined && wrapped.get
                && value.every(__isNativeJavaElement)) return wrapped;
            if (typeof wrapped.first === "function") return wrapped.first();
            if (typeof wrapped.get === "function") return wrapped.get(0);
            return value[0];
          }
          if (value && typeof value === "object") return value;
          return __jsoupElement(String(value), { html: String(content || "") });
        }
        var java = {
          encodeURI: function(v, charset) { return _nativeURLEncoderEncode(String(v || ""), String(charset || "UTF-8")); },
          encodeURIComponent: function(v) { return encodeURIComponent(String(v || "")); },
          ajax: function(url, headers) {
            return _nativeAjax(__requestURLFromAny(url), __mergeSourceHeaders(headers));
          },
          getString: function(sourceText, rule) {
            if (typeof _nativeJavaGetString === "function") {
              var stringArgs = __marshalJavaStringGetterArguments(arguments);
              return _nativeJavaGetString(__javaGetterNativePayload(stringArgs));
            }
            var resolved = __javaTextRuleArgs(arguments);
            if (!String(resolved.rule || "").trim()) return resolved.text;
            var values = __javaStringRuleValues(resolved.text, resolved.rule, resolved.isURL, resolved.unescape);
            if (!values.length) return resolved.isURL ? String(baseUrl || "") : "";
            // Android AnalyzeByJSoup.getString joins multiple selected
            // values with newlines; only URL extraction uses the first value.
            return resolved.isURL ? String(values[0]) : values.join("\\n");
          },
          getStringList: function(sourceText, rule) {
            if (typeof _nativeJavaGetStringList === "function") {
              var listArgs = __marshalJavaStringListGetterArguments(arguments);
              var nativeList = _nativeJavaGetStringList(__javaGetterNativePayload(listArgs));
              return nativeList === null ? null : __wrapJavaList(nativeList);
            }
            var resolved = __javaTextRuleArgs(arguments);
            var selector = String(resolved.rule || "").trim();
            if (!selector) return __wrapJavaList(resolved.text ? [resolved.text] : []);
            return __wrapJavaList(__javaStringRuleValues(resolved.text, selector, resolved.isURL, false));
          },
          getElements: function(sourceText, rule) {
            if (typeof _nativeJavaGetElements === "function") {
              if (arguments.length !== 1) {
                throw new TypeError("java.getElements(java.lang.String)");
              }
              return __wrapNativeJavaElements(_nativeJavaGetElements(sourceText));
            }
            var resolved = __javaTextRuleArgs(arguments);
            var selector = String(resolved.rule || "").trim();
            if (!selector) return __wrapJsoupElements([], { html: String(resolved.text || "") });
            return __javaElementRuleValues(resolved.text, selector);
          },
          getElement: function(sourceText, rule) {
            if (typeof _nativeJavaGetElement === "function") {
              if (arguments.length !== 1) {
                throw new TypeError("java.getElement(java.lang.String)");
              }
              return __wrapNativeJavaElement(_nativeJavaGetElement(sourceText));
            }
            var elements = java.getElements.apply(java, arguments);
            if (!elements || typeof elements.size !== "function" || elements.size() < 1) return null;
            if (typeof elements.first === "function") return elements.first();
            if (typeof elements.get === "function") return elements.get(0);
            return null;
          },
          getStrResponse: function() {
            if (result && typeof result === "object") {
              return __ensureLegadoResponse(result, responseUrl);
            }
            return __ensureLegadoResponse({
              __legadoResponse: true,
              body: String(result === undefined || result === null ? "" : result),
              bodyText: String(result === undefined || result === null ? "" : result),
              text: String(result === undefined || result === null ? "" : result),
              url: responseUrl,
              urlText: responseUrl,
              statusCode: 200,
              __headers: {}
            }, responseUrl);
          },
          setContent: function(value, urlValue) {
            if (value === undefined || value === null) {
              throw new Error("AnalyzeRule.setContent content must not be null");
            }
            __legadoContentWasSet = true;
            // Android keeps the original Any value here. In particular, a
            // JS object must remain an object so the next JSONPath rule can
            // inspect it instead of seeing "[object Object]".
            // Android parity (oracle/mutator-binding): the native setter
            // never rewrites script bindings. `content` alone is refreshed
            // because the iOS completion tail reads it when a rule ends in
            // setContent; `result`/`src`/`baseUrl` must keep their injected
            // values so rule-saved references (n079 E5) survive.
            content = value;
            if (typeof _nativeLegadoSetContent === "function") {
              var nativeContent = __javaGetterBoxedPrimitive(value);
              if (nativeContent === null) nativeContent = __javaGetterArrayValue(value);
              _nativeLegadoSetContent(nativeContent === null ? value : nativeContent, urlValue);
            }
            // iOS extension (NOT Android parity): evaluates to the new
            // content so a stage rule ending in setContent yields the
            // document. Android returns the analyzer itself, which no
            // working rule can observe as a value (it stringifies to
            // garbage); multi-rule chains on iOS rely on the content value
            // flowing into the next rule (see the setContent chain tests).
            return content;
          },
          setResult: function(value) {
            result = value;
            if (typeof _nativeLegadoSetResult === "function") {
              _nativeLegadoSetResult(value);
            }
            return result;
          },
          setBaseUrl: function(value) {
            if (typeof _nativeLegadoSetBaseURL === "function") {
              _nativeLegadoSetBaseURL(value);
            }
            // Android parity (oracle/mutator-binding): setBaseUrl returns
            // the analyzer and never rewrites the baseUrl script binding.
            return this;
          },
          setRedirectUrl: function(value) {
            if (value !== undefined && value !== null && String(value).trim()) {
              responseUrl = String(value);
              redirectUrl = responseUrl;
              redirectURL = responseUrl;
            }
            if (typeof _nativeLegadoSetRedirectURL === "function") {
              _nativeLegadoSetRedirectURL(value);
            }
            return responseUrl;
          },
          ajaxAll: function(urls, headers) {
            var list = Array.isArray(urls) ? urls : String(urls || "").split(/\\s*[,\\n]\\s*/).filter(Boolean);
            return __ensureLegadoResponseArray(_nativeHTTPGetAll(list, __mergeSourceHeaders(headers)), list);
          },
          ajaxTestAll: function(urls, timeout, skipRateLimit) {
            var list = Array.isArray(urls) ? urls : String(urls || "").split(/\\s*[,\\n]\\s*/).filter(Boolean);
            var timeoutMs = Number(timeout || 0);
            if (!isFinite(timeoutMs) || timeoutMs <= 0) timeoutMs = 10000;
            var skipRate = !!skipRateLimit;
            if (typeof _nativeAjaxTestAll === "function") {
              return __ensureLegadoResponseArray(_nativeAjaxTestAll(list, timeoutMs, skipRate), list);
            }
            return [];
          },
          post: function(url, body, headers) {
            return __ensureLegadoResponse(_nativeHTTPPost(__requestURLFromAny(url), body, __lowLevelHeaders(headers)), url);
          },
          head: function(url, headers) {
            return __ensureLegadoResponse(_nativeHTTPHead(__requestURLFromAny(url), __lowLevelHeaders(headers)), url);
          },
          webView: function(html, url, js) {
            var args = __webViewArgs(arguments, "document.documentElement.outerHTML");
            return _nativeWebView(args.html, args.url, args.js);
          },
          webViewGetSource: function(html, url, js, sourceRegex) {
            var args = __webViewArgs(arguments, "document.documentElement.outerHTML");
            return _nativeWebViewGetSource(args.html, args.url, args.js, args.regex);
          },
          webViewGetOverrideUrl: function(html, url, js, overrideUrlRegex) {
            var args = __webViewArgs(arguments, "window.location.href");
            return _nativeWebViewGetOverrideUrlWithJS(args.html, args.url, args.js, args.regex);
          },
          connect: function(url, headerJson) {
            var connectHeaders = __connectHeaders(headerJson);
            return __ensureLegadoResponse(
              _nativeHTTPConnect(
                __requestURLFromAny(url),
                connectHeaders.headers,
                connectHeaders.replaceSourceHeaders
              ),
              url
            );
          },
          connectChain: function(url, headerJson) {
            var target = __requestURLFromAny(url);
            var chainHeaders = __headersFromAny(headerJson);
            return {
              header: function(name, value) {
                chainHeaders[String(name || "")] = String(value === undefined || value === null ? "" : value);
                return this;
              },
              headers: function(headers) {
                headers = __headersFromAny(headers);
                for (var k in headers) chainHeaders[k] = headers[k];
                return this;
              },
              get: function() { return __ensureLegadoResponse(_nativeHTTPGet(target, __lowLevelHeaders(chainHeaders)), target); },
              post: function(body) { return __ensureLegadoResponse(_nativeHTTPPost(target, body, __lowLevelHeaders(chainHeaders)), target); },
              body: function() { return __ensureLegadoResponse(_nativeHTTPGet(target, __lowLevelHeaders(chainHeaders)), target).body(); }
            };
          },
          upLoginData: function(value) {
            var current = {};
            try {
              var stored = source.getLoginInfoMap();
              for (var storedKey in stored) {
                if (Object.prototype.hasOwnProperty.call(stored, storedKey)) current[storedKey] = stored[storedKey];
              }
            } catch (_) {}
            if (typeof value === "string") {
              try { value = JSON.parse(value); } catch (_) { value = {}; }
            }
            if (value && typeof value === "object") {
              if (typeof value.__legadoToPlainObject === "function") value = value.__legadoToPlainObject();
              for (var loginKey in value) {
                if (Object.prototype.hasOwnProperty.call(value, loginKey)) current[loginKey] = value[loginKey];
              }
            }
            return source.putLoginInfo(current);
          },
          refreshExplore: function() {
            if (typeof _nativeLog === "function") _nativeLog("[refreshExplore] requested");
            return true;
          },
          refreshBookInfo: function() {
            if (typeof _nativeLog === "function") _nativeLog("[refreshBookInfo] requested");
            return true;
          },
          refreshBookToc: function() {
            if (typeof _nativeLog === "function") _nativeLog("[refreshBookToc] requested");
            return true;
          },
          refreshContent: function() {
            if (typeof _nativeLog === "function") _nativeLog("[refreshContent] requested");
            return true;
          },
          put: function(k, v) {
            var keyText = String(k || "");
            if (keyText === "bookName" || keyText === "title") {
              if (typeof _nativeLog === "function") _nativeLog("[java.put] " + keyText + " is a computed Android alias");
            }
            var scopeName = __javaVariableScope();
            // AnalyzeUrl has no source fallback: with neither chapter nor
            // ruleData, Android's put() returns the value without storing it.
            return scopeName === null ? v : __putScoped(scopeName, keyText, v);
          },
          get: function(k, headers) {
            var keyText = String(k || "");
            if (arguments.length > 1 || (headers !== undefined && headers !== null) || /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(keyText) || keyText.indexOf("/") === 0) {
              return __ensureLegadoResponse(_nativeHTTPGet(__requestURLFromAny(k), __lowLevelHeaders(headers)), k);
            }
            if (keyText === "bookName") return String(__legadoBook.bookName || __legadoBook.name || __legadoBook.title || "");
            if (keyText === "title") return String(__legadoChapter.title || "");
            var scopes = __javaVariableScopes();
            for (var scopeIndex = 0; scopeIndex < scopes.length; scopeIndex++) {
              var stored = __getScoped(scopes[scopeIndex], keyText);
              if (stored !== undefined && stored !== null && String(stored) !== "") return stored;
            }
            return "";
          },
          strToBytes: function(str, charset) {
            return _nativeStrToBytes(String(str === undefined || str === null ? "" : str), String(charset || "UTF-8"));
          },
          bytesToStr: function(bytes, charset) {
            return _nativeBytesToStr(bytes, String(charset || "UTF-8"));
          },
          hexDecodeToByteArray: function(hex) {
            return _nativeHexDecodeToByteArray(String(hex || ""));
          },
          hexDecodeToString: function(hex) {
            return _nativeHexDecodeToString(String(hex || ""));
          },
          hexEncodeToString: function(text) {
            return _nativeHexEncodeToString(String(text === undefined || text === null ? "" : text));
          },
          hexDecode: function(hex) {
            return _nativeHexDecodeToString(String(hex || ""));
          },
          hexEncode: function(text) {
            return _nativeHexEncodeToString(String(text === undefined || text === null ? "" : text));
          },
          timeFormatUTC: function(time, format, sh) {
            return _nativeTimeFormatUTC(Number(time || 0), String(format || "yyyy/MM/dd HH:mm"), Number(sh || 0));
          },
          timeFormat: function(time) {
            return _nativeTimeFormat(Number(time || 0));
          },
          dateFormat: function(time, format) {
            var timestamp = (time === undefined || time === null) ? Date.now() : Number(time);
            return _nativeTimeFormatUTC(timestamp, String(format || "yyyy/MM/dd HH:mm"), 0);
          },
          t2s: function(text) {
            return _nativeT2S(String(text === undefined || text === null ? "" : text));
          },
          s2t: function(text) {
            return _nativeS2T(String(text === undefined || text === null ? "" : text));
          },
          toast: function(_) {},
          longToast: function(_) {},
          log: function(msg) {
            if (typeof _nativeLog === "function") _nativeLog(String(msg || ""));
            return msg;
          },
          md5Encode: function(str) { return _nativeMD5(String(str || "")); },
          md5Encode16: function(str) { return _nativeMD5_16(String(str || "")); },
          digestHex: function(data, algorithm) { return _nativeDigestHex(String(data || ""), String(algorithm || "MD5")); },
          digestBase64Str: function(data, algorithm) { return _nativeDigestBase64Str(String(data || ""), String(algorithm || "MD5")); },
          HMacHex: function(data, algorithm, key) { return _nativeHmacHex(String(data || ""), String(algorithm || "SHA256"), String(key || "")); },
          HMacBase64: function(data, algorithm, key) { return _nativeHMacBase64(String(data || ""), String(algorithm || "SHA256"), String(key || "")); },
          hmacSHA1: function(data, key) { return _nativeHmacHex(String(data || ""), "SHA1", String(key || "")); },
          hmacSHA256: function(data, key) { return _nativeHmacHex(String(data || ""), "SHA256", String(key || "")); },
          createSymmetricCrypto: function(trans, key, iv) {
            var algo = String(trans || "").toUpperCase();
            // Android's overload accepts byte[] key/iv and decrypts byte[] input.
            // Keep those bytes intact instead of coercing NativeArray values to
            // comma-separated strings (which changes the AES key material).
            if (Array.isArray(key) || Array.isArray(iv)) {
              var byteKey = Array.isArray(key) ? key : java.strToBytes(String(key || ""), "UTF-8");
              var byteIV = Array.isArray(iv) ? iv : java.strToBytes(String(iv || ""), "UTF-8");
              function decryptByteArray(data) {
                var input = Array.isArray(data)
                  ? data
                  : java.base64DecodeToByteArray(String(data || ""), 0);
                return _nativeSymmetricDecryptBytes(input, algo, byteKey, byteIV);
              }
              function decryptText(data) {
                return java.bytesToStr(decryptByteArray(data), "UTF-8");
              }
              return {
                // Image rules need the Java decrypt(byte[]) overload's original bytes.
                decrypt: function(data) {
                  return Array.isArray(data) ? decryptByteArray(data) : decryptText(data);
                },
                decryptStr: decryptText
              };
            }
            var k = String(key || "");
            var i = String(iv || "");
            return {
              encrypt: function(data) { return _nativeSymmetricEncrypt(String(data || ""), algo, k, i); },
              encryptBase64: function(data) { return _nativeSymmetricEncrypt(String(data || ""), algo, k, i); },
              encryptHex: function(data) {
                var encoded = _nativeSymmetricEncrypt(String(data || ""), algo, k, i);
                var bytes = java.base64DecodeToByteArray(encoded, 0);
                var output = "";
                for (var j = 0; j < bytes.length; j++) {
                  var value = Number(bytes[j]) & 255;
                  output += (value < 16 ? "0" : "") + value.toString(16);
                }
                return output;
              },
              decrypt: function(data) { return _nativeSymmetricDecrypt(String(data || ""), algo, k, i); },
              decryptStr: function(data) { return _nativeSymmetricDecrypt(String(data || ""), algo, k, i); }
            };
          },
          aesDecodeToByteArray: function(data, key, transformation, iv) {
            return java.strToBytes(java.createSymmetricCrypto(transformation, key, iv).decryptStr(String(data || "")), "UTF-8");
          },
          aesDecodeToString: function(data, key, transformation, iv) {
            return java.createSymmetricCrypto(transformation, key, iv).decryptStr(String(data || ""));
          },
          aesDecodeArgsBase64Str: function(data, key, mode, padding, iv) {
            var decodedKey = java.bytesToStr(java.base64DecodeToByteArray(String(key || ""), 0), "UTF-8");
            var decodedIV = java.bytesToStr(java.base64DecodeToByteArray(String(iv || ""), 0), "UTF-8");
            return java.createSymmetricCrypto("AES/" + mode + "/" + padding, decodedKey, decodedIV).decryptStr(String(data || ""));
          },
          aesBase64DecodeToByteArray: function(data, key, transformation, iv) {
            return java.aesDecodeToByteArray(data, key, transformation, iv);
          },
          aesBase64DecodeToString: function(data, key, transformation, iv) {
            // ★ 对标 Android `JsEncodeUtils.aesBase64DecodeToString(str, key, transformation, iv)`（4 参）。
            // 我们早年另外加过一个 3 参的 (data, key, iv)，同名键在对象字面量里会被后定义覆盖，
            // 于是 4 参调用把 transformation 当成了 iv —— 全免漫画的目录因此解密失败、章节列表为空。
            if (iv === undefined || iv === null) {
              return java.aesDecodeToString(data, key, "AES/CBC/PKCS5Padding", transformation);
            }
            return java.aesDecodeToString(data, key, transformation, iv);
          },
          aesEncodeToByteArray: function(data, key, transformation, iv) {
            var encoded = java.createSymmetricCrypto(transformation, key, iv).encrypt(String(data || ""));
            return java.base64DecodeToByteArray(encoded, 0);
          },
          aesEncodeToString: function(data, key, transformation, iv) {
            return java.createSymmetricCrypto(transformation, key, iv).encrypt(String(data || ""));
          },
          aesEncodeToBase64ByteArray: function(data, key, transformation, iv) {
            return java.strToBytes(java.createSymmetricCrypto(transformation, key, iv).encryptBase64(String(data || "")), "UTF-8");
          },
          aesEncodeToBase64String: function(data, key, transformation, iv) {
            return java.createSymmetricCrypto(transformation, key, iv).encryptBase64(String(data || ""));
          },
          aesEncodeArgsBase64Str: function(data, key, mode, padding, iv) {
            return java.createSymmetricCrypto("AES/" + mode + "/" + padding, key, iv).encryptBase64(String(data || ""));
          },
          desDecodeToString: function(data, key, transformation, iv) {
            return java.createSymmetricCrypto(transformation, key, iv).decryptStr(String(data || ""));
          },
          desBase64DecodeToString: function(data, key, transformation, iv) {
            return java.desDecodeToString(data, key, transformation, iv);
          },
          desEncodeToString: function(data, key, transformation, iv) {
            return java.createSymmetricCrypto(transformation, key, iv).encrypt(String(data || ""));
          },
          desEncodeToBase64String: function(data, key, transformation, iv) {
            return java.createSymmetricCrypto(transformation, key, iv).encryptBase64(String(data || ""));
          },
          tripleDESDecodeStr: function(data, key, mode, padding, iv) {
            return java.createSymmetricCrypto("DESede/" + mode + "/" + padding, key, iv).decryptStr(String(data || ""));
          },
          tripleDESDecodeArgsBase64Str: function(data, key, mode, padding, iv) {
            var decodedKey = java.bytesToStr(java.base64DecodeToByteArray(String(key || ""), 0), "UTF-8");
            return java.createSymmetricCrypto("DESede/" + mode + "/" + padding, decodedKey, iv).decryptStr(String(data || ""));
          },
          tripleDESEncodeBase64Str: function(data, key, mode, padding, iv) {
            return java.createSymmetricCrypto("DESede/" + mode + "/" + padding, key, iv).encryptBase64(String(data || ""));
          },
          tripleDESEncodeArgsBase64Str: function(data, key, mode, padding, iv) {
            var decodedKey = java.bytesToStr(java.base64DecodeToByteArray(String(key || ""), 0), "UTF-8");
            return java.createSymmetricCrypto("DESede/" + mode + "/" + padding, decodedKey, iv).encryptBase64(String(data || ""));
          },
          createAsymmetricCrypto: function(trans) {
            var t = String(trans || "");
            var publicKey = "";
            var privateKey = "";
            function keyFor(usePublicKey) {
              return usePublicKey ? publicKey : privateKey;
            }
            return {
              setPublicKey: function(key) { publicKey = String(key || ""); return this; },
              setPrivateKey: function(key) { privateKey = String(key || ""); return this; },
              encrypt: function(data, usePublicKey) {
                var usePublic = usePublicKey !== false;
                return _nativeAsymmetricEncrypt(String(data || ""), t, keyFor(usePublic), usePublic);
              },
              encryptBase64: function(data, usePublicKey) {
                return this.encrypt(data, usePublicKey);
              },
              encryptHex: function(data, usePublicKey) {
                var usePublic = usePublicKey !== false;
                return _nativeAsymmetricEncryptHex(String(data || ""), t, keyFor(usePublic), usePublic);
              },
              decrypt: function(data, usePublicKey) {
                var usePublic = usePublicKey !== false;
                return _nativeAsymmetricDecrypt(String(data || ""), t, keyFor(usePublic), usePublic);
              },
              decryptStr: function(data, usePublicKey) {
                return this.decrypt(data, usePublicKey);
              }
            };
          },
          createSign: function(algorithm) {
            var a = String(algorithm || "");
            var publicKey = "";
            var privateKey = "";
            return {
              setPublicKey: function(key) { publicKey = String(key || ""); return this; },
              setPrivateKey: function(key) { privateKey = String(key || ""); return this; },
              sign: function(data) { return _nativeSign(String(data || ""), a, privateKey); },
              signHex: function(data) { return _nativeSignHex(String(data || ""), a, privateKey); },
              verify: function(data, signature) {
                return _nativeVerify(String(data || ""), String(signature || ""), a, publicKey || privateKey);
              }
            };
          },
          downloadFile: function(url, headers) {
            return _nativeDownloadFile(__absoluteLegadoURL(url), __mergeSourceHeaders(headers));
          },
          refreshTocUrl: function() {
            var bookUrl = String(__legadoBook.bookUrl || __legadoBook.url || __legadoBook.tocUrl || __legadoBook.chapterListUrl || baseUrl || "");
            if (typeof _nativeRefreshTocUrl === "function" && bookUrl) {
              var refreshed = _nativeRefreshTocUrl(__sourceKey, bookUrl, __legadoBook);
              if (refreshed) {
                __legadoBook.tocUrl = String(refreshed);
                __legadoBook.chapterListUrl = String(refreshed);
                return String(refreshed);
              }
            }
            return String(__legadoBook.tocUrl || __legadoBook.chapterListUrl || __legadoBook.bookUrl || __legadoBook.url || baseUrl || "");
          },
          readTxtFile: function(path, charsetName) {
            return _nativeReadTxtFile(String(path || ""), String(charsetName || ""));
          },
          deleteFile: function(path) {
            return _nativeCacheDeleteFile(String(path || ""));
          },
          unzipFile: function(path) {
            return _nativeUnzipFile(String(path || ""));
          },
          unrarFile: function(path, password) {
            return _nativeUnrarFile(String(path || ""), String(password || ""));
          },
          un7zFile: function(path, password) {
            return _nativeUn7zFile(String(path || ""), String(password || ""));
          },
          unArchiveFile: function(path) {
            return _nativeUnArchiveFile(String(path || ""));
          },
          getZipStringContent: function(url, entry, charsetName) {
            return _nativeGetZipStringContent(String(url || ""), String(entry || ""), String(charsetName || ""));
          },
          getRarStringContent: function(url, entry, charsetName, password) {
            return _nativeGetRarStringContent(String(url || ""), String(entry || ""), String(charsetName || ""), String(password || ""));
          },
          get7zStringContent: function(url, entry, charsetName, password) {
            return _nativeGet7zStringContent(String(url || ""), String(entry || ""), String(charsetName || ""), String(password || ""));
          },
          getTxtInFolder: function(path) {
            return _nativeGetTxtInFolder(String(path || ""));
          },
          toast: function(msg) { _nativeToast(String(msg || ""), 0); },
          longToast: function(msg) { _nativeToast(String(msg || ""), 1); },
          htmlFormat: function(html) { return _nativeHtmlFormat(String(html || "")); },
          openUrl: function(url, mimeType) {
            var u = String(url || "");
            if (u) _nativeOpenUrl(u, String(mimeType || ""));
            return u;
          },
          open: function(type, url, title) {
            var target = arguments.length > 1 ? url : type;
            var u = __absoluteLegadoURL(target);
            if (u) _nativeOpenUrl(u, "");
            return u;
          },
          copyText: function(text) {
            var value = String(text === undefined || text === null ? "" : text);
            _nativeCopyText(value);
            return true;
          },
          showPhoto: function(url) {
            var u = __absoluteLegadoURL(url);
            if (u) _nativeOpenUrl(u, "image/*");
            return u;
          },
          __browserUserAgent: function(value) {
            if (!value) return "";
            if (typeof value === "string") return value;
            return String(value.userAgent || value.ua || "");
          },
          showBrowser: function(url, html, js, options) {
            var u = String(url || "");
            if (u) u = __absoluteLegadoURL(u);
            _nativeShowBrowser(
              u || "",
              String(html === undefined || html === null ? "" : html),
              String(js === undefined || js === null ? "" : js),
              String(options === undefined || options === null ? "" : options)
            );
            return u || "";
          },
          startBrowser: function(url, title, userAgent) {
            var u = __absoluteLegadoURL(url);
            if (u) _nativeStartBrowser(u, String(title || ""), this.__browserUserAgent(userAgent));
            return u;
          },
          startBrowserDp: function(url, title, userAgent) {
            var u = __absoluteLegadoURL(url);
            if (u) _nativeStartBrowser(u, String(title || ""), this.__browserUserAgent(userAgent));
            return u;
          },
          showReadingBrowser: function(url, title, userAgent) {
            var u = __absoluteLegadoURL(url);
            if (u) _nativeStartBrowser(u, String(title || ""), this.__browserUserAgent(userAgent));
            return u;
          },
          startBrowserAwait: function(url, title, refetchAfterSuccess, userAgent) {
            var u = __absoluteLegadoURL(url);
            return __wrapLegadoResponse(_nativeStartBrowserAwait(u, String(title || ""), refetchAfterSuccess !== false, this.__browserUserAgent(userAgent)));
          },
          getVerificationCode: function(imageUrl) {
            var u = __absoluteLegadoURL(imageUrl);
            return _nativeGetVerificationCode(u);
          },
          queryTTF: function(data, useCache) {
            return __queryTTFObject(_nativeQueryTTF(data, useCache !== false, __sourceHeaders));
          },
          queryBase64TTF: function(data) {
            return this.queryTTF(data, true);
          },
          replaceFont: function(text, errorQueryTTF, correctQueryTTF, filter) {
            return _nativeReplaceFont(
              String(text === undefined || text === null ? "" : text),
              __queryTTFID(errorQueryTTF),
              __queryTTFID(correctQueryTTF),
              filter === true
            );
          },
          getFile: function(path) {
            return _nativeJavaGetFile(String(path || ""));
          },
          readFile: function(path) {
            return _nativeJavaReadFile(String(path || ""));
          },
          base64DecodeToByteArray: function(input, flags) {
            return _nativeBase64DecodeToByteArray(String(input === undefined || input === null ? "" : input), Number(flags || 0));
          },
          toNumChapter: function(s) {
            return _nativeToNumChapter(String(s || ""));
          },
          toURL: function(urlStr) {
            return _nativeToURL(String(urlStr || ""));
          },
          randomUUID: function() {
            return _nativeRandomUUID();
          },
          random: function(min, max) {
            if (arguments.length >= 2) {
              var lower = Number(min || 0);
              var upper = Number(max || 0);
              if (upper < lower) { var temp = lower; lower = upper; upper = temp; }
              return lower + Math.random() * (upper - lower);
            }
            return Math.random();
          },
          randomInt: function(min, max) {
            var lower = Math.ceil(Number(min || 0));
            var upper = Math.floor(Number(max === undefined ? min : max));
            if (arguments.length < 2) {
              lower = 0;
            }
            if (upper < lower) { var temp = lower; lower = upper; upper = temp; }
            return Math.floor(lower + Math.random() * (upper - lower + 1));
          },
          androidId: function() {
            return _nativeAndroidId();
          },
          deviceID: function() {
            return _nativeAndroidId();
          },
          getSource: function() {
            return source;
          },
          readBookConfig: function() {
            return {
              name: "",
              textColor: "FF333333",
              textColorNight: "FFCCCCCC",
              bgStr: "#EEEEEE",
              bgStrNight: "#000000",
              bgAlpha: 100,
              textSize: 20,
              letterSpacing: 0.1,
              lineSpacingExtra: 12,
              paragraphSpacing: 2
            };
          },
          getReadBookConfig: function() {
            return JSON.stringify(this.readBookConfig());
          },
          getReadBookConfigMap: function() {
            return __wrapJavaMap(this.readBookConfig());
          },
          getThemeMode: function() {
            var isNight = typeof _nativeIsNightTheme === "function" ? !!_nativeIsNightTheme() : false;
            return isNight ? "1" : "0";
          },
          getThemeConfig: function() {
            var isNight = typeof _nativeIsNightTheme === "function" ? !!_nativeIsNightTheme() : false;
            return JSON.stringify({
              themeName: isNight ? "夜间" : "默认",
              isNightTheme: isNight,
              primaryColor: isNight ? "#1C1C1E" : "#007AFF",
              accentColor: "#007AFF",
              backgroundColor: isNight ? "#000000" : "#FFFFFF",
              bottomBackground: isNight ? "#1C1C1E" : "#F2F2F7",
              transparentNavBar: false,
              backgroundImgPath: null,
              backgroundImgBlur: 0
            });
          },
          getThemeConfigMap: function() {
            var isNight = typeof _nativeIsNightTheme === "function" ? !!_nativeIsNightTheme() : false;
            return __wrapJavaMap({
              themeName: isNight ? "夜间" : "默认",
              isNightTheme: isNight,
              primaryColor: isNight ? "#1C1C1E" : "#007AFF",
              accentColor: "#007AFF",
              backgroundColor: isNight ? "#000000" : "#FFFFFF",
              bottomBackground: isNight ? "#1C1C1E" : "#F2F2F7",
              transparentNavBar: false,
              backgroundImgPath: null,
              backgroundImgBlur: 0
            });
          },
          getRule: function(key) {
            var store = __legadoGlobal.__ruleStore || {};
            return store[String(key || "")] || "";
          },
          setRule: function(key, value) {
            var store = __legadoGlobal.__ruleStore || {};
            store[String(key || "")] = String(value === undefined || value === null ? "" : value);
            __legadoGlobal.__ruleStore = store;
            return store[String(key || "")];
          },
          aesDecodeStr: function(data, key, iv) {
            return _nativeAesDecryptCBC(String(data || ""), String(key || ""), String(iv || ""));
          },
          aesEncodeStr: function(data, key, iv) {
            return _nativeAesEncryptCBC(String(data || ""), String(key || ""), String(iv || ""));
          },
          getWebViewUA: function() {
            return _nativeGetWebViewUA();
          },
          logType: function(any) {
            return _nativeLogType(any);
          },
          getZipByteArrayContent: function(url, path) {
            return _nativeGetZipByteArrayContent(String(url || ""), String(path || ""));
          },
          getRarByteArrayContent: function(url, path) {
            return _nativeGetRarByteArrayContent(String(url || ""), String(path || ""));
          },
          get7zByteArrayContent: function(url, path) {
            return _nativeGet7zByteArrayContent(String(url || ""), String(path || ""));
          },
          base64Decode: function(str, charsetOrFlags) {
            var input = String(str === undefined || str === null ? "" : str);
            var arg2 = charsetOrFlags;
            if (typeof arg2 === "number") {
              return _nativeBase64DecodeWithFlags(input, Number(arg2));
            }
            if (arg2 !== undefined && arg2 !== null && typeof arg2 !== "number") {
              arg2 = String(arg2);
              if (_nativeBase64DecodeWithCharset) return _nativeBase64DecodeWithCharset(input, arg2);
            }
            return _nativeBase64Decode(input);
          },
          base64Decoder: function(str, charsetOrFlags) {
            return java.base64Decode(str, charsetOrFlags);
          },
          base64Encode: function(str, flags) {
            var input = String(str === undefined || str === null ? "" : str);
            // Android parity (oracle/base64-overload): the 1-arg overload
            // defaults to flags=2 (NO_WRAP); an explicit flags value,
            // including 0 (DEFAULT, wraps), is passed through untouched.
            // Discriminate by arity, not falsiness: flags=0 must keep wrapping.
            if (arguments.length < 2) {
              if (Array.isArray(str)) {
                return _nativeBase64EncodeBytes(str, 2);
              }
              return _nativeBase64Encode(input, 2);
            }
            var normalizedFlags = Number(flags || 0);
            if (Array.isArray(str)) {
              return _nativeBase64EncodeBytes(str, normalizedFlags);
            }
            // ★ t8 对齐：传递 flags 给原生层（支持 NO_WRAP / URL_SAFE）
            return _nativeBase64Encode(input, normalizedFlags);
          },
          getCookie: function(tag, key) {
            var t = String(tag || "");
            if (arguments.length > 1 && key !== undefined && key !== null) {
              return __cookieValue(_nativeCookieGet(t), String(key));
            }
            return _nativeCookieGet(t);
          },
          setCookie: function(tag, cookieStr) {
            return _nativeCookieSet(String(tag || ""), String(cookieStr || ""));
          },
          replaceCookie: function(tag, cookies) {
            return _nativeCookieReplace(String(tag || ""), String(cookies || ""));
          },
          removeCookie: function(tag, key) {
            var t = String(tag || "");
            if (arguments.length > 1 && key !== undefined && key !== null && String(key)) {
              return _nativeCookieReplace(t, __cookieWithout(_nativeCookieGet(t), String(key)));
            }
            return _nativeCookieRemove(t);
          },
          importScript: function(path) {
            return _nativeCacheImportScript(String(path || ""));
          },
          cacheFile: function(url, saveTime) {
            return _nativeCacheCacheFile(String(url || ""), Number(saveTime || 0));
          },
          singleFlight: function(name, action, timeoutMs) {
            if (typeof timeoutMs === "undefined" || timeoutMs === null) timeoutMs = 15000;
            _nativeSingleFlight(String(name || ""), action, Number(timeoutMs));
          },
          lock: function(name, action, timeoutMs) {
            if (typeof timeoutMs === "undefined" || timeoutMs === null) timeoutMs = 15000;
            _nativeLock(String(name || ""), action, Number(timeoutMs));
          },
          tick: function(name) {
            return _nativeTick(String(name || ""));
          },
          cacheContent: function(chapter, content) {
            if (typeof _nativeCacheContent === "function") {
              var res = _nativeCacheContent(chapter, content !== undefined && content !== null ? String(content) : "");
              if (res && res.__error) {
                var error = new Error(String(res.__error));
                error.toString = function() { return error.message; };
                throw error;
              }
              return Boolean(res && res.success);
            }
            var err = new Error("java.cacheContent 只能在批量正文规则中调用");
            err.toString = function() { return err.message; };
            throw err;
          }
        };
        // Android binds the concrete execution object as `java`.  Keep the
        // shared native services above, then narrow identity/surface only at
        // this boundary instead of introducing three large Swift facades.
        try {
          Object.defineProperty(java, "util", {
            get: function() { return Packages.java.util; },
            enumerable: false,
            configurable: true
          });
        } catch (_) {}
        function __configureLegadoJavaExecutionContext() {
          __ensureFunction(source, "getSource", function() { return source; });
          __ensureFunction(source, "getKey", function() { return String(source.key || __sourceKey); });
          __ensureFunction(source, "getTag", function() { return String(source.bookSourceName || ""); });
          if (__legadoJavaExecutionContext === "analyze-url") {
            delete java.getString;
            delete java.getStringList;
            delete java.getElement;
            delete java.getElements;
            delete java.setContent;
            delete java.setResult;
            delete java.setBaseUrl;
            delete java.setRedirectUrl;
            java.ruleUrl = String(__legadoRuntimeParams.ruleUrl || __legadoRuntimeParams.ruleURL || "");
            java.url = String(__legadoRuntimeParams.url || responseUrl || "");
            java.type = __legadoRuntimeParams.type === undefined ? null : __legadoRuntimeParams.type;
            java.getSource = function() { return source; };
            // AnalyzeUrl.evalJS does not bind these AnalyzeRule variables.
            // Keep the private chapter object above for scope storage, but do
            // not leak it into the URL evaluator's JavaScript environment.
            book = __legadoRuntimeParams.hasBookContext === true ? __legadoBook : null;
            chapter = undefined;
            title = undefined;
            src = undefined;
            nextChapterUrl = undefined;
            rssArticle = undefined;
            return;
          }
          if (__legadoJavaExecutionContext === "base-source") {
            var __baseSourceAnalyzeOnly = {
              getString: true,
              getStringList: true,
              getElement: true,
              getElements: true,
              setContent: true,
              setResult: true,
              setBaseUrl: true,
              setRedirectUrl: true
            };
            var __baseSourceGet = source.get;
            var __baseSourceJavaGet = java.get;
            for (var __javaKey in java) {
              if (!Object.prototype.hasOwnProperty.call(java, __javaKey)
                  || __baseSourceAnalyzeOnly[__javaKey]
                  || typeof source[__javaKey] === "function") continue;
              source[__javaKey] = java[__javaKey];
            }
            for (var __hiddenKey in __baseSourceAnalyzeOnly) {
              if (Object.prototype.hasOwnProperty.call(__baseSourceAnalyzeOnly, __hiddenKey)) {
                delete source[__hiddenKey];
              }
            }
            // Android 的 BaseSource 没有 putVariable，默认保持这一对照行为（见 oracle 契约测试）。
            // 兼容：部分书源（如 syiism聚合 的 SET 辅助函数）在自己的 jsLib/loginUrl 里直接调用
            // source.putVariable(...) 保存配置；这类书源不保留别名，登录页的 ✔ 保存会 TypeError，
            // 无法录入网关 apikey。只对源码里明确出现这个调用的书源放开。
            var __sourceUsesPutVariable = false;
            try {
              __sourceUsesPutVariable = String(source.jsLib || "").indexOf("source.putVariable(") >= 0
                || String(source.loginUrl || "").indexOf("source.putVariable(") >= 0;
            } catch (__putVariableProbeError) {}
            if (!__sourceUsesPutVariable) { delete source.putVariable; }
            source.getSource = function() { return source; };
            // BaseSource.get(String) wins over JsExtensions.get(String, Map)
            // for one argument; retain the common HTTP overload for two.
            source.get = function(k, headers) {
              if (arguments.length > 1) {
                return __baseSourceJavaGet.apply(java, arguments);
              }
              return typeof __baseSourceGet === "function"
                ? __baseSourceGet.call(source, k)
                : __getScoped("source", k);
            };
            try {
              Object.defineProperty(source, "util", {
                get: function() { return Packages.java.util; },
                enumerable: false,
                configurable: true
              });
            } catch (_) {}
            java = source;
            key = undefined;
            page = undefined;
            // BaseSource.evalJS has only source/baseUrl/cookie/cache by
            // default, but Android permits bindingsConfig to add model
            // values such as book, result, and src. Preserve only values
            // explicitly supplied by the caller.
            book = __legadoRuntimeParams.hasBookContext === true ? __legadoBook : undefined;
            chapter = __legadoRuntimeParams.hasChapterContext === true ? __legadoChapter : undefined;
            result = __legadoRuntimeParams.hasBaseSourceResultContext === true ? result : undefined;
            title = undefined;
            src = __legadoRuntimeParams.src === undefined ? undefined : __legadoRuntimeParams.src;
            nextChapterUrl = undefined;
            rssArticle = undefined;
            return;
          }
          // AnalyzeRule exposes nullable model bindings exactly as the
          // Kotlin binding table does; empty Swift dictionaries are not a
          // substitute for a missing Book/BookChapter/RuleData object.
          book = __legadoRuntimeParams.hasBookContext === true ? __legadoBook : null;
          chapter = __legadoRuntimeParams.hasChapterContext === true ? __legadoChapter : null;
          title = __legadoRuntimeParams.hasChapterContext === true
            ? (__legadoChapter.title === undefined ? null : __legadoChapter.title)
            : null;
          nextChapterUrl = __legadoRuntimeParams.hasChapterContext === true
            ? (__legadoRuntimeParams.nextChapterUrl || __legadoRuntimeParams.nextChapterURL || __legadoChapter.nextChapterUrl || __legadoChapter.nextChapterURL || null)
            : null;
          rssArticle = __legadoRuntimeParams.hasRssArticleContext === true ? rssArticle : null;
          chapters = __legadoRuntimeParams.chapters || (__legadoRuntimeParams.extras && __legadoRuntimeParams.extras.chapters) || null;
        }
        // 新版发现筛选：`infoMap` 是「控件标题 → 当前值」，由 Swift 经 exploreInfoMap 传入并持久化；
        // `java.refreshExplore()` 只记录"要求刷新"，由发现页在动作结束后重新生成菜单。
        // 刷新标记放在对象里：全局导出只拷贝引用，布尔值会变成拷贝而改不到。
        var __exploreState = { refresh: false };
        var infoMap = {};
        (function __installExploreInfoMap() {
          var raw = __legadoRuntimeParams.exploreInfoMap;
          var stored = {};
          try { stored = typeof raw === "string" ? JSON.parse(raw || "{}") : (raw || {}); } catch (_) { stored = {}; }
          for (var storedKey in stored) {
            if (Object.prototype.hasOwnProperty.call(stored, storedKey)) infoMap[storedKey] = stored[storedKey];
          }
          function hide(name, fn) {
            try { Object.defineProperty(infoMap, name, { value: fn, enumerable: false, configurable: true, writable: true }); } catch (_) {}
          }
          hide("get", function(key) { return infoMap[key]; });
          hide("put", function(key, value) { infoMap[key] = value; return value; });
          hide("remove", function(key) { var old = infoMap[key]; delete infoMap[key]; return old; });
          hide("containsKey", function(key) { return Object.prototype.hasOwnProperty.call(infoMap, key); });
          // 脚本里常在生成菜单末尾调用 infoMap.save()；持久化由发现页在动作结束后统一完成，这里只需存在。
          hide("save", function() { return infoMap; });
          hide("saveNow", function() { return infoMap; });
        })();
        // base-source 上下文里 `java` 就是 `source`（与 Android 一致），而 `source.refreshExplore`
        // 原来是只打日志的空实现；两处都要换成真正记录刷新请求的实现。
        var __exploreRefresh = function() {
          __exploreState.refresh = true;
          if (typeof _nativeLog === "function") _nativeLog("[refreshExplore] requested");
        };
        java.refreshExplore = __exploreRefresh;
        source.refreshExplore = __exploreRefresh;
        __configureLegadoJavaExecutionContext();
        // The original bootstrap declared these helpers in the executable's
        // global scope.  Keep that public helper surface intact while the
        // runtime metadata itself stays private to this evaluation closure.
        // __currentValue, clearAll, define, keyFor, normalizedElementIndex and removeAt
        // never resolved in this closure: eval threw ReferenceError, or only
        // re-assigned an existing global to itself on the same global object.
        try { __legadoPublicGlobal.Get = Get; } catch (_) {}
        try { __legadoPublicGlobal.Map = Map; } catch (_) {}
        try { __legadoPublicGlobal.__absoluteLegadoURL = __absoluteLegadoURL; } catch (_) {}
        try { __legadoPublicGlobal.__absoluteLegadoURLSyntax = __absoluteLegadoURLSyntax; } catch (_) {}
        try { __legadoPublicGlobal.__ancestorNodes = __ancestorNodes; } catch (_) {}
        try { __legadoPublicGlobal.__androidCoerceModelField = __androidCoerceModelField; } catch (_) {}
        try { __legadoPublicGlobal.__androidObjectFieldJSON = __androidObjectFieldJSON; } catch (_) {}
        try { __legadoPublicGlobal.__applyTextRegex = __applyTextRegex; } catch (_) {}
        try { __legadoPublicGlobal.__bindAndroidMutableFields = __bindAndroidMutableFields; } catch (_) {}
        try { __legadoPublicGlobal.__coerceRequestURLFromValue = __coerceRequestURLFromValue; } catch (_) {}
        try { __legadoPublicGlobal.__configureLegadoJavaExecutionContext = __configureLegadoJavaExecutionContext; } catch (_) {}
        try { __legadoPublicGlobal.__connectHeaders = __connectHeaders; } catch (_) {}
        try { __legadoPublicGlobal.__cookiePairs = __cookiePairs; } catch (_) {}
        try { __legadoPublicGlobal.__cookieValue = __cookieValue; } catch (_) {}
        try { __legadoPublicGlobal.__cookieWithout = __cookieWithout; } catch (_) {}
        try { __legadoPublicGlobal.__currentSourceHeaders = __currentSourceHeaders; } catch (_) {}
        try { __legadoPublicGlobal.__decodeURLComponentPart = __decodeURLComponentPart; } catch (_) {}
        try { __legadoPublicGlobal.__ensureFunction = __ensureFunction; } catch (_) {}
        try { __legadoPublicGlobal.__ensureLegadoResponse = __ensureLegadoResponse; } catch (_) {}
        try { __legadoPublicGlobal.__ensureLegadoResponseArray = __ensureLegadoResponseArray; } catch (_) {}
        try { __legadoPublicGlobal.__ensurePackagePath = __ensurePackagePath; } catch (_) {}
        try { __legadoPublicGlobal.__getScoped = __getScoped; } catch (_) {}
        try { __legadoPublicGlobal.__headersFromAny = __headersFromAny; } catch (_) {}
        try { __legadoPublicGlobal.__htmlAttr = __htmlAttr; } catch (_) {}
        try { __legadoPublicGlobal.__htmlAttrFromString = __htmlAttrFromString; } catch (_) {}
        try { __legadoPublicGlobal.__htmlAttributeList = __htmlAttributeList; } catch (_) {}
        try { __legadoPublicGlobal.__htmlAttrs = __htmlAttrs; } catch (_) {}
        try { __legadoPublicGlobal.__htmlNodeHTML = __htmlNodeHTML; } catch (_) {}
        try { __legadoPublicGlobal.__htmlSelect = __htmlSelect; } catch (_) {}
        try { __legadoPublicGlobal.__htmlText = __htmlText; } catch (_) {}
        try { __legadoPublicGlobal.__htmlTextFromString = __htmlTextFromString; } catch (_) {}
        try { __legadoPublicGlobal.__isNativeJavaElement = __isNativeJavaElement; } catch (_) {}
        try { __legadoPublicGlobal.__isNativeJsoupNode = __isNativeJsoupNode; } catch (_) {}
        try { __legadoPublicGlobal.__javaElementRuleValues = __javaElementRuleValues; } catch (_) {}
        try { __legadoPublicGlobal.__javaGetterArrayValue = __javaGetterArrayValue; } catch (_) {}
        try { __legadoPublicGlobal.__javaGetterContentOrigin = __javaGetterContentOrigin; } catch (_) {}
        try { __legadoPublicGlobal.__javaGetterMContent = __javaGetterMContent; } catch (_) {}
        try { __legadoPublicGlobal.__javaGetterNativePayload = __javaGetterNativePayload; } catch (_) {}
        try { __legadoPublicGlobal.__javaStringRuleValues = __javaStringRuleValues; } catch (_) {}
        try { __legadoPublicGlobal.__javaTextRuleArgs = __javaTextRuleArgs; } catch (_) {}
        try { __legadoPublicGlobal.__javaVariableScope = __javaVariableScope; } catch (_) {}
        try { __legadoPublicGlobal.__javaVariableScopes = __javaVariableScopes; } catch (_) {}
        try { __legadoPublicGlobal.__jsonPathTokens = __jsonPathTokens; } catch (_) {}
        try { __legadoPublicGlobal.__jsonRuleObjects = __jsonRuleObjects; } catch (_) {}
        try { __legadoPublicGlobal.__jsonRuleValues = __jsonRuleValues; } catch (_) {}
        try { __legadoPublicGlobal.__jsonString = __jsonString; } catch (_) {}
        try { __legadoPublicGlobal.__jsoupElement = __jsoupElement; } catch (_) {}
        try { __legadoPublicGlobal.__legadoCallableNullableString = __legadoCallableNullableString; } catch (_) {}
        try { __legadoPublicGlobal.__legadoCallableNumber = __legadoCallableNumber; } catch (_) {}
        try { __legadoPublicGlobal.__legadoCallableString = __legadoCallableString; } catch (_) {}
        try { __legadoPublicGlobal.__legadoJavaImporter = __legadoJavaImporter; } catch (_) {}
        try { __legadoPublicGlobal.__legadoJavaString = __legadoJavaString; } catch (_) {}
        try { __legadoPublicGlobal.__legadoPackageNode = __legadoPackageNode; } catch (_) {}
        try { __legadoPublicGlobal.__legadoRawResponseObject = __legadoRawResponseObject; } catch (_) {}
        try { __legadoPublicGlobal.__legadoRequestURLText = __legadoRequestURLText; } catch (_) {}
        try { __legadoPublicGlobal.__legadoResponsePlainObject = __legadoResponsePlainObject; } catch (_) {}
        try { __legadoPublicGlobal.__legadoURLSearchParams = __legadoURLSearchParams; } catch (_) {}
        try { __legadoPublicGlobal.__looksLikeParseInput = __looksLikeParseInput; } catch (_) {}
        try { __legadoPublicGlobal.__looksLikeRule = __looksLikeRule; } catch (_) {}
        try { __legadoPublicGlobal.__looksLikeURL = __looksLikeURL; } catch (_) {}
        try { __legadoPublicGlobal.__lowLevelHeaders = __lowLevelHeaders; } catch (_) {}
        try { __legadoPublicGlobal.__marshalJavaStringGetterArguments = __marshalJavaStringGetterArguments; } catch (_) {}
        try { __legadoPublicGlobal.__marshalJavaStringListGetterArguments = __marshalJavaStringListGetterArguments; } catch (_) {}
        try { __legadoPublicGlobal.__mergePackageIntoImporter = __mergePackageIntoImporter; } catch (_) {}
        try { __legadoPublicGlobal.__mergeSourceHeaders = __mergeSourceHeaders; } catch (_) {}
        try { __legadoPublicGlobal.__nativeHTMLSelect = __nativeHTMLSelect; } catch (_) {}
        try { __legadoPublicGlobal.__normalizeAndroidLegacyJSLib = __normalizeAndroidLegacyJSLib; } catch (_) {}
        try { __legadoPublicGlobal.__normalizeLegadoRawResponse = __normalizeLegadoRawResponse; } catch (_) {}
        try { __legadoPublicGlobal.__normalizedIndex = __normalizedIndex; } catch (_) {}
        try { __legadoPublicGlobal.__objectScopeID = __objectScopeID; } catch (_) {}
        try { __legadoPublicGlobal.__promoteAndroidLegacyJSLibLexicals = __promoteAndroidLegacyJSLibLexicals; } catch (_) {}
        try { __legadoPublicGlobal.__putScoped = __putScoped; } catch (_) {}
        try { __legadoPublicGlobal.__putVariableScoped = __putVariableScoped; } catch (_) {}
        try { __legadoPublicGlobal.__queryTTFID = __queryTTFID; } catch (_) {}
        try { __legadoPublicGlobal.__queryTTFObject = __queryTTFObject; } catch (_) {}
        try { __legadoPublicGlobal.__removeHTMLNodeFromOwner = __removeHTMLNodeFromOwner; } catch (_) {}
        try { __legadoPublicGlobal.__requestURLFromAny = __requestURLFromAny; } catch (_) {}
        try { __legadoPublicGlobal.__scopeID = __scopeID; } catch (_) {}
        try { __legadoPublicGlobal.__selectorWithoutAttribute = __selectorWithoutAttribute; } catch (_) {}
        try { __legadoPublicGlobal.__sourceVariableObject = __sourceVariableObject; } catch (_) {}
        try { __legadoPublicGlobal.__splitLegadoURLSyntax = __splitLegadoURLSyntax; } catch (_) {}
        try { __legadoPublicGlobal.__splitRuleCandidates = __splitRuleCandidates; } catch (_) {}
        try { __legadoPublicGlobal.__stringifyRuleValue = __stringifyRuleValue; } catch (_) {}
        try { __legadoPublicGlobal.__unescapeAndroidHtml = __unescapeAndroidHtml; } catch (_) {}
        try { __legadoPublicGlobal.__webViewArgs = __webViewArgs; } catch (_) {}
        try { __legadoPublicGlobal.__wrapJavaElement = __wrapJavaElement; } catch (_) {}
        try { __legadoPublicGlobal.__wrapJavaElementCollection = __wrapJavaElementCollection; } catch (_) {}
        try { __legadoPublicGlobal.__wrapJavaList = __wrapJavaList; } catch (_) {}
        try { __legadoPublicGlobal.__wrapJavaMap = __wrapJavaMap; } catch (_) {}
        try { __legadoPublicGlobal.__wrapJsoupElements = __wrapJsoupElements; } catch (_) {}
        try { __legadoPublicGlobal.__wrapLegadoResponse = __wrapLegadoResponse; } catch (_) {}
        try { __legadoPublicGlobal.__wrapNativeJavaElement = __wrapNativeJavaElement; } catch (_) {}
        try { __legadoPublicGlobal.__wrapNativeJavaElements = __wrapNativeJavaElements; } catch (_) {}
        try { __legadoPublicGlobal.infoMap = infoMap; } catch (_) {}
        try { __legadoPublicGlobal.__exploreState = __exploreState; } catch (_) {}
        return {
          get key() { return key; }, set key(value) { key = value; },
          get page() { return page; }, set page(value) { page = value; },
          get index() { return index; }, set index(value) { index = value; },
          get baseUrl() { return baseUrl; }, set baseUrl(value) { baseUrl = value; },
          get book() { return book; }, set book(value) { book = value; },
          get chapter() { return chapter; }, set chapter(value) { chapter = value; },
          get chapters() { return chapters; }, set chapters(value) { chapters = value; },
          get filters() { return filters; }, set filters(value) { filters = value; },
          get title() { return title; }, set title(value) { title = value; },
          get content() { return content; }, set content(value) { content = value; },
          get src() { return src; }, set src(value) { src = value; },
          get rssArticle() { return rssArticle; }, set rssArticle(value) { rssArticle = value; },
          get nextChapterUrl() { return nextChapterUrl; }, set nextChapterUrl(value) { nextChapterUrl = value; },
          get speakText() { return speakText; }, set speakText(value) { speakText = value; },
          get speakSpeed() { return speakSpeed; }, set speakSpeed(value) { speakSpeed = value; },
          get voice() { return voice; }, set voice(value) { voice = value; },
          get source() { return source; }, set source(value) { source = value; },
          get infoMap() { return infoMap; }, set infoMap(value) { infoMap = value; },
          get __exploreState() { return __exploreState; }, set __exploreState(value) { __exploreState = value; },
          get requestInfo() { return requestInfo; }, set requestInfo(value) { requestInfo = value; },
          get responseUrl() { return responseUrl; }, set responseUrl(value) { responseUrl = value; },
          get responseURL() { return responseURL; }, set responseURL(value) { responseURL = value; },
          get redirectUrl() { return redirectUrl; }, set redirectUrl(value) { redirectUrl = value; },
          get redirectURL() { return redirectURL; }, set redirectURL(value) { redirectURL = value; },
          get queryInfo() { return queryInfo; }, set queryInfo(value) { queryInfo = value; },
          get cookie() { return cookie; }, set cookie(value) { cookie = value; },
          get cache() { return cache; }, set cache(value) { cache = value; },
          get java() { return java; }, set java(value) { java = value; },
          get __legadoContentWasSet() { return __legadoContentWasSet; }, set __legadoContentWasSet(value) { __legadoContentWasSet = value; },
          get __legadoInitialResult() { return __legadoInitialResult; }, set __legadoInitialResult(value) { __legadoInitialResult = value; },
          get __normalizeAndroidLegacyJSLib() { return __normalizeAndroidLegacyJSLib; },
          get __promoteAndroidLegacyJSLibLexicals() { return __promoteAndroidLegacyJSLibLexicals; }
        };
        })(params, (function() { return this; })())
        , (function() { return this; })()
        )
        """
    }

    private func legadoJSLibBootstrap(isolateSourceBinding: Bool) -> String {
        """
        var __legadoJsLibRaw = source.jsLib || "";
        if (typeof __legadoJsLibRaw === "string" && __legadoJsLibRaw.trim()) {
          var __legadoJsLibText = __legadoJsLibRaw.trim();
          var __legadoGlobal = (function() { return this; })();
          __legadoGlobal.java = java;
          __legadoGlobal.cache = cache;
          \(isolateSourceBinding ? "" : "__legadoGlobal.source = source;")
          __legadoGlobal.book = book;
          __legadoGlobal.chapter = chapter;
          __legadoGlobal.config = config;
          __legadoGlobal.result = result;
          __legadoGlobal.baseUrl = baseUrl;
          __legadoGlobal.speakText = speakText;
          __legadoGlobal.speakSpeed = speakSpeed;
          __legadoGlobal.voice = voice;
          if (typeof __legadoGlobal.__legadoBeginJSLibEvaluation !== "function") {
            __legadoGlobal.__legadoBeginJSLibEvaluation = function() {
              var keys = Object.getOwnPropertyNames(this);
              var values = Object.create(null);
              var present = Object.create(null);
              for (var i = 0; i < keys.length; i++) {
                var key = keys[i];
                present[key] = true;
                try { values[key] = this[key]; } catch (_) { values[key] = undefined; }
              }
              this.__legadoJSLibEvaluationSnapshot = { keys: keys, present: present, values: values };
            };
            __legadoGlobal.__legadoEndJSLibEvaluation = function() {
              var snapshot = this.__legadoJSLibEvaluationSnapshot;
              this.__legadoJSLibEvaluationSnapshot = null;
              if (!snapshot) return;
              var currentKeys = Object.getOwnPropertyNames(this);
              for (var i = 0; i < currentKeys.length; i++) {
                var currentKey = currentKeys[i];
                if (!snapshot.present[currentKey]) {
                  try { delete this[currentKey]; } catch (_) {}
                }
              }
              for (var j = 0; j < snapshot.keys.length; j++) {
                var key = snapshot.keys[j];
                try {
                  if (this[key] !== snapshot.values[key]) this[key] = snapshot.values[key];
                } catch (_) {}
              }
            };
          }
          __legadoGlobal.__legadoLoadedJSLibKeys = __legadoGlobal.__legadoLoadedJSLibKeys || {};
          __legadoGlobal.__legadoLoadedJSLibOrder = __legadoGlobal.__legadoLoadedJSLibOrder || [];
          // SharedJsScope identity is MD5(raw jsLib). The trimmed text is
          // only the executable form after blank detection; whitespace must
          // not collapse two independent cached realms.
          var __legadoJsLibKeyMemoEntry = __legadoGlobal.__legadoJSLibKeyMemo;
          var __legadoJsLibCacheKey;
          if (__legadoJsLibKeyMemoEntry && __legadoJsLibKeyMemoEntry.raw === __legadoJsLibRaw) {
            __legadoJsLibCacheKey = __legadoJsLibKeyMemoEntry.key;
          } else {
            __legadoJsLibCacheKey = _nativeMD5(__legadoJsLibRaw);
            try {
              Object.defineProperty(__legadoGlobal, "__legadoJSLibKeyMemo", {
                value: { raw: __legadoJsLibRaw, key: __legadoJsLibCacheKey },
                writable: true, configurable: true, enumerable: false
              });
            } catch (_) {}
          }
          if (!__legadoGlobal.__legadoLoadedJSLibKeys[__legadoJsLibCacheKey]) {
            var __legadoJsLibScripts = [];
            try {
              if (__legadoJsLibText.charAt(0) === "{") {
                var __legadoJsLibMap = JSON.parse(__legadoJsLibText);
                for (var __legadoJsLibKey in __legadoJsLibMap) {
                  var __legadoJsLibValue = String(__legadoJsLibMap[__legadoJsLibKey] || "").trim();
                  if (!__legadoJsLibValue) continue;
                  if (/^file:\\/\\//i.test(__legadoJsLibValue)) {
                    __legadoJsLibScripts.push(_nativeJSLibFile(__legadoJsLibValue));
                  } else if (/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\//.test(__legadoJsLibValue)) {
                    __legadoJsLibScripts.push(_nativeCacheImportScript(__legadoJsLibValue));
                  } else {
                    // Android SharedJsScope treats JSON-form jsLib values as
                    // import locations. Relative paths and inline text are
                    // not evaluated in this branch.
                    continue;
                  }
                }
              } else {
                __legadoJsLibScripts.push(__legadoJsLibText);
              }
            } catch (_) {
              __legadoJsLibScripts = [__legadoJsLibRaw];
            }
            for (var __legadoJsLibIndex = 0; __legadoJsLibIndex < __legadoJsLibScripts.length; __legadoJsLibIndex++) {
              var __legadoJsLibScript = __promoteAndroidLegacyJSLibLexicals(
                __normalizeAndroidLegacyJSLib(String(__legadoJsLibScripts[__legadoJsLibIndex] || ""))
              );
              if (__legadoJsLibScript.trim()) {
                (0, eval)(__legadoJsLibScript);
              }
            }
            __legadoGlobal.__legadoLoadedJSLibKeys[__legadoJsLibCacheKey] = true;
            __legadoGlobal.__legadoLoadedJSLibOrder.push(__legadoJsLibCacheKey);
            while (__legadoGlobal.__legadoLoadedJSLibOrder.length > 16) {
              var __legadoOldJsLibKey = __legadoGlobal.__legadoLoadedJSLibOrder.shift();
              delete __legadoGlobal.__legadoLoadedJSLibKeys[__legadoOldJsLibKey];
            }
          }
        }
        """
    }

    private func jsStringLiteral(_ value: String) -> String {
        if let data = JSONSafeValue.data(from: [value]),
           let text = String(data: data, encoding: .utf8),
           text.count >= 2 {
            return String(text.dropFirst().dropLast())
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    private func stripListOrderingPrefix(_ rule: String) -> (String, Bool) {
        var normalized = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        var reversed = false
        if normalized.hasPrefix("-") {
            reversed = true
            normalized.removeFirst()
        } else if normalized.hasPrefix("+") {
            normalized.removeFirst()
        }
        return (normalized.trimmingCharacters(in: .whitespacesAndNewlines), reversed)
    }

    private func isJSONRule(_ rule: String) -> Bool {
        let stripped = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.hasPrefix("$.")
            || stripped.hasPrefix("$[")
            || stripped == "$"
            // Android Legado accepts JSONPath shorthand such as
            // `.[?(@.bookName)]` and recursive `..items[*]`.  These rules
            // are valid JSONPath even though they do not begin with `$`.
            // Keep relative XPath (`.//...`) on the HTML/XPath path.
            || stripped.hasPrefix(".[")
            || (stripped.hasPrefix("..") && !stripped.hasPrefix(".//"))
            || stripped.lowercased().hasPrefix("@json:")
    }

    private func isXPathRule(_ rule: String) -> Bool {
        let stripped = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if looksLikeProtocolRelativeURL(stripped) {
            return false
        }
        return stripped.hasPrefix("/")
            || stripped.lowercased().hasPrefix("@xpath:")
    }

    private func stripRuleModePrefix(_ rule: String) -> String {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("@xpath:") {
            return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.lowercased().hasPrefix("@json:") {
            return String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.lowercased().hasPrefix("@css:") {
            return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.hasPrefix("@@") {
            return String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private func decodeJSON(_ text: String) -> Any? {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private func isJSONObject(_ value: Any) -> Bool {
        value is [String: Any] || value is [Any] || value is NSDictionary || value is NSArray
    }

    private func stringValue(_ value: Any) -> String {
        switch value {
        case let text as String:
            return text
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        case let bool as Bool:
            return bool ? "true" : "false"
        case let array as [Any]:
            return array.map(stringValue).joined(separator: "\n")
        case let array as NSArray:
            return array.map { stringValue($0) }.joined(separator: "\n")
        case let match as LegadoRegexMatchValue:
            return match.fullMatch
        case let object as NSDictionary where JSONSourceObjectOrder.keys(for: object) != nil:
            return androidJavaMapDescription(androidJavaMapEntries(object))
        case let object as [String: Any]:
            return androidJavaMapDescription(object.map { ($0.key, $0.value) })
        case let object as NSDictionary:
            return androidJavaMapDescription(androidJavaMapEntries(object))
        case is NSNull:
            return ""
        default:
            return String(describing: value)
        }
    }
}

struct LegadoActionContext {
    let runtimeContext: LegadoRuntimeContext

    var actionID: String { runtimeContext.actionID }
    var source: LegadoBookSource { runtimeContext.source }
    var key: String? { runtimeContext.key }
    var page: Int { runtimeContext.page }
    var baseURL: String { runtimeContext.baseURL }
    var resultURL: String? { runtimeContext.responseURL }
    var book: [String: String] { runtimeContext.book }
    var chapter: [String: String] { runtimeContext.chapter }
    var filters: [String: String] { runtimeContext.filters }
    var extras: [String: Any] { runtimeContext.extras }

    init(
        actionID: String,
        source: LegadoBookSource,
        key: String?,
        page: Int,
        baseURL: String,
        resultURL: String? = nil,
        book: [String: String] = [:],
        chapter: [String: String] = [:],
        filters: [String: String] = [:],
        extras: [String: Any] = [:],
        modelObjects: LegadoRuntimeModelObjects? = nil
    ) {
        runtimeContext = LegadoRuntimeContext(
            source: source,
            actionID: actionID,
            key: key,
            page: page,
            baseURL: baseURL,
            responseURL: resultURL,
            book: book,
            chapter: chapter,
            filters: filters,
            extras: extras,
            modelObjects: modelObjects
        )
    }

    var runtimeParams: LegadoRuntimeParams {
        runtimeContext.runtimeParams
    }

    init(runtimeContext: LegadoRuntimeContext) {
        self.runtimeContext = runtimeContext
    }

    func transitioning(
        to actionID: String,
        key: String? = nil,
        page: Int? = nil,
        baseURL: String? = nil,
        resultURL: String? = nil,
        book: [String: String]? = nil,
        chapter: [String: String]? = nil,
        filters: [String: String]? = nil,
        extraValues: [String: Any] = [:]
    ) -> Self {
        Self(runtimeContext: runtimeContext.transitioning(
            to: actionID,
            key: key,
            page: page,
            baseURL: baseURL,
            responseURL: resultURL,
            book: book,
            chapter: chapter,
            filters: filters,
            extraValues: extraValues
        ))
    }
}

struct LegadoRuntimeParams {
    let key: String?
    let page: Int
    let baseURL: String
    let redirectURL: String
    let modelObjects: LegadoRuntimeModelObjects
    var book: [String: String] { modelObjects.book.stringSnapshot() }
    var chapter: [String: String] { modelObjects.chapter.stringSnapshot() }
    var ruleData: [String: String] { modelObjects.ruleData?.stringSnapshot() ?? [:] }
    let filters: [String: String]
    let source: LegadoBookSource
    let extras: [String: Any]
    let ruleScope: LegadoRuleScopeContext

    var config: [String: Any] {
        var output: [String: Any] = [
            "bookSourceUrl": source.bookSourceUrl,
            "bookSourceName": source.bookSourceName,
            "bookSourceType": source.sourceTypeString,
            "bookSourceGroup": source.bookSourceGroup ?? "",
            "jsLib": source.jsLib ?? "",
            "header": source.header ?? "",
            // AnalyzeUrl only enables response-cookie persistence when the
            // source explicitly opts in; a missing value is not `true`.
            "enabledCookieJar": source.enabledCookieJar?.boolValue == true,
            "exploreUrl": source.exploreUrl ?? "",
            "searchUrl": source.searchUrl ?? "",
            "loginUrl": source.loginUrl ?? "",
            "loginUi": source.loginUi ?? "",
            "bookSourceComment": source.bookSourceComment ?? "",
            "variableComment": source.variableComment ?? ""
        ]
        for (key, value) in modelObjects.source.snapshot() {
            output[key] = value
        }
        return output
    }

    var dictionaryValue: [String: Any] {
        let title = chapter["title"]?.nonBlank
            ?? book["title"]?.nonBlank
            ?? book["bookName"]?.nonBlank
            ?? book["name"]?.nonBlank
            ?? ""
        var payload: [String: Any] = [
            "key": key ?? "",
            "keyWord": key ?? "",
            "page": page,
            "pageIndex": page,
            "baseUrl": baseURL,
            "redirectUrl": redirectURL,
            "redirectURL": redirectURL,
            "title": title,
            "book": modelObjects.book.snapshot(),
            "chapter": modelObjects.chapter.snapshot(),
            "filters": filters,
            "hasBookContext": ruleScope.hasBookContext,
            "hasChapterContext": ruleScope.hasChapterContext,
            "hasRuleDataContext": modelObjects.ruleData != nil,
            "hasRssArticleContext": extras["rssArticle"] != nil || extras["article"] != nil
        ]
        if let bookScopeID = ruleScope.bookScopeID {
            payload["bookScopeID"] = bookScopeID
        }
        if let chapterScopeID = ruleScope.chapterScopeID {
            payload["chapterScopeID"] = chapterScopeID
        }
        payload["sourceObjectScopeID"] = "\(source.bookSourceUrl)::source-object::\(modelObjects.source.identity)"
        payload["bookObjectScopeID"] = "\(source.bookSourceUrl)::book-object::\(modelObjects.book.identity)"
        payload["chapterObjectScopeID"] = "\(source.bookSourceUrl)::chapter-object::\(modelObjects.chapter.identity)"
        if let ruleData = modelObjects.ruleData {
            let sharesBook = ruleData === modelObjects.book
            payload["ruleDataObjectScopeID"] = sharesBook
                ? "\(source.bookSourceUrl)::book-object::\(modelObjects.book.identity)"
                : "\(source.bookSourceUrl)::rule-data-object::\(ruleData.identity)"
            payload["ruleDataScopeID"] = sharesBook
                ? (ruleScope.bookScopeID ?? "\(source.bookSourceUrl)::book::\(modelObjects.book.identity)")
                : "\(source.bookSourceUrl)::ruleData::\(ruleData.identity)"
            payload["ruleData"] = ruleData.snapshot()
        }
        payload["runtimeSourceFields"] = modelObjects.source.snapshot()
        let nextChapterURL = chapter["nextChapterUrl"]?.nonBlank
            ?? chapter["nextChapterURL"]?.nonBlank
            ?? extras["nextChapterUrl"] as? String
            ?? extras["nextChapterURL"] as? String
        if let nextChapterURL = nextChapterURL?.nonBlank {
            payload["nextChapterUrl"] = nextChapterURL
            payload["nextChapterURL"] = nextChapterURL
        }
        for (key, value) in extras where payload[key] == nil {
            payload[key] = value
        }
        let requestInfo = (payload["requestInfo"] as? String)?.nonBlank
            ?? (payload["responseUrl"] as? String)?.nonBlank
            ?? (payload["responseURL"] as? String)?.nonBlank
            ?? baseURL
        payload["requestInfo"] = requestInfo
        let responseURL = (payload["responseUrl"] as? String)?.nonBlank
            ?? (payload["responseURL"] as? String)?.nonBlank
            ?? redirectURL
        payload["responseUrl"] = responseURL
        payload["responseURL"] = responseURL
        var queryInfo = payload["queryInfo"] as? [String: Any] ?? [:]
        queryInfo["url"] = (queryInfo["url"] as? String)?.nonBlank ?? requestInfo
        queryInfo["requestInfo"] = (queryInfo["requestInfo"] as? String)?.nonBlank ?? requestInfo
        queryInfo["detailUrl"] = (queryInfo["detailUrl"] as? String)?.nonBlank
            ?? book["detailUrl"]?.nonBlank
            ?? book["bookUrl"]?.nonBlank
            ?? book["url"]?.nonBlank
            ?? requestInfo
        payload["queryInfo"] = queryInfo
        return payload
    }

    init(
        key: String?,
        page: Int,
        baseURL: String,
        redirectURL: String? = nil,
        book: [String: String],
        chapter: [String: String],
        filters: [String: String],
        source: LegadoBookSource,
        extras: [String: Any] = [:],
        ruleScope: LegadoRuleScopeContext? = nil,
        modelObjects: LegadoRuntimeModelObjects? = nil
    ) {
        self.key = key
        self.page = page
        self.baseURL = baseURL
        self.redirectURL = redirectURL?.nonBlank ?? baseURL
        self.modelObjects = modelObjects ?? LegadoRuntimeModelObjects(
            book: book,
            chapter: chapter,
            source: source
        )
        self.filters = filters
        self.source = source
        self.extras = extras
        self.ruleScope = ruleScope
            ?? LegadoRuleScopeContext.compatibility(
                sourceID: source.bookSourceUrl,
                book: book,
                chapter: chapter
            )
    }
}

private struct LegadoReplaceRule {
    let pattern: String
    let replacement: String
    let replaceFirst: Bool
}

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
