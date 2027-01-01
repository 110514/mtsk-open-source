//
//  XBSHTML.swift
//  mtsk
//
//  香色 DOM 节点（TFHpple / TFHppleElement 的对应物）。白皮书 §8.3：
//  - 解析：`htmlReadMemory(..., 0x60)`，即 HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING；
//  - 元素的 `content` 是 `xmlNodeGetContent`：递归拼接所有后代文本。原版 TFHpple 读 `node->content`，
//    指向元素（没写 `/text()`）时是 NULL，香色改成了这个，所以 `//h1` 也能取到文字；
//  - 属性节点的 `content` 去掉首尾空白；
//  - `raw` 是节点的原始 HTML（不格式化），正文字段靠它保留 `<br>` / `<p>` 换行。
//
//  不复用 `HTMLXPathParser`：那是 Jsoup / Legado 语义，`text` 不是 `xmlNodeGetContent`。
//  节点惰性取值：只有真正读 `content` / `raw` 时才去问 libxml2，几千章的目录不会建一棵对象树。
//

import Foundation
import libxml2

/// 一份已解析的 HTML。元素持有它，文档在最后一个元素释放后才 free。
/// 是 NSObject：`@js:` 规则会把当前节点作为第 3 个参数交给 JavaScriptCore，纯 Swift 对象会让它崩溃
/// （它要对参数调 `copyWithZone:`）。TFHpple 的 JSExport 接口在后续步骤补上。
final class XBSHTMLDocument: NSObject, @unchecked Sendable {
    fileprivate let pointer: htmlDocPtr

    init?(html: String) {
        xmlInitParser()
        let parsed: htmlDocPtr? = html.withCString { cString in
            htmlReadMemory(cString, Int32(strlen(cString)), "", "UTF-8", 0x60)
        }
        guard let parsed else { return nil }
        pointer = parsed
        super.init()
    }

    deinit {
        xmlFreeDoc(pointer)
    }

    func search(_ xpath: String) -> [XBSHTMLElement] {
        evaluate(xpath, contextNode: nil)
    }

    /// `[doc searchWithXPathQuery:@"/"]` 的首元素，即根节点（白皮书 §8.3-4 空路径直通）。
    var rootElement: XBSHTMLElement? {
        search("/").first
    }

    fileprivate func evaluate(_ xpath: String, contextNode: xmlNodePtr?) -> [XBSHTMLElement] {
        guard !xpath.isEmpty, let context = xmlXPathNewContext(pointer) else { return [] }
        defer { xmlXPathFreeContext(context) }
        if let contextNode { context.pointee.node = contextNode }
        guard let object = xpath.withCString({ xmlXPathEvalExpression(UnsafePointer<xmlChar>(OpaquePointer($0)), context) })
        else { return [] }
        defer { xmlXPathFreeObject(object) }
        guard let set = object.pointee.nodesetval, set.pointee.nodeNr > 0, let nodes = set.pointee.nodeTab else { return [] }
        return (0..<Int(set.pointee.nodeNr)).compactMap { index in
            nodes[index].map { XBSHTMLElement(document: self, node: $0) }
        }
    }
}

/// 一个 XPath 命中节点：元素、属性或文本节点都可能。
/// 只在单次动作的求值里使用（不跨线程），子文档的惰性缓存因此不加锁。
final class XBSHTMLElement: NSObject, @unchecked Sendable {
    let document: XBSHTMLDocument
    private let node: xmlNodePtr
    private var fragment: XBSHTMLDocument??

    fileprivate init(document: XBSHTMLDocument, node: xmlNodePtr) {
        self.document = document
        self.node = node
        super.init()
    }

    var isAttribute: Bool { node.pointee.type == XML_ATTRIBUTE_NODE }

    /// CDATA 节点或 libxml2 以 CDATA 存正文的原始文本元素（`<script>` / `<style>`）。
    /// `xmlNodeDump` 会把它们包进 `<![CDATA[...]]>`，交给正文去标签正则 `<[^>]*>` 会整段清零。
    var isRawTextNode: Bool {
        if node.pointee.type == XML_CDATA_SECTION_NODE { return true }
        guard node.pointee.type == XML_ELEMENT_NODE else { return false }
        let tag = tagName.lowercased()
        return tag == "script" || tag == "style"
    }

    /// `xmlNodeGetContent`：后代文本递归拼接；属性值去首尾空白。
    var content: String {
        guard let raw = xmlNodeGetContent(node) else { return "" }
        defer { xmlFree(raw) }
        let text = String(cString: UnsafePointer<CChar>(OpaquePointer(raw)))
        return isAttribute ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }

    /// 节点的原始 HTML。与 TFHpple 一样用 `xmlNodeDump(buffer, doc, node, 0, 0)`：不缩进、不格式化。
    /// `htmlNodeDump` 默认会在块级元素前插换行，正文会凭空多出空行。属性节点没有标签，返回它的值。
    var raw: String {
        if isAttribute { return content }
        guard let buffer = xmlBufferCreate() else { return "" }
        defer { xmlBufferFree(buffer) }
        xmlNodeDump(buffer, document.pointer, node, 0, 0)
        guard let bytes = xmlBufferContent(buffer) else { return "" }
        return String(cString: UnsafePointer<CChar>(OpaquePointer(bytes)))
    }

    var tagName: String {
        guard let name = node.pointee.name else { return "" }
        return String(cString: UnsafePointer<CChar>(OpaquePointer(name)))
    }

    /// TFHpple 的 `text`：第一个文本子节点的内容（不递归）。
    var text: String {
        var child = node.pointee.children
        while let current = child {
            if current.pointee.type == XML_TEXT_NODE {
                return XBSHTMLElement(document: document, node: current).content
            }
            child = current.pointee.next
        }
        return ""
    }

    /// 元素子节点（不含文本、注释）。
    var children: [XBSHTMLElement] {
        var result: [XBSHTMLElement] = []
        var child = node.pointee.children
        while let current = child {
            if current.pointee.type == XML_ELEMENT_NODE {
                result.append(XBSHTMLElement(document: document, node: current))
            }
            child = current.pointee.next
        }
        return result
    }

    var firstChild: XBSHTMLElement? { children.first }

    var attributes: [String: String] {
        var result: [String: String] = [:]
        var attribute = node.pointee.properties
        while let current = attribute {
            if let name = current.pointee.name {
                let key = String(cString: UnsafePointer<CChar>(OpaquePointer(name)))
                if let value = xmlNodeGetContent(UnsafeMutableRawPointer(current).assumingMemoryBound(to: xmlNode.self)) {
                    result[key] = String(cString: UnsafePointer<CChar>(OpaquePointer(value)))
                    xmlFree(value)
                }
            }
            attribute = current.pointee.next
        }
        return result
    }

    /// 在本节点里求 XPath。与 TFHpple 一样：把本节点的 `raw` 重新解析成一份独立文档再查，
    /// 所以 `//text()`、`//a/@href` 只在这个节点里找，而不是整页（白皮书没写这一点）。
    /// 香色书源的列表项字段几乎都这样写：1084 源里 5816/5910 条以 `//` 开头。
    /// 副作用也与原版一致：`/a/@href` 这种单斜杠路径从新文档的根（html）找，取不到。
    func search(_ xpath: String) -> [XBSHTMLElement] {
        if fragment == nil { fragment = .some(XBSHTMLDocument(html: raw)) }
        return fragment??.search(xpath) ?? []
    }
}
