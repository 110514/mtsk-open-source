//
//  LegadoJsoupNativeBridge.swift
//  mtsk
//
//  Live SwiftSoup DOM bridge (via JavaScriptCore JSExport) and Jsoup.connect
//  client for Legado book sources. Replaces brittle HTML string surgery for
//  `org.jsoup.Jsoup.parse(...)` trees so mutators (`remove`, `empty`, `attr`,
//  `append`, `clone`), traversal (`parents().contains`, `closest`, `siblings`),
//  `data()`, and `Elements.sort(Comparator)` operate on real SwiftSoup nodes.
//

import Foundation
import JavaScriptCore
import SwiftSoup

@objc protocol LegadoJsoupNodeExport: JSExport {
    func select(_ cssQuery: String) -> [LegadoJsoupNode]
    func selectFirst(_ cssQuery: String) -> LegadoJsoupNode?
    func getAllElementsArray() -> [LegadoJsoupNode]
    func getElementById(_ id: String) -> LegadoJsoupNode?
    func getElementsByTag(_ tagName: String) -> [LegadoJsoupNode]
    func getElementsByClass(_ className: String) -> [LegadoJsoupNode]
    func getElementsByAttribute(_ key: String) -> [LegadoJsoupNode]
    func getElementsContainingOwnText(_ searchText: String) -> [LegadoJsoupNode]
    func attr(_ key: String) -> String
    func absUrl(_ key: String) -> String
    func hasAttr(_ key: String) -> Bool
    func attributesDictionary() -> [String: String]
    func text() -> String
    func ownText() -> String
    func textNodesArray() -> [String]
    func html() -> String
    func outerHtml() -> String
    func data() -> String
    func tagName() -> String
    func id() -> String
    func className() -> String
    func hasClass(_ className: String) -> Bool
    func parentNode() -> LegadoJsoupNode?
    func parentsArray() -> [LegadoJsoupNode]
    func childrenArray() -> [LegadoJsoupNode]
    func childNode(_ index: Int) -> LegadoJsoupNode?
    func siblingsArray() -> [LegadoJsoupNode]
    func nextElementSiblingNode() -> LegadoJsoupNode?
    func previousElementSiblingNode() -> LegadoJsoupNode?
    func closestNode(_ cssQuery: String) -> LegadoJsoupNode?
    func cloneNode() -> LegadoJsoupNode
    func sameIdentityAs(_ other: LegadoJsoupNode?) -> Bool
    func removeNode()
    func emptyNode()
    func setAttr(_ key: String, _ value: String)
    func removeAttrNode(_ key: String)
    func addClassNode(_ className: String)
    func removeClassNode(_ className: String)
    func setHtml(_ html: String)
    func setText(_ text: String)
    func appendHtml(_ html: String)
    func appendTextNode(_ text: String)
    func prependHtml(_ html: String)
    func beforeHtml(_ html: String)
    func afterHtml(_ html: String)
    func appendChildNode(_ child: LegadoJsoupNode?)
    func replaceWithNode(_ replacement: LegadoJsoupNode?)
}

/// Scoped to one JavaScriptCore context. The weak table preserves identity
/// without keeping documents alive after their last JavaScript handle dies.
fileprivate final class LegadoJsoupTree {
    private let handles = NSMapTable<Element, LegadoJsoupNode>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory
    )

    func wrap(_ element: Element) -> LegadoJsoupNode {
        if let handle = handles.object(forKey: element) { return handle }
        let handle = LegadoJsoupNode(element, root: Self.root(of: element), tree: self)
        handles.setObject(handle, forKey: element)
        return handle
    }

    func refreshRoot(in subtree: Element) {
        let root = Self.root(of: subtree)
        var pending = [subtree]
        while let element = pending.popLast() {
            handles.object(forKey: element)?.root = root
            pending.append(contentsOf: element.children().array())
        }
    }

    private static func root(of element: Element) -> Element {
        var root = element
        while let parent = root.parent() { root = parent }
        return root
    }
}

@objc final class LegadoJsoupNode: NSObject, LegadoJsoupNodeExport {
    private let element: Element
    private let tree: LegadoJsoupTree
    // SwiftSoup's parent links are weak. A live descendant keeps its tree alive.
    fileprivate var root: Element

    fileprivate init(_ element: Element, root: Element, tree: LegadoJsoupTree) {
        self.element = element
        self.root = root
        self.tree = tree
        super.init()
    }

    func select(_ cssQuery: String) -> [LegadoJsoupNode] {
        guard let list = try? element.select(cssQuery) else { return [] }
        return list.array().map(tree.wrap)
    }

    func selectFirst(_ cssQuery: String) -> LegadoJsoupNode? {
        guard let list = try? element.select(cssQuery), let first = list.first() else { return nil }
        return tree.wrap(first)
    }

    func getAllElementsArray() -> [LegadoJsoupNode] {
        guard let list = try? element.getAllElements() else { return [] }
        return list.array().map(tree.wrap)
    }

    func getElementById(_ id: String) -> LegadoJsoupNode? {
        guard let found = try? element.getElementById(id) else { return nil }
        return tree.wrap(found)
    }

    func getElementsByTag(_ tagName: String) -> [LegadoJsoupNode] {
        guard let list = try? element.getElementsByTag(tagName) else { return [] }
        return list.array().map(tree.wrap)
    }

    func getElementsByClass(_ className: String) -> [LegadoJsoupNode] {
        guard let list = try? element.getElementsByClass(className) else { return [] }
        return list.array().map(tree.wrap)
    }

    func getElementsByAttribute(_ key: String) -> [LegadoJsoupNode] {
        guard let list = try? element.getElementsByAttribute(key) else { return [] }
        return list.array().map(tree.wrap)
    }

    func getElementsContainingOwnText(_ searchText: String) -> [LegadoJsoupNode] {
        guard let list = try? element.getElementsContainingOwnText(searchText) else { return [] }
        return list.array().map(tree.wrap)
    }

    func attr(_ key: String) -> String {
        (try? element.attr(key)) ?? ""
    }

    func absUrl(_ key: String) -> String {
        (try? element.absUrl(key)) ?? ""
    }

    func hasAttr(_ key: String) -> Bool {
        element.hasAttr(key)
    }

    func attributesDictionary() -> [String: String] {
        var result: [String: String] = [:]
        if let attrs = element.getAttributes() {
            for attr in attrs.asList() {
                result[attr.getKey()] = attr.getValue()
            }
        }
        return result
    }

    func text() -> String {
        (try? element.text()) ?? ""
    }

    func ownText() -> String {
        element.ownText()
    }

    func textNodesArray() -> [String] {
        element.textNodes().map { $0.text() }
    }

    func html() -> String {
        (try? element.html()) ?? ""
    }

    func outerHtml() -> String {
        (try? element.outerHtml()) ?? ""
    }

    func data() -> String {
        element.data()
    }

    func tagName() -> String {
        element.tagName()
    }

    func id() -> String {
        element.id()
    }

    func className() -> String {
        (try? element.className()) ?? ""
    }

    func hasClass(_ className: String) -> Bool {
        element.hasClass(className)
    }

    func parentNode() -> LegadoJsoupNode? {
        guard let parent = element.parent() else { return nil }
        return tree.wrap(parent)
    }

    func parentsArray() -> [LegadoJsoupNode] {
        // Jsoup Element.parents() walks ancestors up to <html> (excluding Document).
        element.parents().array().filter { !($0 is Document) }.map(tree.wrap)
    }

    func childrenArray() -> [LegadoJsoupNode] {
        element.children().array().map(tree.wrap)
    }

    func childNode(_ index: Int) -> LegadoJsoupNode? {
        let children = element.children()
        guard (0..<children.size()).contains(index) else { return nil }
        return tree.wrap(children.get(index))
    }

    func siblingsArray() -> [LegadoJsoupNode] {
        element.siblingElements().array().map(tree.wrap)
    }

    func nextElementSiblingNode() -> LegadoJsoupNode? {
        guard let sibling = try? element.nextElementSibling() else { return nil }
        return tree.wrap(sibling)
    }

    func previousElementSiblingNode() -> LegadoJsoupNode? {
        guard let sibling = try? element.previousElementSibling() else { return nil }
        return tree.wrap(sibling)
    }

    func closestNode(_ cssQuery: String) -> LegadoJsoupNode? {
        guard let evaluator = try? QueryParser.parse(cssQuery) else { return nil }
        var current: Element? = element
        while let candidate = current, !(candidate is Document) {
            if (try? candidate.iS(evaluator)) == true {
                return tree.wrap(candidate)
            }
            current = candidate.parent()
        }
        return nil
    }

    func cloneNode() -> LegadoJsoupNode {
        let copied = (element.copy() as? Element) ?? element
        return tree.wrap(copied)
    }

    func sameIdentityAs(_ other: LegadoJsoupNode?) -> Bool {
        guard let other else { return false }
        return element === other.element
    }

    func removeNode() {
        if (try? element.remove()) != nil {
            tree.refreshRoot(in: element)
        }
    }

    func emptyNode() {
        // SwiftSoup.empty() drops the array without clearing each child's
        // parent. Detach from the tail so exposed children remain movable.
        for child in element.getChildNodes().reversed() {
            if (try? child.remove()) != nil, let child = child as? Element {
                tree.refreshRoot(in: child)
            }
        }
    }

    func setAttr(_ key: String, _ value: String) {
        _ = try? element.attr(key, value)
    }

    func removeAttrNode(_ key: String) {
        _ = try? element.removeAttr(key)
    }

    func addClassNode(_ className: String) {
        _ = try? element.addClass(className)
    }

    func removeClassNode(_ className: String) {
        _ = try? element.removeClass(className)
    }

    func setHtml(_ html: String) {
        emptyNode()
        _ = try? element.append(html)
    }

    func setText(_ text: String) {
        emptyNode()
        _ = try? element.text(text)
    }

    func appendHtml(_ html: String) {
        _ = try? element.append(html)
    }

    func appendTextNode(_ text: String) {
        _ = try? element.appendText(text)
    }

    func prependHtml(_ html: String) {
        _ = try? element.prepend(html)
    }

    func beforeHtml(_ html: String) {
        _ = try? element.before(html)
    }

    func afterHtml(_ html: String) {
        _ = try? element.after(html)
    }

    func appendChildNode(_ child: LegadoJsoupNode?) {
        guard let child, canAdopt(child) else { return }
        if (try? element.appendChild(child.element)) != nil {
            tree.refreshRoot(in: child.element)
        }
    }

    func replaceWithNode(_ replacement: LegadoJsoupNode?) {
        guard let replacement, canAdopt(replacement), element.parent() != nil else { return }
        if (try? element.replaceWith(replacement.element)) != nil {
            tree.refreshRoot(in: element)
            tree.refreshRoot(in: replacement.element)
        }
    }

    private func canAdopt(_ child: LegadoJsoupNode) -> Bool {
        guard child.tree === tree, !(child.element is Document) else { return false }
        var ancestor: Element? = element
        while let current = ancestor {
            if current === child.element { return false }
            ancestor = current.parent()
        }
        return true
    }
}

@objc protocol LegadoJsoupFactoryExport: JSExport {
    func parse(_ html: String, _ baseUri: String) -> LegadoJsoupNode?
    func parseBodyFragment(_ html: String, _ baseUri: String) -> LegadoJsoupNode?
    func parseXml(_ xml: String, _ baseUri: String) -> LegadoJsoupNode?
    func createElement(_ tagName: String) -> LegadoJsoupNode?
}

@objc final class LegadoJsoupFactory: NSObject, LegadoJsoupFactoryExport {
    private let tree = LegadoJsoupTree()

    func parse(_ html: String, _ baseUri: String) -> LegadoJsoupNode? {
        guard let doc = try? SwiftSoup.parse(html, baseUri) else { return nil }
        doc.outputSettings().prettyPrint(pretty: false)
        return tree.wrap(doc)
    }

    func parseBodyFragment(_ html: String, _ baseUri: String) -> LegadoJsoupNode? {
        guard let doc = try? SwiftSoup.parseBodyFragment(html, baseUri) else { return nil }
        doc.outputSettings().prettyPrint(pretty: false)
        return tree.wrap(doc)
    }

    func parseXml(_ xml: String, _ baseUri: String) -> LegadoJsoupNode? {
        guard let doc = try? SwiftSoup.parse(xml, baseUri, Parser.xmlParser()) else { return nil }
        return tree.wrap(doc)
    }

    func createElement(_ tagName: String) -> LegadoJsoupNode? {
        let trimmed = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let tag = try? Tag.valueOf(trimmed) else { return nil }
        return tree.wrap(Element(tag, ""))
    }
}

enum LegadoJsoupNativeBridge {
    static let script: String = #"""
    (function (global) {
      if (typeof _nativeJsoupBridge === "undefined" || !_nativeJsoupBridge) return;
      if (global.__mtskLiveJsoupInstalled) return;
      Object.defineProperty(global, "__mtskLiveJsoupInstalled", {
        value: true,
        enumerable: false,
        // The bridge belongs to this evaluation's package bindings. Pool cleanup
        // must remove its marker along with those bindings before the next rule.
        configurable: true,
        writable: false
      });

      function defHidden(target, name, value) {
        Object.defineProperty(target, name, {
          value: value,
          enumerable: false,
          configurable: true,
          writable: true
        });
      }

      function LiveElement(nativeNode) {
        if (!(this instanceof LiveElement)) return new LiveElement(nativeNode);
        if (typeof nativeNode === "string" || nativeNode instanceof String) {
          nativeNode = _nativeJsoupBridge.createElement(String(nativeNode));
        }
        defHidden(this, "_n", nativeNode);
        this.__legadoJavaElement = true;
        this.backend = "css";
        Object.defineProperty(this, "outerHTML", {
          get: function () { return this.outerHtml(); },
          enumerable: true
        });
      }

      function wrapOne(nativeNode) {
        return nativeNode ? new LiveElement(nativeNode) : null;
      }

      function wrapList(nativeNodes) {
        var list = Array.isArray(nativeNodes)
          ? nativeNodes.map(function (n) { return n instanceof LiveElement ? n : new LiveElement(n); })
          : [];
        return new LiveElements(list);
      }

      function collectionItems(items) {
        if (Array.isArray(items)) return items;
        return items && typeof items.toArray === "function" ? items.toArray() : [];
      }

      function LiveElements(items) {
        var arr = Array.isArray(items) ? items.slice() : [];
        var obj = {};
        defHidden(obj, "_arr", arr);
        defHidden(obj, "__jsoupItems", arr);
        defHidden(obj, "__legadoJavaElementCollection", true);
        defHidden(obj, "__legadoJavaElementBackend", "css");
        Object.defineProperty(obj, "__legadoJavaElementItems", {
          get: function () {
            return arr.map(function (el) {
              return { __legadoJavaElement: true, backend: "css", outerHTML: el.outerHtml() };
            });
          },
          enumerable: false
        });
        global.__legadoJsoupElementsCreated = true;
        function syncIndices() {
          for (var k in obj) {
            if (Object.prototype.hasOwnProperty.call(obj, k)) delete obj[k];
          }
          for (var i = 0; i < arr.length; i++) obj[i] = arr[i];
        }
        syncIndices();
        Object.defineProperty(obj, "length", {
          get: function () { return arr.length; },
          enumerable: false,
          configurable: true
        });
        defHidden(obj, "size", function () { return arr.length; });
        defHidden(obj, "isEmpty", function () { return arr.length === 0; });
        defHidden(obj, "get", function (i) { var idx = Number(i) | 0; return idx >= 0 && idx < arr.length ? arr[idx] : null; });
        defHidden(obj, "first", function () { return arr.length > 0 ? arr[0] : null; });
        defHidden(obj, "last", function () { return arr.length > 0 ? arr[arr.length - 1] : null; });
        defHidden(obj, "eq", function (i) {
          var idx = Number(i) | 0;
          return wrapList(idx >= 0 && idx < arr.length ? [arr[idx]] : []);
        });
        defHidden(obj, "select", function (query) {
          var out = [];
          var q = String(query || "");
          for (var i = 0; i < arr.length; i++) {
            var sub = arr[i]._n.select(q);
            for (var j = 0; j < sub.length; j++) out.push(new LiveElement(sub[j]));
          }
          return wrapList(out);
        });
        defHidden(obj, "selectFirst", function (query) { return obj.select(query).first(); });
        defHidden(obj, "attr", function (k, v) {
          var key = String(k || "");
          if (arguments.length >= 2) {
            var val = String(v === undefined || v === null ? "" : v);
            for (var i = 0; i < arr.length; i++) arr[i]._n.setAttr(key, val);
            return obj;
          }
          for (var j = 0; j < arr.length; j++) {
            if (arr[j]._n.hasAttr(key)) return arr[j]._n.attr(key);
          }
          return "";
        });
        defHidden(obj, "hasAttr", function (k) {
          var key = String(k || "");
          for (var i = 0; i < arr.length; i++) if (arr[i]._n.hasAttr(key)) return true;
          return false;
        });
        defHidden(obj, "removeAttr", function (k) {
          var key = String(k || "");
          for (var i = 0; i < arr.length; i++) arr[i]._n.removeAttrNode(key);
          return obj;
        });
        defHidden(obj, "hasClass", function (c) {
          var cls = String(c || "");
          for (var i = 0; i < arr.length; i++) if (arr[i]._n.hasClass(cls)) return true;
          return false;
        });
        defHidden(obj, "addClass", function (c) {
          var cls = String(c || "");
          for (var i = 0; i < arr.length; i++) arr[i]._n.addClassNode(cls);
          return obj;
        });
        defHidden(obj, "removeClass", function (c) {
          var cls = String(c || "");
          for (var i = 0; i < arr.length; i++) arr[i]._n.removeClassNode(cls);
          return obj;
        });
        defHidden(obj, "text", function () {
          return arr.map(function (el) { return el.text(); }).filter(function (s) { return s.length > 0; }).join(" ");
        });
        defHidden(obj, "eachText", function () {
          var texts = arr.map(function (el) { return el.text(); }).filter(function (s) { return s.length > 0; });
          return __wrapJavaList(texts);
        });
        defHidden(obj, "eachAttr", function (k) {
          var key = String(k || "");
          var out = [];
          for (var i = 0; i < arr.length; i++) {
            if (arr[i]._n.hasAttr(key)) out.push(arr[i]._n.attr(key));
          }
          return __wrapJavaList(out);
        });
        defHidden(obj, "html", function (val) {
          if (arguments.length >= 1) {
            var h = String(val === undefined || val === null ? "" : val);
            for (var i = 0; i < arr.length; i++) arr[i]._n.setHtml(h);
            return obj;
          }
          return arr.map(function (el) { return el.html(); }).join("\n");
        });
        defHidden(obj, "outerHtml", function () {
          return arr.map(function (el) { return el.outerHtml(); }).join("\n");
        });
        defHidden(obj, "remove", function () {
          for (var i = 0; i < arr.length; i++) arr[i]._n.removeNode();
          return obj;
        });
        defHidden(obj, "empty", function () {
          for (var i = 0; i < arr.length; i++) arr[i]._n.emptyNode();
          return obj;
        });
        defHidden(obj, "clone", function () {
          return wrapList(arr.map(function (el) { return el.clone(); }));
        });
        defHidden(obj, "contains", function (target) {
          if (!target || !target._n) return false;
          for (var i = 0; i < arr.length; i++) {
            if (arr[i]._n.sameIdentityAs(target._n)) return true;
          }
          return false;
        });
        defHidden(obj, "indexOf", function (target) {
          if (!target || !target._n) return -1;
          for (var i = 0; i < arr.length; i++) {
            if (arr[i]._n.sameIdentityAs(target._n)) return i;
          }
          return -1;
        });
        defHidden(obj, "add", function (indexOrEl, maybeEl) {
          if (arguments.length >= 2) arr.splice(Number(indexOrEl) | 0, 0, maybeEl);
          else arr.push(indexOrEl);
          syncIndices();
          return true;
        });
        defHidden(obj, "addAll", function (other) {
          var items = collectionItems(other);
          for (var i = 0; i < items.length; i++) arr.push(items[i]);
          syncIndices();
          return items.length > 0;
        });
        defHidden(obj, "iterator", function () {
          var index = 0;
          return {
            hasNext: function () { return index < arr.length; },
            next: function () { return index < arr.length ? arr[index++] : null; }
          };
        });
        if (typeof Symbol !== "undefined" && Symbol.iterator) {
          defHidden(obj, Symbol.iterator, function () { return arr[Symbol.iterator](); });
        }
        defHidden(obj, "sort", function (comparator) {
          if (typeof comparator === "function") {
            arr.sort(function (a, b) {
              var r = Number(comparator(a, b));
              return isFinite(r) ? r : 0;
            });
          } else if (comparator && typeof comparator.compare === "function") {
            arr.sort(function (a, b) {
              var r = Number(comparator.compare(a, b));
              return isFinite(r) ? r : 0;
            });
          }
          syncIndices();
        });
        defHidden(obj, "forEach", function (fn, thisArg) { arr.forEach(fn, thisArg); });
        defHidden(obj, "map", function (fn, thisArg) { return arr.map(fn, thisArg); });
        defHidden(obj, "filter", function (fn, thisArg) { return wrapList(arr.filter(fn, thisArg)); });
        defHidden(obj, "slice", function (s, e) { return wrapList(arr.slice(s, e)); });
        defHidden(obj, "toArray", function () { return arr.slice(); });
        defHidden(obj, "toString", function () { return obj.outerHtml(); });
        defHidden(obj, "valueOf", function () { return obj.outerHtml(); });
        return obj;
      }

      var EP = LiveElement.prototype;
      EP.select = function (q) { return wrapList(this._n.select(String(q || ""))); };
      EP.selectFirst = function (q) { return wrapOne(this._n.selectFirst(String(q || ""))); };
      EP.getAllElements = function () { return wrapList(this._n.getAllElementsArray()); };
      EP.getElementById = function (id) { return wrapOne(this._n.getElementById(String(id || ""))); };
      EP.getElementsByTag = function (t) { return wrapList(this._n.getElementsByTag(String(t || ""))); };
      EP.getElementsByClass = function (c) { return wrapList(this._n.getElementsByClass(String(c || ""))); };
      EP.getElementsByAttribute = function (k) { return wrapList(this._n.getElementsByAttribute(String(k || ""))); };
      EP.getElementsContainingOwnText = function (s) { return wrapList(this._n.getElementsContainingOwnText(String(s || ""))); };
      EP.attr = function (k, v) {
        if (arguments.length >= 2) {
          this._n.setAttr(String(k || ""), String(v === undefined || v === null ? "" : v));
          return this;
        }
        return this._n.attr(String(k || ""));
      };
      EP.absUrl = function (k) { return this._n.absUrl(String(k || "")); };
      EP.hasAttr = function (k) { return this._n.hasAttr(String(k || "")); };
      EP.removeAttr = function (k) { this._n.removeAttrNode(String(k || "")); return this; };
      EP.attributes = function () {
        return typeof __htmlAttributeList === "function"
          ? __htmlAttributeList(this.outerHtml()) : this._n.attributesDictionary();
      };
      EP.text = function (v) {
        if (arguments.length >= 1) { this._n.setText(String(v === undefined || v === null ? "" : v)); return this; }
        return this._n.text();
      };
      EP.ownText = function () { return this._n.ownText(); };
      EP.textNodes = function () {
        return this._n.textNodesArray().map(function (t) {
          return {
            text: function () { return t; },
            getWholeText: function () { return t; },
            toString: function () { return t; },
            valueOf: function () { return t; }
          };
        });
      };
      EP.html = function (v) {
        if (arguments.length >= 1) { this._n.setHtml(String(v === undefined || v === null ? "" : v)); return this; }
        return this._n.html();
      };
      EP.outerHtml = function () { return this._n.outerHtml(); };
      EP.data = function () { return this._n.data(); };
      EP.tagName = function () { return this._n.tagName(); };
      EP.nodeName = function () { return this._n.tagName(); };
      EP.id = function () { return this._n.id(); };
      EP.className = function () { return this._n.className(); };
      EP.hasClass = function (c) { return this._n.hasClass(String(c || "")); };
      EP.addClass = function (c) { this._n.addClassNode(String(c || "")); return this; };
      EP.removeClass = function (c) { this._n.removeClassNode(String(c || "")); return this; };
      EP.parent = function () { return wrapOne(this._n.parentNode()); };
      EP.parents = function () { return wrapList(this._n.parentsArray()); };
      EP.children = function () { return wrapList(this._n.childrenArray()); };
      EP.child = function (index) {
        var i = Number(index);
        return Number.isFinite(i) && i >= 0 && i <= 2147483647 ? wrapOne(this._n.childNode(Math.trunc(i))) : null;
      };
      EP.siblingElements = function () { return wrapList(this._n.siblingsArray()); };
      EP.nextElementSibling = function () { return wrapOne(this._n.nextElementSiblingNode()); };
      EP.previousElementSibling = function () { return wrapOne(this._n.previousElementSiblingNode()); };
      EP.closest = function (q) { return wrapOne(this._n.closestNode(String(q || ""))); };
      EP.clone = function () { return wrapOne(this._n.cloneNode()); };
      EP.equals = function (other) { return Boolean(other && other._n && this._n.sameIdentityAs(other._n)); };
      EP.remove = function () { this._n.removeNode(); return this; };
      EP.empty = function () { this._n.emptyNode(); return this; };
      EP.append = function (h) { this._n.appendHtml(String(h === undefined || h === null ? "" : h)); return this; };
      EP.appendText = function (text) { this._n.appendTextNode(String(text == null ? "" : text)); return this; };
      EP.prepend = function (h) { this._n.prependHtml(String(h === undefined || h === null ? "" : h)); return this; };
      EP.before = function (h) { this._n.beforeHtml(String(h === undefined || h === null ? "" : h)); return this; };
      EP.after = function (h) { this._n.afterHtml(String(h === undefined || h === null ? "" : h)); return this; };
      EP.appendChild = function (child) {
        if (child && child._n) this._n.appendChildNode(child._n);
        else if (child && typeof child.outerHtml === "function") this._n.appendHtml(child.outerHtml());
        return this;
      };
      EP.replaceWith = function (replacement) {
        if (replacement && replacement._n) this._n.replaceWithNode(replacement._n);
        else if (replacement && typeof replacement.outerHtml === "function") this.before(replacement.outerHtml()).remove();
      };
      EP.body = function () { return this.selectFirst("body") || this; };
      EP.head = function () { return this.selectFirst("head") || this; };
      EP.title = function () { var t = this.selectFirst("title"); return t ? t.text() : ""; };
      EP.createElement = function (tag) { return wrapOne(_nativeJsoupBridge.createElement(String(tag || ""))); };
      EP.toString = function () { return this.outerHtml(); };
      EP.valueOf = function () { return this.outerHtml(); };

      // ---- org.jsoup.Connection & Jsoup.connect(url) ----
      var ConnectionMethod = {
        GET: "GET", POST: "POST", PUT: "PUT", DELETE: "DELETE", PATCH: "PATCH", HEAD: "HEAD", OPTIONS: "OPTIONS"
      };

      function JsoupConnection(url) {
        this._url = String(url || "");
        this._method = "GET";
        this._headers = {};
        this._cookies = {};
        this._data = [];
        this._requestBody = null;
        this._timeout = 30000;
        this._maxBodySize = 2 * 1024 * 1024;
        this._ignoreContentType = false;
        this._ignoreHttpErrors = false;
        this._followRedirects = true;
      }
      var CP = JsoupConnection.prototype;
      CP.url = function (u) { this._url = String(u || ""); return this; };
      CP.method = function (m) {
        this._method = (typeof m === "string" ? m : (m && m.name ? m.name : "GET")).toUpperCase();
        return this;
      };
      CP.header = function (k, v) { if (k != null) this._headers[String(k)] = String(v === undefined || v === null ? "" : v); return this; };
      CP.headers = function (map) {
        if (map && typeof map === "object") {
          for (var k in map) if (Object.prototype.hasOwnProperty.call(map, k)) this._headers[String(k)] = String(map[k]);
        }
        return this;
      };
      CP.userAgent = function (ua) { return this.header("User-Agent", ua); };
      CP.referrer = function (ref) { return this.header("Referer", ref); };
      CP.cookie = function (k, v) { if (k != null) this._cookies[String(k)] = String(v === undefined || v === null ? "" : v); return this; };
      CP.cookies = function (map) {
        if (map && typeof map === "object") {
          for (var k in map) if (Object.prototype.hasOwnProperty.call(map, k)) this._cookies[String(k)] = String(map[k]);
        }
        return this;
      };
      CP.data = function (a, b) {
        if (arguments.length === 1 && a && typeof a === "object") {
          for (var k in a) if (Object.prototype.hasOwnProperty.call(a, k)) this._data.push([String(k), String(a[k])]);
        } else if (arguments.length >= 2) {
          this._data.push([String(a), String(b === undefined || b === null ? "" : b)]);
        }
        return this;
      };
      CP.requestBody = function (body) { this._requestBody = body === undefined || body === null ? null : String(body); return this; };
      function connectionLimit(value) {
        var n = Number(value);
        if (!Number.isInteger(n) || n < 0 || n > 2147483647) throw new Error("java.lang.IllegalArgumentException");
        return n;
      }
      CP.timeout = function (ms) { this._timeout = connectionLimit(ms); return this; };
      CP.ignoreContentType = function (flag) { this._ignoreContentType = Boolean(flag); return this; };
      CP.ignoreHttpErrors = function (flag) { this._ignoreHttpErrors = Boolean(flag); return this; };
      CP.followRedirects = function (flag) { this._followRedirects = Boolean(flag); return this; };
      CP.maxBodySize = function (bytes) { this._maxBodySize = connectionLimit(bytes); return this; };
      CP.execute = function () {
        var reqUrl = (typeof __absoluteLegadoURL === "function") ? (__absoluteLegadoURL(this._url) || this._url) : this._url;
        var hdrs = {};
        for (var k in this._headers) if (Object.prototype.hasOwnProperty.call(this._headers, k)) hdrs[k] = this._headers[k];
        var cookiePairs = [];
        for (var ck in this._cookies) if (Object.prototype.hasOwnProperty.call(this._cookies, ck)) cookiePairs.push(ck + "=" + this._cookies[ck]);
        if (cookiePairs.length > 0) {
          hdrs["Cookie"] = hdrs["Cookie"] ? (hdrs["Cookie"] + "; " + cookiePairs.join("; ")) : cookiePairs.join("; ");
        }
        var body = this._requestBody;
        if (this._data.length > 0) {
          var encoded = this._data.map(function (p) {
            return encodeURIComponent(p[0]) + "=" + encodeURIComponent(p[1]);
          }).join("&");
          if (this._method === "GET" || this._method === "HEAD") {
            var hash = reqUrl.indexOf("#");
            var path = hash < 0 ? reqUrl : reqUrl.slice(0, hash);
            reqUrl = path + (path.indexOf("?") >= 0 ? "&" : "?") + encoded + (hash < 0 ? "" : reqUrl.slice(hash));
          } else if (body === null) {
            body = encoded;
            if (!hdrs["Content-Type"] && !hdrs["content-type"]) {
              hdrs["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8";
            }
          }
        }
        var raw = _nativeJavaHTTPExecute(reqUrl, this._method, body, hdrs, {
          followRedirects: this._followRedirects, timeout: this._timeout,
          maxBodySize: this._maxBodySize, allowTruncation: true
        });
        if (!raw || raw.error) throw new Error("java.io.IOException: " + (raw && raw.error || "HTTP request failed"));
        var respBody = String(raw && raw.body !== undefined && raw.body !== null ? raw.body : "");
        var respUrl = String(raw && raw.url ? raw.url : reqUrl);
        var respStatus = Number(raw && raw.statusCode ? raw.statusCode : 0);
        var respHeaders = (raw && raw.headers && typeof raw.headers === "object") ? raw.headers : {};
        if (!this._ignoreHttpErrors && (respStatus < 200 || respStatus >= 400)) {
          throw new Error("org.jsoup.HttpStatusException: HTTP " + respStatus);
        }
        var parsedCookies = {};
        var contentType = "";
        for (var hk in respHeaders) {
          if (!Object.prototype.hasOwnProperty.call(respHeaders, hk)) continue;
          if (hk.toLowerCase() === "content-type") contentType = String(respHeaders[hk]);
          if (hk.toLowerCase() === "set-cookie") {
            var parts = String(respHeaders[hk]).split(/,(?=[^;]+=)/);
            for (var pi = 0; pi < parts.length; pi++) {
              var kv = parts[pi].split(";")[0];
              var eq = kv.indexOf("=");
              if (eq > 0) parsedCookies[kv.slice(0, eq).trim()] = kv.slice(eq + 1).trim();
            }
          }
        }
        var mime = contentType.split(";")[0].trim().toLowerCase();
        if (!this._ignoreContentType && mime && mime.indexOf("text/") !== 0
            && mime !== "application/xml" && !mime.endsWith("+xml")) {
          throw new Error("org.jsoup.UnsupportedMimeTypeException: " + mime);
        }
        return {
          statusCode: function () { return respStatus; },
          statusMessage: function () { return respStatus >= 200 && respStatus < 300 ? "OK" : ("HTTP " + respStatus); },
          url: function () { return respUrl; },
          body: function () { return respBody; },
          bodyAsBytes: function () { return _nativeBase64DecodeToByteArray(String(raw.rawBodyBase64 || ""), 0); },
          contentType: function () { return this.header("Content-Type") || ""; },
          header: function (name) {
            var lower = String(name || "").toLowerCase();
            for (var h in respHeaders) if (Object.prototype.hasOwnProperty.call(respHeaders, h) && h.toLowerCase() === lower) return respHeaders[h];
            return null;
          },
          headers: function () { return respHeaders; },
          cookie: function (name) { return parsedCookies[String(name)] !== undefined ? parsedCookies[String(name)] : null; },
          cookies: function () { return parsedCookies; },
          parse: function () { return wrapOne(_nativeJsoupBridge.parse(respBody, respUrl)); }
        };
      };
      CP.get = function () { this._method = "GET"; return this.execute().parse(); };
      CP.post = function () { this._method = "POST"; return this.execute().parse(); };

      // ---- Attach to both org.jsoup and Packages.org.jsoup ----
      var liveJsoup = {
        __packageName: "org.jsoup.Jsoup",
        parse: function (html, baseUri) {
          return wrapOne(_nativeJsoupBridge.parse(String(html === undefined || html === null ? "" : html), String(baseUri || "")));
        },
        parseBodyFragment: function (html, baseUri) {
          return wrapOne(_nativeJsoupBridge.parseBodyFragment(String(html === undefined || html === null ? "" : html), String(baseUri || "")));
        },
        connect: function (url) { return new JsoupConnection(url); }
      };

      if (typeof org === "object" && org && org.jsoup) {
        org.jsoup.Jsoup = liveJsoup;
        org.jsoup.Connection = { Method: ConnectionMethod };
        org.jsoup.nodes = { Element: LiveElement, Document: LiveElement };
      }
      if (typeof Packages === "object" && Packages && Packages.org && Packages.org.jsoup) {
        Packages.org.jsoup.Jsoup = liveJsoup;
        Packages.org.jsoup.Connection = { __packageName: "org.jsoup.Connection", Method: ConnectionMethod };
        Packages.org.jsoup.nodes = {
          __packageName: "org.jsoup.nodes",
          Element: LiveElement,
          Document: LiveElement
        };
        if (Packages.org.jsoup.select) {
          Packages.org.jsoup.select.Elements = function (items) { return new LiveElements(collectionItems(items)); };
        }
      }
    })(typeof globalThis !== "undefined" ? globalThis : this);
    """#
}
