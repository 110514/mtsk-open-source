import Foundation
import Security
import Combine
#if canImport(UIKit)
import UIKit
#endif

struct LANVisitedDevice: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    var lastSeen: Date
    var saves: Int
}

struct LANShareShelf: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let count: Int
}

struct LANCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let author: String
    let format: String
    let kind: String
    let chapterTitle: String
    let progress: Double
    let supported: Bool
    let shelf: String
}

/// Owns the short-lived grant, public book identifiers and the bridge to existing storage.
@MainActor
final class LANReadingService: ObservableObject {
    @Published private(set) var serverState: LocalWiFiTransferServer.State = .stopped
    @Published private(set) var candidates: [LANCandidate] = []
    @Published private(set) var visits: [LANVisitedDevice] = []
    @Published private(set) var shareShelves: [LANShareShelf] = []
    @Published private(set) var selectedShelfIDs: Set<String> = []
    @Published private(set) var lastSaved: Date?
    @Published private(set) var loading = false
    @Published var errorMessage: String?
    @Published private(set) var isSharing = false
    @Published private(set) var activeURL: String?
    @Published private(set) var serviceNotice: String?
    @Published private(set) var addresses: [String] = []
    @Published private(set) var customHost: String?
    @Published private(set) var customPort: UInt16?

    private let library: LocalBookLibrary
    private let makeOnlineReading: @MainActor () -> LANOnlineReading?
    private let premiumGate: PremiumGate?
    private var online: LANOnlineReading?

    private enum Registration {
        case local(nativeID: String, format: String, publication: LANPublication)
        case online(summary: LANOnlineReading.Summary)
    }
    private var registrations: [String: Registration] = [:]
    private var onlineOpened: [String: LANOnlineReading.Opened] = [:]
    private var summariesByNativeID: [String: LANOnlineReading.Summary] = [:]
    private var server: LocalWiFiTransferServer?
    private var serverID = UUID()
    private let writeGate = LANWriteGate()
    private static let saltKey = "mtsk.lanReading.salt.v1"
    private static let shelfKey = "mtsk.lanReading.shelves.v1"
    private var savedShelfChoices: [String]?
    private static let hostKey = "mtsk.lanReading.host.v1"
    private static let portKey = "mtsk.lanReading.port.v1"
    private static let lastHostKey = "mtsk.lanReading.lastHost.v1"
    static let defaultPort: UInt16 = 9876
    private var stableSalt: String {
        if let saved = UserDefaults.standard.string(forKey: Self.saltKey), !saved.isEmpty { return saved }
        let salt = Self.randomToken()
        UserDefaults.standard.set(salt, forKey: Self.saltKey)
        return salt
    }
    private var permit: LANReadPermit?
    #if canImport(UIKit)
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var lifecycleObservers: [NSObjectProtocol] = []
    #endif

    init(
        library: LocalBookLibrary,
        makeOnlineReading: @escaping @MainActor () -> LANOnlineReading?,
        premiumGate: PremiumGate? = nil
    ) {
        self.library = library
        self.makeOnlineReading = makeOnlineReading
        self.premiumGate = premiumGate
        customHost = UserDefaults.standard.string(forKey: Self.hostKey)
        if let saved = UserDefaults.standard.object(forKey: Self.portKey) as? Int {
            customPort = UInt16(exactly: saved)
        }
        savedShelfChoices = UserDefaults.standard.stringArray(forKey: Self.shelfKey)
        #if canImport(UIKit)
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.enterBackground() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.enterForeground() }
            }
        ]
        #endif
    }

    private var preferredAutoHost: String? {
        if let saved = UserDefaults.standard.string(forKey: Self.lastHostKey), addresses.contains(saved) { return saved }
        return addresses.first
    }
    var preferredHost: String { customHost ?? preferredAutoHost ?? "" }
    var preferredPort: UInt16 { customPort ?? Self.defaultPort }
    var supportedCount: Int { candidates.filter(\.supported).count }
    var sharedCount: Int { registrations.count }

    /// Load the whole shelf and validate saved connection settings.
    func prepare() async {
        if online == nil { online = makeOnlineReading() }
        loading = true
        defer { loading = false }
        addresses = LocalWiFiTransferServer.localWiFiIPv4Addresses()
        if let saved = customHost, !addresses.contains(saved) {
            customHost = nil
            UserDefaults.standard.removeObject(forKey: Self.hostKey)
        }
        await library.load()
        let rawGroups = UserDefaults.standard.string(forKey: BookshelfCustomGroups.storageKey) ?? ""
        let groups = BookshelfCustomGroups.decode(rawGroups)
        let validGroupIDs = Set(groups.map(\.id))
        let locals = (try? await library.currentSnapshot()) ?? []
        var result: [LANCandidate] = []
        for book in locals where book.pendingArchiveRestore != true {
            let chapterTitle = book.chapters.indices.contains(book.chapterIndex) ? book.chapters[book.chapterIndex].title : ""
            result.append(LANCandidate(id: "local:" + book.id, title: book.title, author: book.author,
                format: book.format.rawValue, kind: "local", chapterTitle: chapterTitle,
                progress: book.wholeBookProgress(chapterCount: book.chapters.count, chapterProgression: book.progression),
                supported: selectionSupport(for: book), shelf: shelfID(for: book.groupID, validIDs: validGroupIDs)))
        }
        if let online {
            let onlineSummaries = await online.summaries()
            summariesByNativeID = Dictionary(uniqueKeysWithValues: onlineSummaries.map { ($0.bookID, $0) })
            for item in onlineSummaries {
                result.append(LANCandidate(id: "online:" + item.bookID, title: item.title, author: item.author,
                    format: "online", kind: "online", chapterTitle: item.chapterTitle,
                    progress: min(max(item.progression, 0), 1), supported: true, shelf: shelfID(for: item.groupID, validIDs: validGroupIDs)))
            }
        }
        candidates = result.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
        shareShelves = [LANShareShelf(id: "primary", name: "默认书架", count: candidates.filter { $0.supported && $0.shelf == "primary" }.count)]
            + groups.map { group in LANShareShelf(id: "custom:" + group.id, name: group.name, count: candidates.filter { $0.supported && $0.shelf == "custom:" + group.id }.count) }
        let validShelves = Set(shareShelves.map(\.id))
        if let saved = savedShelfChoices {
            let restored = Set(saved).intersection(validShelves)
            selectedShelfIDs = restored.isEmpty ? (validShelves.contains("primary") ? ["primary"] : validShelves) : restored
        } else {
            selectedShelfIDs = validShelves
        }
    }

    private func selectionSupport(for book: LocalBook) -> Bool {
        if book.format == .txt { return !book.chapters.isEmpty }
        guard book.format == .epub, !book.chapters.isEmpty else { return false }
        let root = library.rootURL.appendingPathComponent(book.id).appendingPathComponent("contents")
        let layout = (try? EPUBPublicationParser.spineLayout(in: root)) ?? .unknown
        let original = (UserDefaults.standard.object(forKey: book.originalEPUBPreferenceKey) as? Bool) ?? layout.isEntirelyFixed
        return !original && !layout.containsFixedPage && !LocalComicPages.isComic(book, root: root)
    }

    var running: Bool {
        if case .running = serverState { return true }
        return false
    }

    private func rebuildRegistrations() -> Bool {
        registrations.removeAll(); onlineOpened.removeAll()
        let chosen = candidates.filter { $0.supported && selectedShelfIDs.contains($0.shelf) }
        let salt = stableSalt
        for candidate in chosen {
            let token = LANReadingContent.urlSafe(LANReadingContent.digest(salt + "|" + candidate.id))
            let publicID = "b" + String(token.prefix(22))
            if candidate.kind == "local" {
                let nativeID = String(candidate.id.dropFirst("local:".count))
                guard let book = library.books.first(where: { $0.id == nativeID && $0.pendingArchiveRestore != true }) else { continue }
                let publication = LANPublication(book: book, root: library.rootURL)
                registrations[String(publicID)] = .local(nativeID: nativeID, format: candidate.format, publication: publication)
            } else {
                let nativeID = String(candidate.id.dropFirst("online:".count))
                if let summary = summariesByNativeID[nativeID] { registrations[String(publicID)] = .online(summary: summary) }
            }
        }
        return !registrations.isEmpty
    }

    func setShelf(_ id: String, enabled: Bool) -> String? {
        guard shareShelves.contains(where: { $0.id == id }) else { return nil }
        var next = selectedShelfIDs
        if enabled { next.insert(id) } else {
            if next.count <= 1, next.contains(id) { return "至少保留一个要共享的书架。" }
            next.remove(id)
        }
        guard next != selectedShelfIDs else { return nil }
        selectedShelfIDs = next
        savedShelfChoices = next.sorted()
        UserDefaults.standard.set(savedShelfChoices, forKey: Self.shelfKey)
        if isSharing {
            _ = rebuildRegistrations()
            visits.removeAll()
        }
        return nil
    }

    private var activeGate: PremiumGate? { premiumGate ?? PremiumGate.current }

    var isEntitlementAllowed: Bool {
        activeGate?.allows(.lanReading) ?? true
    }

    func setSharingEnabled(_ enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    func start() {
        guard !isSharing else { return }
        if let gate = activeGate, !gate.allows(.lanReading) {
            errorMessage = PremiumRequiredError(feature: .lanReading).errorDescription
            return
        }
        if server != nil { stop() }
        errorMessage = nil
        addresses = LocalWiFiTransferServer.localWiFiIPv4Addresses()
        if let saved = customHost, !addresses.contains(saved) { customHost = nil }
        guard rebuildRegistrations() else {
            errorMessage = selectedShelfIDs.isEmpty ? "请至少勾选一个要共享的书架。" : "所选书架中暂没有支持网页阅读的书籍。"
            return
        }
        permit?.revoke()
        permit = LANReadPermit()
        visits.removeAll()
        let handler = LANHTTP { [weak self] request in
            guard let self else { return LANHTTP.Response.problem(503, "服务已结束。") }
            return await self.respond(to: request)
        }
        let strictPort = customPort != nil
        let requestedPort = customPort ?? Self.defaultPort
        let automaticHost = customHost == nil ? preferredAutoHost : nil
        let requestedHost = customHost ?? automaticHost
        let config = LocalWiFiTransferServer.Configuration(initialTab: .book, preferredPort: requestedPort,
            allowBookUpload: false, allowFontUpload: false, reading: handler, bindHost: requestedHost,
            allowPortFallback: !strictPort)
        let id = UUID()
        serverID = id
        isSharing = true
        serviceNotice = nil
        activeURL = nil
        let server = LocalWiFiTransferServer(configuration: config, uploadHandler: { _, _, _ in
            throw LANReadingError.unavailable
        }, onStateChange: { [weak self] state in
            Task { @MainActor in
                guard let self, self.serverID == id else { return }
                self.serverState = state
                switch state {
                case .running(let port, let url):
                    self.isSharing = true
                    self.activeURL = url
                    self.errorMessage = nil
                    if let automaticHost, !automaticHost.isEmpty {
                        UserDefaults.standard.set(automaticHost, forKey: Self.lastHostKey)
                    }
                    if !strictPort, port != Self.defaultPort {
                        self.serviceNotice = "默认端口 \(Self.defaultPort) 已被占用，已自动改用端口 \(port)。"
                    } else {
                        self.serviceNotice = nil
                    }
                case .failed(let message):
                    self.isSharing = false
                    self.activeURL = nil
                    self.errorMessage = message
                case .starting:
                    self.isSharing = true
                case .stopped:
                    self.activeURL = nil
                }
            }
        })
        self.server = server
        server.start()
    }

    /// Validate and persist a user-selected interface address and port, then restart if sharing.
    func applyConnection(host: String, portText: String) -> String? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHost.isEmpty, !addresses.contains(trimmedHost) {
            return "该地址不是本机当前的局域网地址。可用地址：\(addresses.joined(separator: "、"))"
        }
        let port: UInt16?
        if trimmedPort.isEmpty {
            port = nil
        } else if let value = Int(trimmedPort), (1024...65535).contains(value), let parsed = UInt16(exactly: value) {
            port = parsed
        } else {
            return "端口需为 1024–65535 之间的整数。"
        }
        customHost = trimmedHost.isEmpty ? nil : trimmedHost
        customPort = port
        persistConnection()
        errorMessage = nil
        if isSharing { stop(); start() }
        return nil
    }

    private func persistConnection() {
        if let customHost { UserDefaults.standard.set(customHost, forKey: Self.hostKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.hostKey) }
        if let customPort { UserDefaults.standard.set(Int(customPort), forKey: Self.portKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.portKey) }
    }

    func resetConnection() {
        customHost = nil
        customPort = nil
        persistConnection()
        errorMessage = nil
        if isSharing { stop(); start() }
    }

    func enterBackground() {
        #if canImport(UIKit)
        guard isSharing, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "mtsk.lan.reading") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
        #endif
    }

    func enterForeground() { endBackgroundTask() }

    private func endBackgroundTask() {
        #if canImport(UIKit)
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
        #endif
    }

    func stop() {
        endBackgroundTask()
        permit?.revoke(); permit = nil
        serverID = UUID()
        server?.stop(); server = nil
        registrations.removeAll(); onlineOpened.removeAll()
        serverState = .stopped
        isSharing = false
        activeURL = nil
        serviceNotice = nil
        errorMessage = nil
    }

    private var activePermit: LANReadPermit? {
        guard isSharing, let permit, permit.active else { return nil }
        return permit
    }

    private func respond(to request: LANHTTP.Request) async -> LANHTTP.Response {
        switch request.route {
        case "/": return LANWebPage.html()
        case "/reader.css": return LANWebPage.page.mime("text/css")
        case "/reader.js": return LANWebPage.script.mime("text/javascript")
        default: break
        }
        guard running, let active = activePermit else { return .problem(503, "手机上已停止共享。") }
        if let gate = activeGate, !gate.allows(.lanReading) {
            stop()
            return .problem(403, "局域网阅读需要 Pro 终身版。")
        }
        if request.route.hasPrefix("/api/v1/cover/") {
            let publicID = String(request.route.dropFirst("/api/v1/cover/".count))
            if let image = await coverPayload(for: publicID) { return .init(image.0, mime: image.1) }
            return .problem(404, "没有可用的封面。")
        }
        let clientName = Self.clientLabel(request.userAgent)
        do {
            let json = try decode(request.body)
            switch request.route {
            case "/api/v1/session":
                recordVisit(clientName)
                return .init(["device": clientName, "writable": true,
                              "shelves": shelves(), "books": try await books()])
            case "/api/v1/catalog":
                recordVisit(clientName)
                return try await catalog(json)
            case "/api/v1/chapter":
                recordVisit(clientName)
                return try await chapter(json)
            case "/api/v1/progress":
                let reply = try await saveProgress(json, permit: active)
                if reply.status == 200 { recordVisit(clientName, saved: true) } else { recordVisit(clientName) }
                return reply
            default: return .problem(404, "页面不存在。")
            }
        } catch LANReadingError.conflict {
            return .problem(409, "手机上的位置或正文已变化。", code: "conflict")
        } catch LANReadingError.uncached {
            return .problem(409, "这一章尚未缓存在手机中，请开启联网取章或先在手机上加载。", code: "uncached")
        } catch LANReadingError.expired {
            return .problem(401, "连接已失效。")
        } catch LANReadingError.missing {
            return .problem(404, "这本书已不在手机书架上。", code: "missing")
        } catch LANReadingError.unavailable {
            return .problem(422, "这本书或章节暂不支持网页阅读。", code: "unsupported")
        } catch LANReadingError.invalid {
            return .problem(422, "坐标无效，请重新打开这一章。")
        } catch DecodingError.keyNotFound(let key, _) {
            return .problem(400, "缺少字段：\(key.stringValue)。")
        } catch DecodingError.typeMismatch {
            return .problem(400, "请求内容格式不正确。")
        } catch is CancellationError {
            return .problem(504, "操作已取消。")
        } catch {
            return .problem(500, "操作没有完成，请稍后重试。")
        }
    }

    private func recordVisit(_ name: String, saved: Bool = false) {
        let now = Date()
        if let index = visits.firstIndex(where: { $0.name == name }) {
            visits[index].lastSeen = now
            if saved { visits[index].saves += 1 }
            visits = visits.sorted { $0.lastSeen > $1.lastSeen }
        } else {
            visits.insert(LANVisitedDevice(name: name, lastSeen: now, saves: saved ? 1 : 0), at: 0)
            if visits.count > 12 { visits.removeLast(visits.count - 12) }
        }
    }

    private static func clientLabel(_ userAgent: String) -> String {
        let ua = userAgent
        let browser: String
        if ua.contains("Edg/") { browser = "Edge" }
        else if ua.contains("Firefox/") { browser = "Firefox" }
        else if ua.contains("Chrome/") { browser = "Chrome" }
        else if ua.contains("Safari/") { browser = "Safari" }
        else { browser = "浏览器" }
        let system: String
        if ua.contains("iPhone") { system = "iPhone" }
        else if ua.contains("iPad") { system = "iPad" }
        else if ua.contains("Android") { system = "Android" }
        else if ua.contains("Windows") { system = "Windows" }
        else if ua.contains("Macintosh") { system = "Mac" }
        else if ua.contains("Linux") { system = "Linux" }
        else { system = "局域网设备" }
        return system + " · " + browser
    }

    private func decode(_ data: Data) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingError.typeMismatch([String: Any].self, .init(codingPath: [], debugDescription: "JSON"))
        }
        return json
    }

    private func shelves() -> [[String: Any]] {
        var result: [[String: Any]] = []
        if selectedShelfIDs.contains("primary") { result.append(["id": "primary", "name": "默认书架"]) }
        let raw = UserDefaults.standard.string(forKey: BookshelfCustomGroups.storageKey) ?? ""
        let groups = BookshelfCustomGroups.decode(raw)
        result.append(contentsOf: groups.filter { selectedShelfIDs.contains("custom:" + $0.id) }.map { ["id": "custom:" + $0.id, "name": $0.name] })
        return result
    }

    private func shelfID(for groupID: String?, validIDs: Set<String>) -> String {
        BookshelfCustomGroups.resolvedGroupID(groupID, validGroupIDs: validIDs).map { "custom:" + $0 } ?? "primary"
    }

    private func localBook(for nativeID: String) async throws -> LocalBook? {
        let books = try await library.currentSnapshot()
        return books.first { $0.id == nativeID && $0.pendingArchiveRestore != true }
    }

    private func localRevision(_ book: LocalBook) -> String {
        LANReadingContent.digest("\(book.id)|\(book.lastReadAt?.timeIntervalSince1970 ?? 0)|\(book.chapterIndex)|\(book.textOffset ?? -1)")
    }

    private func coverPayload(for publicID: String) async -> (Data, String)? {
        guard let reg = registrations[publicID], case .local(let nativeID, _, _) = reg else { return nil }
        let books = (try? await library.currentSnapshot()) ?? []
        guard let book = books.first(where: { $0.id == nativeID && $0.pendingArchiveRestore != true }),
              let path = book.effectiveCoverPath,
              let url = try? LocalBookFiles.resource(path, in: library.rootURL.appendingPathComponent(book.id, isDirectory: true)),
              let data = try? Data(contentsOf: url), data.count > 0, data.count <= 8 * 1024 * 1024 else { return nil }
        let mime: String
        switch url.pathExtension.lowercased() {
        case "png": mime = "image/png"
        case "jpg", "jpeg": mime = "image/jpeg"
        case "webp": mime = "image/webp"
        case "gif": mime = "image/gif"
        default: return nil
        }
        return (data, mime)
    }

    private func books() async throws -> [[String: Any]] {
        let localBooks = try await library.currentSnapshot()
        let freshOnline = await online?.summaries() ?? []
        let rawGroups = UserDefaults.standard.string(forKey: BookshelfCustomGroups.storageKey) ?? ""
        let validGroupIDs = Set(BookshelfCustomGroups.decode(rawGroups).map(\.id))
        var result: [[String: Any]] = []
        for (publicID, reg) in registrations {
            switch reg {
            case .local(let nativeID, _, _):
                guard let book = localBooks.first(where: { $0.id == nativeID && $0.pendingArchiveRestore != true }) else { continue }
                let progress = book.wholeBookProgress(chapterCount: book.chapters.count, chapterProgression: book.progression)
                let shelf = shelfID(for: book.groupID, validIDs: validGroupIDs)
                guard selectedShelfIDs.contains(shelf) else { continue }
                result.append(["id": publicID, "title": book.title, "author": book.author, "format": book.format.rawValue,
                               "kind": "local", "progress": progress, "shelf": shelf,
                               "totalChapters": book.chapters.count, "latestChapterTitle": book.chapters.last?.title ?? "",
                               "chapterTitle": book.chapters.indices.contains(book.chapterIndex) ? book.chapters[book.chapterIndex].title : ""])
            case .online(let summary):
                let s = freshOnline.first(where: { $0.bookID == summary.bookID }) ?? summary
                let shelf = shelfID(for: s.groupID, validIDs: validGroupIDs)
                guard selectedShelfIDs.contains(shelf) else { continue }
                result.append(["id": publicID, "title": s.title, "author": s.author, "format": "online",
                               "kind": "online", "progress": min(max(s.progression, 0), 1), "chapterTitle": s.chapterTitle,
                               "shelf": shelf, "totalChapters": s.totalChapters, "latestChapterTitle": s.latestChapterTitle])
            }
        }
        return result.sorted { (($0["title"] as? String) ?? "").localizedCompare(($1["title"] as? String) ?? "") == .orderedAscending }
    }

    private func catalog(_ json: [String: Any]) async throws -> LANHTTP.Response {
        guard let id = json["bookId"] as? String, let reg = registrations[id] else { return .problem(404, "这本书不在当前共享列表中。") }
        switch reg {
        case .local(let nativeID, let format, let publication):
            guard let book = try await localBook(for: nativeID) else { throw LANReadingError.missing }
            let count = book.chapters.count
            let index = min(max(book.chapterIndex, 0), max(count - 1, 0))
            var display = 0
            if book.chapters.indices.contains(index), let content = try? await publication.content(at: index) {
                display = (try? content.displayOffset(forNativeOffset: book.textOffset ?? 0)) ?? 0
            }
            return .init(["id": id, "kind": "local", "format": format, "title": book.title, "author": book.author,
                          "chapters": book.chapters.map(\.title),
                          "resume": ["index": index, "fraction": book.progression, "offset": display],
                          "progressRevision": try await progressRevision(reg),
                          "writable": true, "network": false])
        case .online(let summary):
            guard let online else { throw LANReadingError.missing }
            return try await onlineCatalog(id: id, summary: summary, reg: reg, online: online)
        }
    }

    private func onlineCatalog(id: String, summary: LANOnlineReading.Summary, reg: Registration, online: LANOnlineReading) async throws -> LANHTTP.Response {
        let opened = try await openOnline(id: id, summary: summary, online: online)
        let count = opened.chapters.count
        let index = min(max(opened.progress.locator?.chapterIndex ?? 0, 0), max(count - 1, 0))
        return .init(["id": id, "kind": "online", "format": "online", "title": summary.title, "author": summary.author,
                      "chapters": opened.chapters.map(\.title),
                      "resume": ["index": index, "fraction": opened.progress.locator?.progressPercent ?? opened.progress.offset,
                                 "offset": opened.progress.locator?.textOffset ?? 0],
                      "progressRevision": try await progressRevision(reg),
                      "writable": true, "network": true])
    }

    private func openOnline(id: String, summary: LANOnlineReading.Summary, online: LANOnlineReading) async throws -> LANOnlineReading.Opened {
        if let opened = onlineOpened[id] { return opened }
        let opened = try await online.open(summary, allowNetwork: true)
        onlineOpened[id] = opened
        return opened
    }

    private func chapter(_ json: [String: Any]) async throws -> LANHTTP.Response {
        guard let id = json["bookId"] as? String, let reg = registrations[id], let index = json["index"] as? Int else {
            return .problem(400, "缺少书籍或章节。")
        }
        let content: LANReadingContent
        let title: String
        let total: Int
        switch reg {
        case .local(let nativeID, _, let publication):
            guard let book = try await localBook(for: nativeID), book.chapters.indices.contains(index) else { throw LANReadingError.missing }
            content = try await publication.content(at: index)
            title = book.chapters[index].title
            total = book.chapters.count
        case .online(let summary):
            guard let online else { throw LANReadingError.missing }
            let opened = try await openOnline(id: id, summary: summary, online: online)
            guard opened.chapters.indices.contains(index) else { throw LANReadingError.missing }
            content = try await online.content(for: opened, index: index, allowNetwork: true)
            title = opened.chapters[index].title
            total = opened.chapters.count
        }
        let display = min(max(json["position"] as? Int ?? 0, 0), content.text.utf16.count)
        return .init(["bookId": id, "index": index, "title": title, "text": content.text, "position": display,
                      "revision": content.revision, "total": total, "writable": true,
                      "progressRevision": try await progressRevision(reg)])
    }

    private func progressRevision(_ reg: Registration) async throws -> String {
        switch reg {
        case .local(let nativeID, _, _):
            guard let book = try await localBook(for: nativeID) else { throw LANReadingError.missing }
            return localRevision(book)
        case .online(let summary):
            guard let online else { throw LANReadingError.missing }
            return try await online.currentRevision(bookID: summary.bookID)
        }
    }

    private func saveProgress(_ json: [String: Any], permit: LANReadPermit) async throws -> LANHTTP.Response {
        guard let id = json["bookId"] as? String, let reg = registrations[id],
              let index = json["index"] as? Int, let offset = json["offset"] as? Int,
              let contentRevision = json["contentRevision"] as? String,
              let baseRevision = json["baseRevision"] as? String else { return .problem(400, "缺少进度位置。") }
        try Task.checkCancellation()
        let result: LANProgressResult
        switch reg {
        case .local(let nativeID, _, let publication):
            result = try await writeLocal(nativeID: nativeID, publication: publication, index: index, offset: offset,
                contentRevision: contentRevision, baseRevision: baseRevision, permit: permit)
        case .online(_):
            guard let online else { throw LANReadingError.missing }
            result = try await writeGate.run { [weak self] in
                guard let self, let opened = self.onlineOpened[id] else { throw LANReadingError.expired }
                let content = try await online.content(for: opened, index: index, allowNetwork: false)
                guard content.revision == contentRevision else { throw LANReadingError.conflict }
                guard permit.active else { throw LANReadingError.expired }
                let nativeOffset = try content.nativeOffset(forDisplayOffset: offset)
                let saved = try await online.save(opened: opened, index: index, nativeOffset: nativeOffset,
                    chapterProgress: content.progressFraction(forDisplayOffset: offset), expectedRevision: baseRevision)
                return LANProgressResult(revision: saved.revision, updatedAt: saved.updatedAt)
            }
        }
        lastSaved = Date()
        return .init(["ok": true, "revision": result.revision, "updatedAt": result.updatedAt.timeIntervalSince1970])
    }

    private func writeLocal(nativeID: String, publication: LANPublication, index: Int, offset: Int,
                            contentRevision: String, baseRevision: String, permit: LANReadPermit) async throws -> LANProgressResult {
        guard let book = try await localBook(for: nativeID), book.chapters.indices.contains(index) else { throw LANReadingError.missing }
        let content = try await publication.content(at: index)
        guard content.revision == contentRevision else { throw LANReadingError.conflict }
        let base = localRevision(book)
        guard base == baseRevision else { throw LANReadingError.conflict }
        let nativeOffset = try content.nativeOffset(forDisplayOffset: offset)
        let updated = try await library.saveSharedProgress(expected: book, chapter: index, progression: content.progressFraction(forDisplayOffset: offset),
            resourcePath: book.chapters[index].path, textOffset: nativeOffset, permit: permit)
        let revision = localRevision(updated)
        return LANProgressResult(revision: revision, updatedAt: updated.lastReadAt ?? Date())
    }

    static func randomToken(_ count: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return LANReadingContent.urlSafe(Data(bytes).base64EncodedString())
    }
}

private struct LANProgressResult: Sendable {
    let revision: String
    let updatedAt: Date
}

/// Main-actor FIFO for progress writes. Each queued operation checks the latest version after the previous commit.
@MainActor
private final class LANWriteGate {
    private var tail: Task<Void, Never>?
    func run(_ operation: @escaping @MainActor () async throws -> LANProgressResult) async throws -> LANProgressResult {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return try await operation()
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }
}
