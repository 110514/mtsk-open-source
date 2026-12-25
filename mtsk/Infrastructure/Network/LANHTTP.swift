import Foundation

/// Same-origin reading routes are isolated from the disk-backed upload routes.
struct LANHTTP: Sendable {
    struct Request: Sendable {
        let route: String
        let body: Data
        let userAgent: String
    }

    struct Response: Sendable {
        let status: Int
        let mime: String
        let body: Data

        init(_ text: String, mime: String) {
            status = 200
            self.mime = mime + "; charset=utf-8"
            body = Data(text.utf8)
        }

        init(_ object: [String: Any], status: Int = 200) {
            self.status = status
            mime = "application/json; charset=utf-8"
            body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        }

        init(_ data: Data, mime: String, status: Int = 200) {
            self.status = status
            self.mime = mime
            self.body = data
        }

        static func problem(_ code: Int, _ message: String, code errorCode: String? = nil) -> Self {
            var payload = ["error": message]
            if let errorCode { payload["code"] = errorCode }
            return Self(payload, status: code)
        }
    }

    let handle: @Sendable (Request) async -> Response
    static let maxBody = 8192
    static let securityHeaders = "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src blob: data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"

    static func validate(method: String, path: String, headers: [String: String], authority: String) -> Response? {
        guard headers["host"] == authority, headers["transfer-encoding"] == nil else {
            return .problem(403, "请使用手机上显示的地址。")
        }
        if method == "GET", ["/", "/reader.css", "/reader.js"].contains(path) || path.hasPrefix("/api/v1/cover/") { return nil }
        guard method == "POST", path.hasPrefix("/api/") else { return .problem(404, "页面不存在。") }
        guard headers["origin"] == "http://" + authority,
              headers["content-type"]?.lowercased().split(separator: ";").first == "application/json",
              let length = headers["content-length"].flatMap(Int.init), length > 0 else {
            return .problem(403, "请从阅读页面重新连接。")
        }
        return length <= maxBody ? nil : .problem(413, "请求过大。")
    }
}
