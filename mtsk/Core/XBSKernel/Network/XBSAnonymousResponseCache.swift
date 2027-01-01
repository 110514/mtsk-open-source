import CryptoKit
import Foundation

/// Fresh, anonymous representations. A private response can belong to one user's explicitly joined copies.
struct XBSAnonymousResponseCache {
    private let key: String
    private let cache: XBSResponseCache
    private let clock: @Sendable () -> Date
    private let publicPartition = "xbs.public-http"
    private let copyGrant: XBSAnonymousCacheGrant?
    private let anonymousCopy: XBSAnonymousRuleCopy?
    private let writeTokens: [String: XBSResponseCache.WriteToken]

    init?(request: XBSRequest, owner: String?, cache: XBSResponseCache, clock: @escaping @Sendable () -> Date,
          copyGrant: XBSAnonymousCacheGrant? = nil, anonymousCopy: XBSAnonymousRuleCopy? = nil) {
        guard request.forbidCookie, !request.isPOST, request.httpParams == nil, request.webView == nil,
              let owner, let url = URLComponents(string: request.url), url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, SourceOriginPolicy.allowsCredentialAccess(to: request.url, sourceKey: owner),
              request.headers.keys.allSatisfy({ ["accept", "accept-language", "user-agent"].contains($0.lowercased()) }) else { return nil }
        let headers = request.headers.map { [$0.key.lowercased(), $0.value] }.sorted { $0.lexicographicallyPrecedes($1) }
        // Old entries had no transaction receipt and cannot establish anonymity.
        guard let bytes = try? JSONEncoder().encode([["verified-http-v1", request.url, request.cacheKey]] + headers) else { return nil }
        self.key = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        self.cache = cache
        self.clock = clock
        let resolvedGrant = copyGrant.flatMap { SourceOriginPolicy.allowsCredentialAccess(to: request.url, sourceKey: $0.site) ? $0 : nil }
        let resolvedCopy = anonymousCopy.flatMap { $0.owner == owner && SourceOriginPolicy.allowsCredentialAccess(to: request.url, sourceKey: $0.site) ? $0 : nil }
        self.copyGrant = resolvedGrant
        self.anonymousCopy = resolvedCopy
        var tokens: [String: XBSResponseCache.WriteToken] = [
            publicPartition: cache.writeToken(forOwnerKey: publicPartition)
        ]
        if let resolvedCopy {
            tokens[resolvedCopy.partition] = cache.writeToken(forOwnerKey: resolvedCopy.partition)
        }
        if let resolvedGrant {
            tokens[resolvedGrant.partition] = cache.writeToken(forOwnerKey: resolvedGrant.partition)
        }
        self.writeTokens = tokens
    }

    func entry(for request: XBSRequest) -> XBSResponseCache.Entry? {
        guard request.cachePolicy != .reload, !XBSRequestCacheContext.bypassRead || request.cachePolicy == .cacheOnly else { return nil }
        if let entry = freshEntry(for: request, partition: publicPartition), entry.copyCacheWriter == nil { return entry }
        if let copy = anonymousCopy, copy.participates(copy.alias),
           let entry = freshEntry(for: request, partition: copy.partition), let writer = entry.anonymousRuleWriter,
           copy.participates(writer) { return entry }
        guard let grant = copyGrant, grant.enabled, let entry = freshEntry(for: request, partition: grant.partition),
              entry.copyCacheWriter?.isEnabled(in: grant.defaults) == true else { return nil }
        return entry
    }

    private func freshEntry(for request: XBSRequest, partition: String) -> XBSResponseCache.Entry? {
        guard let entry = cache.entry(for: key, ownerKey: partition), let expiry = entry.anonymousExpiry else { return nil }
        let now = clock()
        guard expiry > now, request.cachePolicy != .normal || now.timeIntervalSince(entry.storedAt) < request.cacheTime else { return nil }
        return entry
    }

    func update(from response: LoadedResponse, request: XBSRequest, headers: [String: String]?) {
        guard response.verifiedAnonymousHTTP else { return }
        let fields = response.headers
        func field(_ name: String) -> String? {
            fields.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let now = clock()
        let age = field("age").map { TimeInterval(UInt32($0) ?? .max) } ?? 0
        let apparentAge = field("date").map { Self.httpDate.date(from: $0).map { max(0, now.timeIntervalSince($0)) } ?? .infinity } ?? 0
        let currentAge = max(age, apparentAge)
        guard response.statusCode == 200, response.finalURL == request.url,
              ["set-cookie", "set-cookie2", "vary", "authorization", "authentication-info", "proxy-authentication-info",
               "www-authenticate", "proxy-authenticate"].allSatisfy({ field($0) == nil }),
              field("pragma")?.lowercased().contains("no-cache") != true,
              let rule = Self.freshness(field("cache-control")), rule.lifetime > currentAge, request.cacheTime > 0 else {
            remove()
            return
        }
        let partition: String
        let replacedPartition: String?
        var writer: XBSAnonymousCacheGrant.Writer?
        var anonymousWriter: String?
        if rule.isPrivate {
            if let grant = copyGrant, grant.enabled {
                partition = grant.partition
                writer = grant.writer
            } else if let copy = anonymousCopy, copy.participates(copy.alias) {
                partition = copy.partition
                anonymousWriter = copy.alias
            } else {
                remove()
                return
            }
            replacedPartition = publicPartition
        } else {
            partition = publicPartition
            replacedPartition = anonymousCopy?.partition ?? copyGrant.flatMap { $0.enabled ? $0.partition : nil }
        }
        let metadata = headers?.filter {
            ["content-type", "content-length", "content-language", "content-encoding", "cache-control",
             "etag", "last-modified", "date", "expires", "age"].contains($0.key.lowercased())
        }
        cache.store(.init(data: response.rawData, finalURL: response.finalURL, storedAt: now, statusCode: 200,
                          responseHeaders: metadata, anonymousExpiry: now.addingTimeInterval(min(request.cacheTime, rule.lifetime - currentAge)),
                          copyCacheWriter: writer, anonymousRuleWriter: anonymousWriter),
                    key: key, ownerKey: partition, replacingOwner: replacedPartition,
                    writeToken: writeTokens[partition])
    }

    func remove() {
        var partitions: [String?] = [publicPartition]
        if let copy = anonymousCopy { partitions.append(copy.partition) }
        if let grant = copyGrant, grant.enabled { partitions.append(grant.partition) }
        cache.remove(key: key, ownerKeys: partitions)
    }

    /// Unknown directives use the regular source-owned cache.
    private static func freshness(_ header: String?) -> (isPrivate: Bool, lifetime: TimeInterval)? {
        guard let header else { return nil }
        var directives: Set<String> = []
        var lifetime: [String: UInt32] = [:]
        for field in header.lowercased().components(separatedBy: ",") {
            let parts = field.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            let name = parts[0]
            guard directives.insert(name).inserted else { return nil }
            switch name {
            case "public", "private", "immutable", "must-revalidate", "proxy-revalidate":
                guard parts.count == 1 else { return nil }
            case "max-age", "s-maxage", "stale-while-revalidate", "stale-if-error":
                guard parts.count == 2, let seconds = UInt32(parts[1]) else { return nil }
                lifetime[name] = seconds
            default:
                return nil
            }
        }
        let isPrivate = directives.contains("private")
        guard isPrivate != directives.contains("public"),
              let seconds = (isPrivate ? nil : lifetime["s-maxage"]) ?? lifetime["max-age"] else { return nil }
        return (isPrivate, TimeInterval(seconds))
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()
}
