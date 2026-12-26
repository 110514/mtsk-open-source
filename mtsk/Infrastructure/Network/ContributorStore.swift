import Foundation

/// A single versioned snapshot is used by the bundled seed, the disk cache and GitHub Actions.
struct ContributorSnapshot: Decodable, Sendable {
    static let repository = URL(string: "https://github.com/cloudmantou/mtsk-open-source")!
    static let maxBytes = 4 * 1024 * 1024

    struct Day: Decodable, Identifiable, Sendable {
        let date: String
        let count: Int
        var id: String { date }
        var label: String { String(date.suffix(5)).replacingOccurrences(of: "-", with: "/") }
    }

    struct Record: Decodable, Identifiable, Sendable {
        let key: String
        let date: String
        let title: String
        var id: String { key }
        var isPull: Bool { key.count != 40 }
        var label: String { isPull ? "#\(key)" : String(key.prefix(7)) }
        var link: URL { repository.appendingPathComponent(isPull ? "pull" : "commit").appendingPathComponent(key) }
    }

    struct Person: Decodable, Identifiable, Sendable {
        let id: Int
        let login: String
        let avatar: Data?
        let areas: [String]
        let commits: Int
        let merged: Int
        let additions: Int
        let deletions: Int
        let changes: [Record]
        let pulls: [Record]
        var lines: Int { additions + deletions }
        var profile: URL { URL(string: "https://github.com")!.appendingPathComponent(login) }
    }

    enum Order: String, CaseIterable {
        case commits = "提交次数"
        case lines = "代码改动"
        case merged = "合并的 PR"
        case name = "账号名称"

        func value(_ person: Person) -> Int {
            switch self {
            case .commits: return person.commits
            case .lines: return person.lines
            case .merged: return person.merged
            case .name: return 0
            }
        }
    }

    let schema: Int
    let revision: String
    let date: String
    let people: [Person]
    let daily: [Day]

    var totalCommits: Int { people.reduce(0) { $0 + $1.commits } }
    var totalMerged: Int { people.reduce(0) { $0 + $1.merged } }
    var source: URL { Self.repository.appendingPathComponent("tree").appendingPathComponent(revision) }

    func sorted(by order: Order) -> [Person] {
        people.sorted {
            let a = order.value($0), b = order.value($1)
            return a == b ? $0.login.lowercased() < $1.login.lowercased() : a > b
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        let feed = try JSONDecoder().decode(Self.self, from: data)
        func matches(_ s: String, _ expression: String) -> Bool {
            s.range(of: expression, options: .regularExpression) != nil
        }
        func sha(_ s: String) -> Bool { matches(s, #"^[0-9a-f]{40}\z"#) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var days: [String: Date] = [:]
        func day(_ s: String) -> Date? {
            if let stored = days[s] { return stored }
            guard matches(s, #"^[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#) else { return nil }
            let parts = s.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, parts[0] > 0 else { return nil }
            let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard components.isValidDate(in: calendar), let value = calendar.date(from: components) else { return nil }
            days[s] = value
            return value
        }
        // The all-contributions list uses record keys across all authors.
        var seen = Set<String>()
        func valid(_ rows: [Record], total: Int, pull: Bool) -> Bool {
            rows.count <= min(total, 300) && (total == 0 || !rows.isEmpty)
                && rows.allSatisfy {
                    seen.insert($0.key).inserted && day($0.date) != nil && !$0.title.isEmpty && $0.title.count <= 160
                        && (pull ? matches($0.key, #"^[1-9][0-9]{0,15}\z"#) : sha($0.key))
                }
        }
        let validPeople = feed.people.allSatisfy { person in
            person.id > 0 && matches(person.login, #"^[a-zA-Z0-9][a-zA-Z0-9-]{0,38}\z"#)
                && (person.avatar?.count ?? 0) <= 65536 && person.areas.count <= 3
                && [person.commits, person.merged, person.additions, person.deletions].allSatisfy {
                    (0...Int(Int32.max)).contains($0)
                }
                && valid(person.changes, total: person.commits, pull: false)
                && valid(person.pulls, total: person.merged, pull: true)
        }
        guard feed.schema == 1, sha(feed.revision), let end = day(feed.date),
              !feed.people.isEmpty, validPeople,
              Set(feed.people.map(\.id)).count == feed.people.count,
              Set(feed.people.map { $0.login.lowercased() }).count == feed.people.count,
              feed.daily.count == 14,
              feed.daily.enumerated().allSatisfy({ index, entry in
                  (0...Int(Int32.max)).contains(entry.count)
                      && day(entry.date) == calendar.date(byAdding: .day, value: index - 13, to: end)
              }),
              feed.totalCommits > 0,
              feed.daily.reduce(0, { $0 + $1.count }) <= feed.totalCommits else { throw URLError(.cannotParseResponse) }
        return feed
    }
}

/// Shared by both About entry points. Render the last good snapshot before attempting network I/O.
actor ContributorStore {
    typealias Fetch = @Sendable () async throws -> Data
    private let seed: URL?
    private let cache: URL
    private let fetch: Fetch
    private var current: ContributorSnapshot?
    private var nextAttempt = Date.distantPast
    private var pending: Task<ContributorSnapshot?, Never>?

    init(seed: URL? = Bundle.main.url(forResource: "Contributors", withExtension: "json"),
         cache: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contributors-v1.json"),
         fetch: @escaping Fetch = {
             let url = URL(string: "https://raw.githubusercontent.com/cloudmantou/mtsk-open-source/contributor-data/Contributors.json")!
             var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
             request.httpShouldHandleCookies = false
             let (bytes, response) = try await URLSession.shared.bytes(for: request)
             guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
                   response.expectedContentLength <= ContributorSnapshot.maxBytes else { throw URLError(.badServerResponse) }
             var data = Data()
             for try await byte in bytes {
                 guard data.count < ContributorSnapshot.maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
                 data.append(byte)
             }
             return data
         }) {
        self.seed = seed
        self.cache = cache
        self.fetch = fetch
    }

    private func isCurrent(_ feed: ContributorSnapshot) -> Bool {
        guard let current else { return true }
        if feed.date != current.date { return feed.date > current.date }
        return feed.totalCommits >= current.totalCommits
    }

    func local() -> ContributorSnapshot? {
        if let current { return current }
        func read(_ url: URL) -> ContributorSnapshot? {
            try? ContributorSnapshot.decode(Data(contentsOf: url, options: .mappedIfSafe))
        }
        current = seed.flatMap(read)
        if let saved = read(cache), isCurrent(saved) {
            current = saved
            if let modified = try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                nextAttempt = min(modified, Date()).addingTimeInterval(6 * 3600)
            }
        }
        return current
    }

    func refresh(now: Date = Date()) async -> ContributorSnapshot? {
        if let pending { return await pending.value }
        let fallback = local()
        guard now >= nextAttempt else { return fallback }
        let task = Task { () -> ContributorSnapshot? in
            defer { pending = nil }
            do {
                let data = try await fetch()
                let remote = try ContributorSnapshot.decode(data)
                guard isCurrent(remote) else { throw URLError(.cannotParseResponse) }
                try data.write(to: cache, options: .atomic)
                current = remote
                nextAttempt = now.addingTimeInterval(6 * 3600)
            } catch {
                nextAttempt = now.addingTimeInterval(300)
            }
            return current
        }
        pending = task
        return await task.value
    }
}
