import Foundation
import UniformTypeIdentifiers

enum SourceImportFileTypes {
    /// 香色书源包（与导出侧、Info.plist 的 `xsreader.config.xbs` 是同一个类型标识）。
    static let xbs = SourceExportBuilder.xbsType

    /// 书源管理的文件选择器。Data/text remain available for legacy source formats.
    static var contentTypes: [UTType] {
        [.json, .javaScript, .plainText, .data, xbs]
    }

    /// 书架右上角「导入书籍或书源」：本地书格式 + 书源格式（JSON / Legado 单文件 JS / 香色 XBS）。
    /// 保留 `.data`：微信、QQ、网盘转存来的 `.xbs` 常拿不到声明的类型，只列具体类型会被置灰选不了；
    /// 选中后统一交给 `ExternalFileImportKind` 按扩展名分流，不支持的格式会提示。
    static var bookOrSourceContentTypes: [UTType] {
        var types = LocalBook.importTypes
        for type in contentTypes where !types.contains(type) {
            types.append(type)
        }
        return types
    }
}

/// Classifies external file opens before they enter the source, publication, backup, layout preset or appearance importer.
/// Content validation remains the responsibility of the selected importer.
enum ExternalFileImportKind: Equatable, Sendable {
    case source
    case publication
    case appearance
    /// `.mtsktheme`：App 界面主题包。
    case appTheme
    /// 朗读语音包 JSON（Legado HttpTTS 或 `mtsk-voicepack`）。
    case voicePack
    /// `.mtskconfig`：配置管理导出的功能开关配置文件。
    case configuration
    /// `.mtskbackup` 或包含备份结构的 `.json` 备份文件。
    case backup
    /// `.hjmy-layout.json` 或包含 `format: "hjmy.reader-layout"` 的排版方案 JSON。
    case layoutPreset

    /// Fast extension-only check for main-thread URL intake so large files are not read synchronously on the main thread.
    static func canAcceptFileURL(_ fileURL: URL) -> Bool {
        guard fileURL.isFileURL else { return false }
        if fileURL.lastPathComponent.lowercased().hasSuffix(ReaderLayoutPresetTransferFile.fileExtensionSuffix) {
            return true
        }
        switch fileURL.pathExtension.lowercased() {
        case LocalBackupArchiveFormat.fileExtension, "mtskbackup", ConfigTransferPackage.fileExtension, "json", "js", "xbs",
             "pdf", "epub", "txt", "mobi", "azw3",
             "ttf", "otf", "ttc", "xms",
             ThemePackage.fileExtension,
             VoicePackArchiveInstaller.fileExtension,
             "zip", "tar", "tbz", "tbz2", "tgz", "txz", "bz2", "gz", "xz":
            return true
        default:
            return false
        }
    }

    init?(fileURL: URL) {
        guard fileURL.isFileURL else { return nil }
        if fileURL.lastPathComponent.lowercased().hasSuffix(ReaderLayoutPresetTransferFile.fileExtensionSuffix) {
            self = .layoutPreset
            return
        }
        switch fileURL.pathExtension.lowercased() {
        case LocalBackupArchiveFormat.fileExtension, "mtskbackup":
            self = .backup
        // xbs：香色书源包（官方 App 声明的 `xsreader.config.xbs`，我们导入同一个类型，微信、隔空投送、文件里可直接用本 App 打开）。
        // 单独的排版方案 JSON、备份 JSON、theme.json（AI 生成的界面主题）、语音包 JSON 均按顶层结构和书源区分开。
        case "json":
            if let inspection = ExternalJSONStructureInspector.inspect(at: fileURL) {
                if inspection.looksLikeLayoutPreset {
                    self = .layoutPreset
                } else if inspection.looksLikeBackup {
                    self = .backup
                } else if inspection.mayBeThemeManifest,
                          ThemePackage.looksLikeThemeManifest(at: fileURL) {
                    self = .appTheme
                } else if inspection.mayBeVoicePack,
                          VoicePackImportParser.looksLikeVoicePackJSON(at: fileURL) {
                    self = .voicePack
                } else {
                    self = .source
                }
            } else {
                self = .source
            }
        case "js", "xbs": self = .source
        case "pdf", "epub", "txt", "mobi", "azw3": self = .publication
        case "ttf", "otf", "ttc", "xms": self = .appearance
        case ThemePackage.fileExtension: self = .appTheme
        case VoicePackArchiveInstaller.fileExtension: self = .voicePack
        case ConfigTransferPackage.fileExtension: self = .configuration
        case "zip":
            if VoicePackArchiveInstaller.looksLikeOfflineVoicePackArchive(at: fileURL) {
                self = .voicePack
            } else if LocalBackupArchiveFormat.looksLikeLocalBookArchiveZip(at: fileURL) {
                self = .backup
            } else {
                return nil
            }
        case "tar", "tbz", "tbz2", "tgz", "txz", "bz2", "gz", "xz":
            guard VoicePackArchiveInstaller.looksLikeOfflineVoicePackArchive(at: fileURL) else {
                return nil
            }
            self = .voicePack
        default: return nil
        }
    }
}

/// 外部文件导入队列：集中管理「下一个处理哪个文件、哪些书源要并成一批」以及出队本身。
/// 调用方不再自己 removeFirst，避免同一文件被重复出队（多选两个 xbs 时曾因此在空队列上 removeFirst 闪退）。
struct ExternalFileImportQueue {
    struct Entry: Equatable, Sendable {
        let url: URL
        let didAccess: Bool
    }

    enum Step {
        /// 分类结果为空：不支持的格式。
        case unsupported(Entry)
        /// 单个非书源文件。
        case single(Entry, ExternalFileImportKind)
        /// 队首书源加上紧随其后的其它书源文件（至少 1 个）；非书源文件按原顺序留在队列里。
        case sourceBatch([Entry])

        fileprivate var consumedEntries: [Entry] {
            switch self {
            case .unsupported(let entry), .single(let entry, _):
                return [entry]
            case .sourceBatch(let batch):
                return batch
            }
        }
    }

    private(set) var entries: [Entry]

    init(_ entries: [Entry] = []) {
        self.entries = entries
    }

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }

    func contains(_ url: URL) -> Bool {
        entries.contains { $0.url == url }
    }

    mutating func append(url: URL, didAccess: Bool) {
        entries.append(Entry(url: url, didAccess: didAccess))
    }

    /// 根据队列当前内容规划下一个待处理步骤，每个文件只分类一次。
    /// 纯读取、不改队列：异步分类期间不会占用队列的独占访问，分类期间新追加的文件也不受影响。
    func planNext(
        classify: (Entry) async -> ExternalFileImportKind?
    ) async -> Step? {
        guard let first = entries.first else { return nil }
        guard let kind = await classify(first) else { return .unsupported(first) }
        guard kind == .source else { return .single(first, kind) }

        var batch = [first]
        for queued in entries.dropFirst() {
            if await classify(queued) == .source {
                batch.append(queued)
            }
        }
        return .sourceBatch(batch)
    }

    /// 同步提交 `planNext` 的结果：移除已处理的文件，期间新追加的文件保留在原位置。
    mutating func commit(_ step: Step) {
        let consumed = step.consumedEntries
        entries.removeAll { consumed.contains($0) }
    }
}

/// 外部文件队列与书源导入预览之间的暂停 / 续接规则。
/// 书源预览未确认 / 取消前（已弹出预览、正在解析或写库、外部预览待弹出）不得继续出队，
/// 否则预览期间后入队的文件会被提前 `commit` 出去，随后被 `runImportPreview` 拒绝而丢失。
enum ExternalSourceImportPreviewGate {
    enum DeferredSiteManagerPresentation: Equatable, Sendable {
        case alreadyInSiteManager
        case presentNow
        case deferUntilHomeIdle
    }

    static func isBusy(hasPreview: Bool, isImporting: Bool, isExternalPreviewPending: Bool) -> Bool {
        hasPreview || isImporting || isExternalPreviewPending
    }

    /// 异步解析完成后决定立即跳转书源管理，还是暂存到已有外部导入预览标记等待返回首页/进入书源管理再确认。
    static func presentationAction(
        isAlreadyInSiteManager: Bool,
        isAtHomeIdle: Bool
    ) -> DeferredSiteManagerPresentation {
        if isAlreadyInSiteManager { return .alreadyInSiteManager }
        return isAtHomeIdle ? .presentNow : .deferUntilHomeIdle
    }

    /// 预览成功打开（返回 true）后，本轮队列循环应停止并保留剩余条目，等待确认 / 取消后重新驱动。
    static func shouldPauseQueue(afterPreviewOpened opened: Bool?) -> Bool {
        opened == true
    }

    /// 预览 / 写入状态发布变化、队列仍有待处理项且导入通道空闲时，可以尝试续接队列。
    static func shouldAttemptResume(hasPendingFiles: Bool, hasPreview: Bool, isImporting: Bool) -> Bool {
        hasPendingFiles && !hasPreview && !isImporting
    }

    /// 当前是否可以继续规划下一批出队；书源预览占用导入通道期间只保留队列，不出队、不提交。
    static func canDequeueNext(
        hasPendingFiles: Bool,
        hasPreview: Bool,
        isImporting: Bool,
        isExternalPreviewPending: Bool
    ) -> Bool {
        hasPendingFiles && !isBusy(
            hasPreview: hasPreview,
            isImporting: isImporting,
            isExternalPreviewPending: isExternalPreviewPending
        )
    }

    /// 把续接推迟到 `@Published` willSet 落值后的下一个主线程任务；
    /// 任务进入时由调用方重新读取属性并检查全部门槛（发布回调里的值可能早于属性更新）。
    @MainActor
    static func scheduleResume(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            await Task.yield()
            await operation()
        }
    }
}

/// Bounded, UTF-8-safe streaming top-level JSON structure inspector.
///
/// Scans raw UTF-8 bytes in fixed chunks without allocating nested arrays/objects,
/// avoiding both mid-character UTF-8 truncation bugs and missing trailing keys
/// (such as `"version"` after a large sorted `"sources"` array).
enum ExternalJSONStructureInspector {
    enum RootKind: Equatable, Sendable {
        case object
        case array
        case other
    }

    struct Inspection: Equatable, Sendable {
        let rootKind: RootKind
        let matchedKeys: Set<String>
        let formatValue: String?

        var looksLikeLayoutPreset: Bool {
            rootKind == .object && formatValue == ReaderLayoutPresetTransferFile.formatIdentifier
        }

        var looksLikeBackup: Bool {
            rootKind == .object
                && matchedKeys.contains("version")
                && matchedKeys.contains("exportedAt")
                && !matchedKeys.isDisjoint(with: ExternalJSONStructureInspector.backupPayloadKeys)
        }

        var mayBeThemeManifest: Bool {
            rootKind == .object
                && ExternalJSONStructureInspector.themeManifestRequiredKeys.isSubset(of: matchedKeys)
        }

        var mayBeVoicePack: Bool {
            if rootKind == .array {
                return true
            }
            guard rootKind == .object else { return false }
            let isEnvelope = matchedKeys.contains("format") && matchedKeys.contains("profiles")
            let isLegadoTTS = matchedKeys.contains("name") && matchedKeys.contains("url")
            return isEnvelope || isLegadoTTS
        }
    }

    fileprivate static let backupPayloadKeys: Set<String> = [
        "sources",
        "readingProgress",
        "settings",
        "bookData",
        "category",
        "localBookAnnotations",
        "localBookBookmarks",
        "searchHistory"
    ]

    fileprivate static let themeManifestRequiredKeys: Set<String> = [
        "schemaVersion",
        "id",
        "name",
        "base"
    ]

    fileprivate static let trackedKeys: Set<String> = backupPayloadKeys
        .union(themeManifestRequiredKeys)
        .union(["version", "exportedAt", "format", "profiles", "url"])

    private static let maxTrackedKeyUTF8Length = trackedKeys.map(\.utf8.count).max() ?? 20
    private static let readChunkSize = 64 * 1024

    static func inspect(
        at url: URL,
        maximumBytes: Int = BackupConstants.maxDataBytes
    ) -> Inspection? {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        var coordinatorError: NSError?
        var inspection: Inspection?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            inspection = inspectCoordinatedFile(at: coordinatedURL, maximumBytes: maximumBytes)
        }
        if coordinatorError != nil {
            return nil
        }
        return inspection
    }

    static func inspect(
        data: Data,
        maximumBytes: Int = BackupConstants.maxDataBytes
    ) -> Inspection? {
        guard !data.isEmpty, maximumBytes > 0 else { return nil }
        let bounded = data.prefix(maximumBytes)
        var scanner = StreamingScanner()
        bounded.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            scanner.feed(bytes)
        }
        return scanner.result
    }

    private static func inspectCoordinatedFile(at url: URL, maximumBytes: Int) -> Inspection? {
        guard maximumBytes > 0,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        var scanner = StreamingScanner()
        var totalBytesRead = 0
        var didReadAnyBytes = false

        while totalBytesRead < maximumBytes, !scanner.isFinished {
            let remaining = maximumBytes - totalBytesRead
            guard let chunk = try? handle.read(upToCount: min(readChunkSize, remaining)),
                  !chunk.isEmpty else {
                break
            }
            didReadAnyBytes = true
            totalBytesRead += chunk.count
            chunk.withUnsafeBytes { rawBuffer in
                let bytes = rawBuffer.bindMemory(to: UInt8.self)
                scanner.feed(bytes)
            }
        }

        return didReadAnyBytes ? scanner.result : nil
    }

    private struct StreamingScanner {
        private enum Phase {
            case beforeRoot
            case expectKeyOrEnd
            case readingKey
            case expectColon
            case expectValue
            case readingCapturedStringValue
            case skippingTopLevelString
            case skippingPrimitiveValue
            case skippingNestedContainer
            case expectCommaOrEnd
            case finished
        }

        private static let maxCapturedBytes = 128

        private var phase: Phase = .beforeRoot
        /// 0: initial, 1: saw 0xEF, 2: saw 0xEF 0xBB, 3: BOM handling complete.
        private var bomState: UInt8 = 0

        private var rootKind: RootKind = .other
        private var matchedKeys: Set<String> = []
        private var formatValue: String?

        private var currentKey: String?
        private var shouldCaptureStringValue = false
        private var captureBytes: [UInt8] = []
        private var captureOverflow = false
        private var captureHasEscape = false
        private var escaped = false
        private var nestedDepth = 0
        private var inNestedString = false

        var isFinished: Bool { phase == .finished }

        var result: Inspection {
            Inspection(rootKind: rootKind, matchedKeys: matchedKeys, formatValue: formatValue)
        }

        mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>) {
            for byte in bytes {
                if phase == .finished { return }
                consume(byte)
            }
        }

        private mutating func consume(_ byte: UInt8) {
            if bomState < 3 {
                switch bomState {
                case 0:
                    if byte == 0xEF {
                        bomState = 1
                        return
                    }
                    bomState = 3
                case 1:
                    if byte == 0xBB {
                        bomState = 2
                        return
                    }
                    phase = .finished
                    return
                case 2:
                    if byte == 0xBF {
                        bomState = 3
                        return
                    }
                    phase = .finished
                    return
                default:
                    bomState = 3
                }
            }

            switch phase {
            case .beforeRoot:
                if Self.isWhitespace(byte) { return }
                if byte == 0x7B { // '{'
                    rootKind = .object
                    phase = .expectKeyOrEnd
                } else if byte == 0x5B { // '['
                    rootKind = .array
                    phase = .finished
                } else {
                    rootKind = .other
                    phase = .finished
                }

            case .expectKeyOrEnd:
                if Self.isWhitespace(byte) { return }
                if byte == 0x7D { // '}'
                    phase = .finished
                } else if byte == 0x22 { // '"'
                    captureBytes.removeAll(keepingCapacity: true)
                    captureOverflow = false
                    captureHasEscape = false
                    escaped = false
                    currentKey = nil
                    shouldCaptureStringValue = false
                    phase = .readingKey
                } else {
                    phase = .finished
                }

            case .readingKey:
                if escaped {
                    escaped = false
                    appendCapturedByte(byte)
                } else if byte == 0x5C { // '\\'
                    escaped = true
                    captureHasEscape = true
                    appendCapturedByte(byte)
                } else if byte == 0x22 { // '"'
                    if !captureOverflow,
                       captureHasEscape || captureBytes.count <= ExternalJSONStructureInspector.maxTrackedKeyUTF8Length,
                       let key = Self.decodeCapturedString(bytes: captureBytes, hasEscape: captureHasEscape),
                       ExternalJSONStructureInspector.trackedKeys.contains(key) {
                        matchedKeys.insert(key)
                        currentKey = key
                        shouldCaptureStringValue = (key == "format")
                    }
                    phase = .expectColon
                } else {
                    appendCapturedByte(byte)
                }

            case .expectColon:
                if Self.isWhitespace(byte) { return }
                if byte == 0x3A { // ':'
                    if !shouldCaptureStringValue && result.looksLikeBackup {
                        phase = .finished
                        return
                    }
                    phase = .expectValue
                } else {
                    phase = .finished
                }

            case .expectValue:
                if Self.isWhitespace(byte) { return }
                if byte == 0x22 { // '"'
                    if shouldCaptureStringValue {
                        captureBytes.removeAll(keepingCapacity: true)
                        captureOverflow = false
                        captureHasEscape = false
                        escaped = false
                        phase = .readingCapturedStringValue
                    } else {
                        escaped = false
                        phase = .skippingTopLevelString
                    }
                } else if byte == 0x7B || byte == 0x5B { // '{' or '['
                    nestedDepth = 1
                    inNestedString = false
                    escaped = false
                    phase = .skippingNestedContainer
                } else if byte == 0x7D || byte == 0x2C { // '}' or ','
                    phase = .finished
                } else {
                    phase = .skippingPrimitiveValue
                }

            case .readingCapturedStringValue:
                if escaped {
                    escaped = false
                    appendCapturedByte(byte)
                } else if byte == 0x5C { // '\\'
                    escaped = true
                    captureHasEscape = true
                    appendCapturedByte(byte)
                } else if byte == 0x22 { // '"'
                    if !captureOverflow,
                       currentKey == "format",
                       let value = Self.decodeCapturedString(bytes: captureBytes, hasEscape: captureHasEscape) {
                        formatValue = value
                        if result.looksLikeLayoutPreset {
                            phase = .finished
                            return
                        }
                    }
                    phase = .expectCommaOrEnd
                } else {
                    appendCapturedByte(byte)
                }

            case .skippingTopLevelString:
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    phase = .expectCommaOrEnd
                }

            case .skippingPrimitiveValue:
                if Self.isWhitespace(byte) {
                    phase = .expectCommaOrEnd
                } else if byte == 0x2C { // ','
                    phase = .expectKeyOrEnd
                } else if byte == 0x7D { // '}'
                    phase = .finished
                }

            case .skippingNestedContainer:
                if inNestedString {
                    if escaped {
                        escaped = false
                    } else if byte == 0x5C { // '\\'
                        escaped = true
                    } else if byte == 0x22 { // '"'
                        inNestedString = false
                    }
                } else {
                    if byte == 0x22 { // '"'
                        inNestedString = true
                        escaped = false
                    } else if byte == 0x7B || byte == 0x5B { // '{' or '['
                        nestedDepth += 1
                    } else if byte == 0x7D || byte == 0x5D { // '}' or ']'
                        nestedDepth -= 1
                        if nestedDepth == 0 {
                            phase = .expectCommaOrEnd
                        }
                    }
                }

            case .expectCommaOrEnd:
                if Self.isWhitespace(byte) { return }
                if byte == 0x2C { // ','
                    phase = .expectKeyOrEnd
                } else if byte == 0x7D { // '}'
                    phase = .finished
                } else {
                    phase = .finished
                }

            case .finished:
                return
            }
        }

        private mutating func appendCapturedByte(_ byte: UInt8) {
            guard !captureOverflow else { return }
            if captureBytes.count >= Self.maxCapturedBytes {
                captureOverflow = true
                return
            }
            captureBytes.append(byte)
        }

        private static func isWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        private static func decodeCapturedString(bytes: [UInt8], hasEscape: Bool) -> String? {
            if !hasEscape {
                return String(bytes: bytes, encoding: .utf8)
            }
            var wrapped = Data(capacity: bytes.count + 2)
            wrapped.append(0x22)
            wrapped.append(contentsOf: bytes)
            wrapped.append(0x22)
            return try? JSONDecoder().decode(String.self, from: wrapped)
        }
    }
}
