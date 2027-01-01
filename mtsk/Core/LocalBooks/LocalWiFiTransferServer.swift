//
//  LocalWiFiTransferServer.swift
//  mtsk
//
//  Zero-dependency LAN HTTP server built on Network.framework (NWListener)
//  for transferring local books (EPUB/PDF/TXT) and custom fonts (TTF/OTF/TTC)
//  from a desktop or mobile browser on the same Wi-Fi network.
//

import Darwin
import Foundation
import Network

enum LocalWiFiTransferKind: String, Sendable {
    case book
    case font

    var allowedExtensions: Set<String> {
        switch self {
        case .book: return ["epub", "pdf", "txt", "mobi", "azw3"]
        case .font: return ["ttf", "otf", "ttc"]
        }
    }

    var maximumFileBytes: Int {
        switch self {
        case .book:
            return LocalBook.maximumImportBytes
        case .font:
            return ReaderAppearanceLibrary.maximumFontFileSize
        }
    }

    func maximumBodyBytes(isMultipart: Bool) -> Int {
        guard isMultipart else { return maximumFileBytes }
        let overhead = (self == .book ? 8 : 2) * 1024 * 1024
        return maximumFileBytes + overhead
    }
}

struct LocalWiFiTransferEvent: Identifiable, Sendable {
    let id = UUID()
    let kind: LocalWiFiTransferKind
    let fileName: String
    let message: String
    let succeeded: Bool
    let timestamp = Date()
}

struct LocalWiFiTransferUploadError: LocalizedError, Sendable {
    let statusCode: Int
    let message: String
    var errorDescription: String? { message }
}

/// Streaming, disk-backed LAN HTTP/1.1 server for uploading books and fonts.
final class LocalWiFiTransferServer: @unchecked Sendable {
    typealias UploadHandler = @Sendable (LocalWiFiTransferKind, URL, String) async throws -> String

    struct Configuration: Sendable {
        let initialTab: LocalWiFiTransferKind
        let preferredPort: UInt16
        let allowBookUpload: Bool
        let allowFontUpload: Bool
        let localOnly: Bool
        let reading: LANHTTP?
        let bindHost: String?
        let allowPortFallback: Bool

        init(
            initialTab: LocalWiFiTransferKind = .book,
            preferredPort: UInt16 = 8080,
            allowBookUpload: Bool = true,
            allowFontUpload: Bool = true,
            localOnly: Bool = false,
            reading: LANHTTP? = nil,
            bindHost: String? = nil,
            allowPortFallback: Bool = true
        ) {
            self.initialTab = initialTab
            self.preferredPort = preferredPort
            self.allowBookUpload = allowBookUpload
            self.allowFontUpload = allowFontUpload
            self.localOnly = localOnly
            self.reading = reading
            self.bindHost = bindHost
            self.allowPortFallback = allowPortFallback
        }
    }

    enum State: Sendable, Equatable {
        case stopped
        case starting
        case running(port: UInt16, urlString: String)
        case failed(String)
    }

    private let configuration: Configuration
    private let uploadHandler: UploadHandler
    private let onStateChange: @Sendable (State) -> Void
    private let onEvent: @Sendable (LocalWiFiTransferEvent) -> Void
    private let queue = DispatchQueue(label: "com.mantou.mtsk.wifi-transfer", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let queueKey = DispatchSpecificKey<Void>()
    private var listener: NWListener?
    private var activeSessions: [ObjectIdentifier: ConnectionSession] = [:]
    private var isStopped = true
    private var authority = ""

    init(
        configuration: Configuration = .init(),
        uploadHandler: @escaping UploadHandler,
        onStateChange: @escaping @Sendable (State) -> Void = { _ in },
        onEvent: @escaping @Sendable (LocalWiFiTransferEvent) -> Void = { _ in }
    ) {
        self.configuration = configuration
        self.uploadHandler = uploadHandler
        self.onStateChange = onStateChange
        self.onEvent = onEvent
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        stop()
    }

    private func onQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil { work() }
        else { queue.sync(execute: work) }
    }

    func start() {
        onQueue {
            guard isStopped else { return }
            isStopped = false
            onStateChange(.starting)
            let host: String
            if configuration.localOnly {
                host = "127.0.0.1"
            } else if let requested = configuration.bindHost?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
                host = requested
            } else if let detected = Self.localWiFiIPv4Address() {
                host = detected
            } else {
                onStateChange(.failed("请先连接 Wi-Fi，再重新启动服务。"))
                return
            }
            // Only the address shown on this device grants access to the current transfer session.
            let sessionPath = configuration.reading != nil ? "" : "/" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            startListener(host: host, port: configuration.preferredPort, sessionPath: sessionPath, allowFallbackPort: configuration.allowPortFallback)
        }
    }

    private static func portMessage(port: UInt16, error: Error) -> String {
        let rawCode: Int32
        if case .posix(let code)? = error as? NWError { rawCode = Int32(code.rawValue) }
        else { rawCode = Int32((error as NSError).code) }
        if rawCode == EADDRINUSE {
            return "端口 \(port) 已被占用，请更换端口。"
        }
        return "无法使用地址和端口 \(port) 启动局域网服务：\(error.localizedDescription)"
    }

    func stop() {
        onQueue {
            guard !isStopped else { return }
            isStopped = true
            listener?.cancel()
            listener = nil
            let sessions = Array(activeSessions.values)
            for session in sessions { session.cancel() }
            onStateChange(.stopped)
        }
    }

    private func startListener(host: String, port: UInt16, sessionPath: String, allowFallbackPort: Bool) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            if allowFallbackPort && port != 0 {
                startListener(host: host, port: 0, sessionPath: sessionPath, allowFallbackPort: false)
                return
            }
            onStateChange(.failed(Self.portMessage(port: port, error: error)))
            return
        }

        listener = newListener

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener, self.listener === newListener else { return }
            switch state {
            case .ready:
                let actualPort = newListener.port?.rawValue ?? port
                self.authority = "\(host):\(actualPort)"
                self.onStateChange(.running(port: actualPort, urlString: "http://\(host):\(actualPort)\(sessionPath)/"))
            case .failed(let error):
                newListener.cancel()
                if allowFallbackPort && port != 0 {
                    self.startListener(host: host, port: 0, sessionPath: sessionPath, allowFallbackPort: false)
                } else {
                    self.onStateChange(.failed(Self.portMessage(port: port, error: error)))
                }
            case .cancelled:
                break
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self, weak newListener] connection in
            guard let self, let newListener, self.listener === newListener else { connection.cancel(); return }
            self.handleConnection(connection, sessionPath: sessionPath)
        }

        newListener.start(queue: queue)
    }

    private func handleConnection(_ connection: NWConnection, sessionPath: String) {
        let id = ObjectIdentifier(connection)
        guard activeSessions.count < 8 else {
            connection.cancel()
            return
        }
        let session = ConnectionSession(
            connection: connection,
            configuration: configuration,
            authority: authority,
            queue: queue,
            sessionPath: sessionPath,
            uploadHandler: uploadHandler,
            onEvent: onEvent,
            onClose: { [weak self] in
                self?.activeSessions.removeValue(forKey: id)
            }
        )
        activeSessions[id] = session
        session.start()
    }

    // MARK: - Helpers (Static & Testable)

    static func sanitizeFileName(_ rawName: String, percentEncoded: Bool = true) -> String {
        let decoded = percentEncoded ? (rawName.removingPercentEncoding ?? rawName) : rawName
        let normalized = decoded.replacingOccurrences(of: "\\", with: "/")
        let base = (normalized as NSString).lastPathComponent
        let cleaned = base.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar != "/" && scalar != "\\" && scalar != "\0"
        }
        var result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix(".") {
            result.removeFirst()
        }
        return result
    }

    /// Active IPv4 addresses, preferring Wi-Fi (`en0`) and primary `en*` interfaces.
    static func localWiFiIPv4Addresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var preferred: [String] = []
        var primary: [String] = []
        var others: [String] = []
        var seen = Set<String>()
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname,
                socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.hasPrefix("169.254."), !ip.hasPrefix("127."), seen.insert(ip).inserted else { continue }
            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" { preferred.append(ip) }
            else if name.hasPrefix("en") { primary.append(ip) }
            else { others.append(ip) }
        }
        return preferred + primary + others
    }

    static func localWiFiIPv4Address() -> String? {
        localWiFiIPv4Addresses().first
    }

    /// Extracts the first file part from a disk-backed `multipart/form-data` payload without loading the entire file into RAM.
    static func extractMultipartFile(
        from rawBodyURL: URL,
        boundary: String,
        destinationDirectory: URL,
        maximumFileBytes: Int = LocalBook.maximumImportBytes
    ) throws -> (fileName: String, fileURL: URL) {
        let invalid = LocalWiFiTransferUploadError(statusCode: 400, message: "表单上传不完整或格式无效。")
        guard (1...70).contains(boundary.utf8.count), boundary.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else { throw invalid }
        let handle = try FileHandle(forReadingFrom: rawBodyURL)
        defer { try? handle.close() }
        let opening = Data("--\(boundary)\r\n".utf8)
        let separator = Data("\r\n\r\n".utf8)
        let marker = Data("\r\n--\(boundary)".utf8)
        let newLine = Data("\r\n".utf8)
        let closing = Data("--".utf8)
        guard try handle.read(upToCount: opening.count) == opening else { throw invalid }
        let size = try handle.seekToEnd()

        // Keep enough overlap for a delimiter and its suffix split across two disk reads.
        func nextBoundary(after start: UInt64) throws -> (offset: UInt64, next: UInt64, final: Bool) {
            var offset = start
            let overlap = marker.count + 3
            while offset < size {
                try Task.checkCancellation()
                try handle.seek(toOffset: offset)
                let chunk = try handle.read(upToCount: 128 * 1024) ?? Data()
                var searchStart = chunk.startIndex
                while let hit = chunk.range(of: marker, in: searchStart..<chunk.endIndex) {
                    let end = hit.upperBound
                    let suffix = chunk[end...]
                    let final = suffix.starts(with: closing)
                    let validEnd = final && (offset + UInt64(end + 2) == size || suffix.dropFirst(2).starts(with: newLine))
                    if validEnd || suffix.starts(with: newLine) {
                        return (offset + UInt64(hit.lowerBound), offset + UInt64(end + 2), final)
                    }
                    searchStart = end
                }
                guard chunk.count > overlap, offset + UInt64(chunk.count) < size else { break }
                offset += UInt64(chunk.count - overlap)
            }
            throw invalid
        }

        var cursor = UInt64(opening.count)
        var file: (name: String, start: UInt64, length: UInt64)?
        while true {
            try handle.seek(toOffset: cursor)
            let head = try handle.read(upToCount: 32 * 1024) ?? Data()
            guard let end = head.range(of: separator),
                  let headers = String(data: head[..<end.lowerBound], encoding: .utf8) else { throw invalid }
            let start = cursor + UInt64(end.upperBound)
            let boundary = try nextBoundary(after: start)
            if file == nil, let name = parseMultipartFileName(from: headers) {
                let safe = sanitizeFileName(name, percentEncoded: false)
                guard !safe.isEmpty, boundary.offset > start else { throw invalid }
                file = (safe, start, boundary.offset - start)
            }
            if boundary.final { break }
            cursor = boundary.next
        }
        guard let file else { throw invalid }
        guard maximumFileBytes > 0, file.length <= UInt64(maximumFileBytes) else {
            throw LocalWiFiTransferUploadError(statusCode: 413, message: "文件体积超出允许上限。")
        }
        let target = destinationDirectory.appendingPathComponent(file.name)
        try Data().write(to: target, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: target)
        defer { try? writer.close() }
        try handle.seek(toOffset: file.start)
        var remaining = file.length
        while remaining > 0 {
            try Task.checkCancellation()
            guard let bytes = try handle.read(upToCount: Int(min(remaining, 128 * 1024))), !bytes.isEmpty else { throw invalid }
            try writer.write(contentsOf: bytes)
            remaining -= UInt64(bytes.count)
        }
        return (file.name, target)
    }

    static func parseMultipartBoundary(from contentType: String) -> String? {
        for piece in contentType.split(separator: ";") {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var value = String(trimmed.dropFirst("boundary=".count))
                if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    static func parseMultipartFileName(from partHeaders: String) -> String? {
        // Prefer RFC 5987 filename*=UTF-8''... if present
        let ns = partHeaders as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let rx = try? NSRegularExpression(pattern: #"filename\*\s*=\s*UTF-8''([^\r\n;]+)"#, options: [.caseInsensitive]),
           let match = rx.firstMatch(in: partHeaders, range: range), match.numberOfRanges > 1 {
            return ns.substring(with: match.range(at: 1)).removingPercentEncoding
        }
        if let rx = try? NSRegularExpression(pattern: #"filename\s*=\s*"([^"]+)""#, options: [.caseInsensitive]),
           let match = rx.firstMatch(in: partHeaders, range: range), match.numberOfRanges > 1 {
            return ns.substring(with: match.range(at: 1))
        }
        return nil
    }
}

// MARK: - Per-Connection HTTP/1.1 State Machine

private final class ConnectionSession: @unchecked Sendable {
    private static let maxHeaderBytes = 32 * 1024

    private let connection: NWConnection
    private let configuration: LocalWiFiTransferServer.Configuration
    private let queue: DispatchQueue
    private let sessionPath: String
    private let authority: String
    private var jsonBody = Data()
    private let stagingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("mtsk-wifi-transfer-\(UUID().uuidString)", isDirectory: true)
    private let uploadHandler: LocalWiFiTransferServer.UploadHandler
    private let onEvent: @Sendable (LocalWiFiTransferEvent) -> Void
    private let onClose: @Sendable () -> Void

    private var headerBuffer = Data()
    private var parsedRequest: RequestHead?
    private var bodyFileURL: URL?
    private var bodyFileHandle: FileHandle?
    private var bodyBytesReceived = 0
    private var finished = false
    private var closed = false
    private var requestTask: Task<Void, Never>?
    private let idleTimer: DispatchSourceTimer

    private struct RequestHead {
        let method: String
        var path: String
        let queryItems: [String: String]
        let headers: [String: String]
        let contentLength: Int
    }

    init(
        connection: NWConnection,
        configuration: LocalWiFiTransferServer.Configuration,
        authority: String,
        queue: DispatchQueue,
        sessionPath: String,
        uploadHandler: @escaping LocalWiFiTransferServer.UploadHandler,
        onEvent: @escaping @Sendable (LocalWiFiTransferEvent) -> Void,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.configuration = configuration
        self.queue = queue
        self.sessionPath = sessionPath
        self.authority = authority
        self.idleTimer = DispatchSource.makeTimerSource(queue: queue)
        self.uploadHandler = uploadHandler
        self.onEvent = onEvent
        self.onClose = onClose
    }

    func start() {
        idleTimer.setEventHandler { [weak self] in self?.cleanupAndClose() }
        idleTimer.schedule(deadline: .now() + 60)
        idleTimer.resume()
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.cleanupAndClose() }
            if case .cancelled = state { self?.cleanupAndClose() }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    func cancel() {
        cleanupAndClose()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let error {
                _ = error
                self.cleanupAndClose()
                return
            }
            if let data, !data.isEmpty {
                self.idleTimer.schedule(deadline: .now() + 60)
                self.processChunk(data)
            }
            if !self.finished {
                if isComplete {
                    if self.configuration.reading == nil, let head = self.parsedRequest, self.bodyBytesReceived >= head.contentLength {
                        self.dispatchCompletedRequest(head)
                    } else {
                        self.cleanupAndClose()
                    }
                } else {
                    self.receiveNext()
                }
            }
        }
    }

    private func processChunk(_ chunk: Data) {
        if parsedRequest == nil {
            headerBuffer.append(chunk)
            let separator = Data("\r\n\r\n".utf8)
            let range = headerBuffer.range(of: separator)
            if (range?.upperBound ?? headerBuffer.count) > Self.maxHeaderBytes {
                sendJSON(status: 431, payload: ["ok": false, "error": "请求头过大。"])
                return
            }
            guard let range else { return }

            let headData = headerBuffer[..<range.lowerBound]
            let leftover = Data(headerBuffer[range.upperBound...])
            headerBuffer.removeAll(keepingCapacity: false)

            guard var head = parseHead(headData) else {
                sendJSON(status: 400, payload: ["ok": false, "error": "无法解析 HTTP 请求。"])
                return
            }
            if let reading = configuration.reading {
                if let error = LANHTTP.validate(method: head.method, path: head.path, headers: head.headers, authority: authority) {
                    sendReading(error)
                    return
                }
                parsedRequest = head
                receiveReading(leftover, head: head, reading: reading)
                return
            }
            guard head.path == sessionPath || head.path.hasPrefix(sessionPath + "/") else {
                sendJSON(status: 404, payload: ["ok": false, "error": "请打开设备上显示的本次传输地址。"])
                return
            }
            head.path.removeFirst(sessionPath.count)
            if head.path.isEmpty { head.path = "/" }
            parsedRequest = head

            // Handle immediate GET/OPTIONS routes without expecting a body.
            if head.method == "GET" || head.method == "OPTIONS" {
                handleImmediateRequest(head)
                return
            }

            guard head.method == "POST", let kind = uploadKind(for: head.path) else {
                sendJSON(status: 404, payload: ["ok": false, "error": "不支持的接口路径。"])
                return
            }

            guard (kind == .book && configuration.allowBookUpload) || (kind == .font && configuration.allowFontUpload) else {
                sendJSON(status: 403, payload: ["ok": false, "error": "当前入口未开放此类型上传。"])
                return
            }

            let isMultipart = head.headers["content-type"]?.lowercased().hasPrefix("multipart/form-data") == true
            let rawFileName = head.headers["x-file-name"] ?? head.queryItems["filename"] ?? ""
            let safeName = LocalWiFiTransferServer.sanitizeFileName(rawFileName, percentEncoded: head.headers["x-file-name"] != nil)
            let ext = (safeName as NSString).pathExtension.lowercased()
            guard isMultipart || kind.allowedExtensions.contains(ext) else {
                sendJSON(status: 400, payload: ["ok": false, "error": "文件名或文件格式不受支持。"])
                return
            }
            guard head.contentLength > 0 else {
                sendJSON(status: 400, payload: ["ok": false, "error": "上传内容为空。"])
                return
            }
            guard head.contentLength <= kind.maximumBodyBytes(isMultipart: isMultipart) else {
                sendJSON(status: 413, payload: ["ok": false, "error": "文件体积超出允许上限。"])
                return
            }

            // Prepare disk-backed staging file so large files never sit in RAM.
            let rawURL = stagingRoot.appendingPathComponent(".body")
            do {
                try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: false)
                try Data().write(to: rawURL)
                let handle = try FileHandle(forWritingTo: rawURL)
                bodyFileURL = rawURL
                bodyFileHandle = handle
            } catch {
                sendJSON(status: 500, payload: ["ok": false, "error": "无法创建临时缓存文件。"])
                return
            }

            if !leftover.isEmpty {
                appendBodyBytes(leftover, head: head)
            }
        } else if let head = parsedRequest {
            if let reading = configuration.reading {
                receiveReading(chunk, head: head, reading: reading)
            } else {
                appendBodyBytes(chunk, head: head)
            }
        }
    }

    private func receiveReading(_ data: Data, head: RequestHead, reading: LANHTTP) {
        if head.method == "POST" {
            guard jsonBody.count + data.count <= head.contentLength else {
                sendReading(.problem(400, "请求长度不符。"))
                return
            }
            jsonBody.append(data)
            guard jsonBody.count == head.contentLength else { return }
        }
        finished = true
        let request = LANHTTP.Request(route: head.path, body: jsonBody, userAgent: head.headers["user-agent"] ?? "")
        requestTask = Task { [weak self, queue] in
            let reply = await reading.handle(request)
            guard !Task.isCancelled else { return }
            queue.async { [weak self] in self?.sendReading(reply) }
        }
    }

    private func sendReading(_ reply: LANHTTP.Response) {
        guard !closed else { return }
        let reason = HTTPURLResponse.localizedString(forStatusCode: reply.status)
        sendRaw(status: reply.status, statusText: reason.unicodeScalars.allSatisfy(\.isASCII) ? reason : "Response",
                contentType: reply.mime, body: reply.body)
    }

    private func appendBodyBytes(_ data: Data, head: RequestHead) {
        let remaining = max(0, head.contentLength - bodyBytesReceived)
        let toWrite = data.prefix(remaining)
        guard !toWrite.isEmpty else {
            dispatchCompletedRequest(head)
            return
        }
        do {
            try bodyFileHandle?.write(contentsOf: toWrite)
            bodyBytesReceived += toWrite.count
        } catch {
            sendJSON(status: 500, payload: ["ok": false, "error": "写入临时文件失败：\(error.localizedDescription)"])
            return
        }
        if bodyBytesReceived >= head.contentLength {
            dispatchCompletedRequest(head)
        }
    }

    private func handleImmediateRequest(_ head: RequestHead) {
        if head.method == "OPTIONS" {
            sendRaw(status: 204, statusText: "No Content", contentType: "text/plain", body: Data())
            return
        }
        switch head.path {
        case "/", "/index.html":
            let html = LocalWiFiTransferWebPage.html(
                sessionPath: sessionPath,
                initialTab: configuration.initialTab,
                allowBook: configuration.allowBookUpload,
                allowFont: configuration.allowFontUpload
            )
            sendRaw(status: 200, statusText: "OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8))
        case "/api/status":
            sendJSON(status: 200, payload: [
                "ok": true,
                "allowBook": configuration.allowBookUpload,
                "allowFont": configuration.allowFontUpload,
                "initialTab": configuration.initialTab.rawValue
            ])
        default:
            sendJSON(status: 404, payload: ["ok": false, "error": "页面不存在。"])
        }
    }

    private func dispatchCompletedRequest(_ head: RequestHead) {
        guard !finished else { return }
        finished = true
        try? bodyFileHandle?.close()
        bodyFileHandle = nil

        guard let kind = uploadKind(for: head.path), let rawURL = bodyFileURL else {
            sendJSON(status: 400, payload: ["ok": false, "error": "上传状态异常。"])
            return
        }

        let stagingRoot = self.stagingRoot
        let uploadHandler = self.uploadHandler
        idleTimer.cancel()

        requestTask = Task.detached(priority: .userInitiated) { [weak self] in
            defer { try? FileManager.default.removeItem(at: stagingRoot) }
            var displayFileName = "未命名文件"
            do {
                let targetURL: URL
                let contentType = head.headers["content-type"] ?? ""
                if contentType.lowercased().hasPrefix("multipart/form-data") {
                    guard let boundary = LocalWiFiTransferServer.parseMultipartBoundary(from: contentType) else {
                        throw LocalWiFiTransferUploadError(statusCode: 400, message: "表单缺少分隔标记。")
                    }
                    let extracted = try LocalWiFiTransferServer.extractMultipartFile(
                        from: rawURL,
                        boundary: boundary,
                        destinationDirectory: stagingRoot,
                        maximumFileBytes: kind.maximumFileBytes
                    )
                    displayFileName = extracted.fileName
                    targetURL = extracted.fileURL
                    try? FileManager.default.removeItem(at: rawURL)
                } else {
                    let rawName = head.headers["x-file-name"] ?? head.queryItems["filename"] ?? ""
                    let safeName = LocalWiFiTransferServer.sanitizeFileName(rawName, percentEncoded: head.headers["x-file-name"] != nil)
                    guard !safeName.isEmpty else {
                        throw LocalWiFiTransferUploadError(statusCode: 400, message: "缺少有效的文件名。")
                    }
                    displayFileName = safeName
                    let namedURL = stagingRoot.appendingPathComponent(safeName)
                    try FileManager.default.moveItem(at: rawURL, to: namedURL)
                    targetURL = namedURL
                }

                let ext = URL(fileURLWithPath: displayFileName).pathExtension.lowercased()
                guard kind.allowedExtensions.contains(ext) else {
                    let supported = kind.allowedExtensions.sorted().joined(separator: " / ").uppercased()
                    throw LocalWiFiTransferUploadError(statusCode: 400, message: "不支持的格式，仅支持 \(supported)。")
                }
                let fileSize = ((try FileManager.default.attributesOfItem(atPath: targetURL.path))[.size] as? NSNumber)?.intValue ?? 0
                guard fileSize > 0, fileSize <= kind.maximumFileBytes else {
                    throw LocalWiFiTransferUploadError(statusCode: 413, message: "文件为空或超过导入体积上限。")
                }

                try Task.checkCancellation()
                let message = try await uploadHandler(kind, targetURL, displayFileName)
                self?.completeUpload(kind: kind, name: displayFileName, status: 200, message: message)
            } catch is CancellationError {
                return
            } catch let error as LocalWiFiTransferUploadError {
                self?.completeUpload(kind: kind, name: displayFileName, status: error.statusCode, message: error.message)
            } catch {
                self?.completeUpload(kind: kind, name: displayFileName, status: 422, message: error.localizedDescription)
            }
        }
    }

    private func completeUpload(kind: LocalWiFiTransferKind, name: String, status: Int, message: String) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            let ok = status == 200
            self.onEvent(.init(kind: kind, fileName: name, message: message, succeeded: ok))
            self.sendJSON(status: status, payload: ok
                ? ["ok": true, "fileName": name, "message": message]
                : ["ok": false, "error": message])
        }
    }

    private func uploadKind(for path: String) -> LocalWiFiTransferKind? {
        switch path {
        case "/api/upload/book": return .book
        case "/api/upload/font": return .font
        default: return nil
        }
    }

    private func parseHead(_ data: Data) -> RequestHead? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget
        var queryItems: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if configuration.reading != nil, headers[key] != nil { return nil }
            headers[key] = val
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        return RequestHead(method: method, path: path, queryItems: queryItems, headers: headers, contentLength: contentLength)
    }

    private func sendJSON(status: Int, payload: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{\"ok\":false}".utf8)
        let text: String
        switch status {
        case 200: text = "OK"
        case 400: text = "Bad Request"
        case 403: text = "Forbidden"
        case 404: text = "Not Found"
        case 413: text = "Payload Too Large"
        case 422: text = "Unprocessable Entity"
        case 431: text = "Request Header Fields Too Large"
        default: text = "Internal Server Error"
        }
        sendRaw(status: status, statusText: text, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendRaw(status: Int, statusText: String, contentType: String, body: Data) {
        finished = true
        let header =
            "HTTP/1.1 \(status) \(statusText)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            (configuration.reading != nil ? LANHTTP.securityHeaders : "") +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.cleanupAndClose()
        })
    }

    private func cleanupAndClose() {
        guard !closed else { return }
        closed = true
        finished = true
        idleTimer.cancel()
        try? bodyFileHandle?.close()
        bodyFileHandle = nil
        if let requestTask {
            // The import owns its files until it has finished reading or copying them.
            requestTask.cancel()
        } else {
            try? FileManager.default.removeItem(at: stagingRoot)
        }
        connection.cancel()
        onClose()
    }
}

// MARK: - Self-Contained Responsive Upload Web Page (Zero External Dependencies)

private enum LocalWiFiTransferWebPage {
    static func html(sessionPath: String, initialTab: LocalWiFiTransferKind, allowBook: Bool, allowFont: Bool) -> String {
        let defaultKind = (initialTab == .font && allowFont) ? "font" : (allowBook ? "book" : "font")
        return """
        <!doctype html>
        <html lang="zh-Hans">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>红笺墨语 · WiFi 传输</title>
        <style>
        :root{color-scheme:light dark;--bg:#f6f5f0;--card:#fff;--ink:#1f2328;--sub:#656d76;--accent:#b84b39;--border:rgba(0,0,0,.1);--ok:#1a7f37;--err:#cf222e}
        @media(prefers-color-scheme:dark){:root{--bg:#141517;--card:#1e2024;--ink:#eef1f4;--sub:#9aa4b2;--accent:#df6c58;--border:rgba(255,255,255,.12)}}
        *{box-sizing:border-box}body{margin:0;font-family:-apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif;background:var(--bg);color:var(--ink);padding:24px 16px}
        .wrap{max-width:640px;margin:0 auto}.card{background:var(--card);border:1px solid var(--border);border-radius:16px;padding:24px;box-shadow:0 6px 24px rgba(0,0,0,.05)}
        h1{margin:0 0 6px;font-size:22px}.sub{margin:0 0 18px;color:var(--sub);font-size:14px}
        .tabs{display:flex;gap:8px;margin-bottom:18px}.tab{flex:1;padding:10px 12px;border-radius:10px;border:1px solid var(--border);background:transparent;color:var(--ink);font-size:15px;font-weight:600;cursor:pointer}
        .tab.active{background:var(--accent);color:#fff;border-color:var(--accent)}
        .drop{border:2px dashed var(--border);border-radius:14px;padding:36px 20px;text-align:center;cursor:pointer;transition:.15s}
        .drop.over{border-color:var(--accent);background:rgba(184,75,57,.06)}
        .btn{display:inline-block;margin-top:12px;padding:10px 18px;border-radius:10px;background:var(--accent);color:#fff;font-weight:600;font-size:14px}
        .list{margin-top:18px;display:flex;flex-direction:column;gap:10px}
        .row{padding:12px 14px;border-radius:10px;border:1px solid var(--border);font-size:14px}
        .row-top{display:flex;justify-content:space-between;gap:12px;align-items:center}
        .name{font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .bar{height:5px;border-radius:999px;background:var(--border);margin-top:8px;overflow:hidden}
        .fill{height:100%;width:0;background:var(--accent);transition:width .1s}
        .ok{color:var(--ok)}.err{color:var(--err)}.muted{color:var(--sub);font-size:12px;margin-top:4px}
        </style>
        </head>
        <body>
        <div class="wrap"><div class="card">
        <h1>红笺墨语 · 局域网传输</h1>
        <p class="sub">保持手机停留在本页面，拖拽或选择文件即可直接导入。</p>
        <div class="tabs">
        \(allowBook ? "<button class=\"tab\" id=\"tab-book\" onclick=\"setKind('book')\">传书籍 (EPUB / PDF / TXT)</button>" : "")
        \(allowFont ? "<button class=\"tab\" id=\"tab-font\" onclick=\"setKind('font')\">传字体 (TTF / OTF / TTC)</button>" : "")
        </div>
        <div class="drop" id="drop" onclick="document.getElementById('picker').click()">
        <div id="hint" style="font-size:15px;font-weight:600">拖拽文件到这里，或点击选择</div>
        <div id="formats" class="muted"></div>
        <div class="btn">选择文件</div>
        <input id="picker" type="file" multiple style="display:none">
        </div>
        <div class="list" id="list"></div>
        </div></div>
        <script>
        let kind = '\(defaultKind)';
        const acceptMap = { book: '.epub,.pdf,.txt', font: '.ttf,.otf,.ttc' };
        const formatText = { book: '支持 EPUB、PDF、TXT（单本最高 1 GB）', font: '支持 TTF、OTF、TTC 自定义字体（最高 300 MB）' };
        function setKind(k) {
          kind = k;
          document.querySelectorAll('.tab').forEach(b => b.classList.remove('active'));
          const active = document.getElementById('tab-' + k);
          if (active) active.classList.add('active');
          document.getElementById('picker').accept = acceptMap[k];
          document.getElementById('formats').textContent = formatText[k];
        }
        setKind(kind);
        const drop = document.getElementById('drop');
        const picker = document.getElementById('picker');
        const list = document.getElementById('list');
        ['dragenter','dragover'].forEach(e => drop.addEventListener(e, ev => { ev.preventDefault(); drop.classList.add('over'); }));
        ['dragleave','drop'].forEach(e => drop.addEventListener(e, ev => { ev.preventDefault(); drop.classList.remove('over'); }));
        drop.addEventListener('drop', ev => { if (ev.dataTransfer && ev.dataTransfer.files) enqueue(ev.dataTransfer.files); });
        picker.addEventListener('change', () => { if (picker.files) enqueue(picker.files); picker.value = ''; });
        const queue = [];
        let uploading = false;
        function enqueue(files) {
          Array.from(files).forEach(file => {
            const row = document.createElement('div');
            row.className = 'row';
            row.innerHTML = '<div class="row-top"><span class="name"></span><span class="status muted">等待上传</span></div><div class="bar"><div class="fill"></div></div><div class="muted detail"></div>';
            row.querySelector('.name').textContent = file.name;
            list.prepend(row);
            queue.push({ file, kind, row });
          });
          pump();
        }
        function pump() {
          if (uploading || queue.length === 0) return;
          uploading = true;
          const item = queue.shift();
          const status = item.row.querySelector('.status');
          const fill = item.row.querySelector('.fill');
          const detail = item.row.querySelector('.detail');
          status.textContent = '上传中…';
          const xhr = new XMLHttpRequest();
          xhr.open('POST', '\(sessionPath)/api/upload/' + item.kind, true);
          xhr.setRequestHeader('X-File-Name', encodeURIComponent(item.file.name));
          xhr.upload.onprogress = ev => {
            if (ev.lengthComputable) {
              const pct = Math.round(ev.loaded / ev.total * 100);
              fill.style.width = pct + '%';
              status.textContent = pct < 100 ? (pct + '%') : '正在导入…';
            }
          };
          xhr.onload = () => {
            fill.style.width = '100%';
            let body = {};
            try { body = JSON.parse(xhr.responseText || '{}'); } catch (_) {}
            if (xhr.status >= 200 && xhr.status < 300 && body.ok) {
              status.textContent = '已完成';
              status.className = 'status ok';
              detail.textContent = body.message || '导入成功';
            } else {
              status.textContent = '失败';
              status.className = 'status err';
              detail.textContent = body.error || ('HTTP ' + xhr.status);
            }
            uploading = false;
            pump();
          };
          xhr.onerror = () => {
            status.textContent = '网络中断';
            status.className = 'status err';
            detail.textContent = '请确认设备处于同一 Wi-Fi 且未锁屏。';
            uploading = false;
            pump();
          };
          xhr.send(item.file);
        }
        </script>
        </body>
        </html>
        """
    }
}
