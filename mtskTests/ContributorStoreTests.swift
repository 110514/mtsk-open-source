import XCTest
import SwiftUI
@testable import mtsk

final class ContributorStoreTests: XCTestCase {
    private var directory: URL!
    private var seed: URL { directory.appendingPathComponent("seed.json") }
    private var cache: URL { directory.appendingPathComponent("cached.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try fixture().write(to: seed)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func fixture(_ login: String = "author", count: Int = 2, revision: String = "a") throws -> Data {
        let dates = (10...23).map { ["date": "2026-12-\($0)", "count": $0 == 23 ? count : 0] as [String: Any] }
        let record = ["date": "2026-12-23", "key": String(repeating: revision, count: 40), "title": "commit"]
        let person: [String: Any] = ["id": 123, "login": login, "commits": count, "merged": 0, "areas": ["阅读"],
                                     "additions": 7, "deletions": 2, "changes": [record], "pulls": []]
        return try JSONSerialization.data(withJSONObject: [
            "schema": 1, "revision": record["key"]!, "date": "2026-12-23", "people": [person], "daily": dates
        ])
    }

    func testBundleIsUsableOfflineAndLinksToPublicGitHub() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Contributors", withExtension: "json"))
        let snapshot = try ContributorSnapshot.decode(Data(contentsOf: url))
        XCTAssertGreaterThanOrEqual(snapshot.people.count, 7)
        XCTAssertEqual(snapshot.daily.count, 14)
        XCTAssertGreaterThanOrEqual(snapshot.totalMerged, 139)
        for person in snapshot.people {
            XCTAssertEqual(person.profile.absoluteString, "https://github.com/\(person.login)")
            XCTAssertEqual(person.lines, person.additions + person.deletions)
            for record in person.pulls + person.changes {
                let path = record.isPull ? "pull" : "commit"
                XCTAssertEqual(record.link.absoluteString, "https://github.com/cloudmantou/mtsk-open-source/\(path)/\(record.key)")
            }
        }
        for order in ContributorSnapshot.Order.allCases {
            let result = snapshot.sorted(by: order)
            if order == .name {
                let names = result.map { $0.login.lowercased() }
                XCTAssertEqual(names, names.sorted())
            } else {
                let values = result.map(order.value)
                XCTAssertEqual(values, values.sorted(by: >))
            }
        }
    }

    func testCommitAuthorsAreVisibleWithoutPullRequests() throws {
        let snapshot = try ContributorSnapshot.decode(fixture())
        let author = try XCTUnwrap(snapshot.sorted(by: .merged).first)
        XCTAssertEqual(author.commits, 2)
        XCTAssertEqual(author.merged, 0)
        XCTAssertTrue(author.pulls.isEmpty)
        XCTAssertEqual(author.profile.absoluteString, "https://github.com/author")
    }

    func testRetryAfterFailureRecoversWithoutRestart() async throws {
        let counter = FetchCount()
        let data = try fixture("recovered", count: 3)
        let store = ContributorStore(seed: seed, cache: cache) {
            await counter.increment()
            if await counter.value == 1 { throw URLError(.notConnectedToInternet) }
            return data
        }
        let now = Date()
        let first = await store.refresh(now: now)
        let again = await store.refresh(now: now.addingTimeInterval(299))
        XCTAssertEqual(first?.totalCommits, 2)
        XCTAssertEqual(again?.totalCommits, 2)
        let recovered = await store.refresh(now: now.addingTimeInterval(300))
        XCTAssertEqual(recovered?.people.first?.login, "recovered")
        let requests = await counter.value
        XCTAssertEqual(requests, 2)
    }

    func testMalformedOrUnsafeInputIsRejected() throws {
        for input in [try fixture("../owner"), try fixture(count: -1), try fixture(revision: "z"),
                      Data("{}".utf8), Data(count: ContributorSnapshot.maxBytes + 1)] {
            XCTAssertThrowsError(try ContributorSnapshot.decode(input))
        }
    }

    func testRejectsDuplicateHistoryAndBrokenChartDates() throws {
        let data = try fixture()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let people = try XCTUnwrap(json["people"] as? [[String: Any]])
        var another = try XCTUnwrap(people.first)
        another["id"] = 456
        another["login"] = "second"
        json["people"] = people + [another]
        XCTAssertThrowsError(try ContributorSnapshot.decode(JSONSerialization.data(withJSONObject: json)))
        json["people"] = people
        var days = try XCTUnwrap(json["daily"] as? [[String: Any]])
        for invalid in ["2026-11-31", "2026-12-08"] {
            days[0]["date"] = invalid
            json["daily"] = days
            XCTAssertThrowsError(try ContributorSnapshot.decode(JSONSerialization.data(withJSONObject: json)))
        }
    }

    func testCorruptionAndNetworkFailureKeepSeed() async throws {
        try Data("corrupt".utf8).write(to: cache)
        let store = ContributorStore(seed: seed, cache: cache) { throw URLError(.notConnectedToInternet) }
        let offline = await store.refresh()
        XCTAssertEqual(offline?.totalCommits, 2)
        let noSeed = ContributorStore(seed: nil, cache: cache) { Data("{}".utf8) }
        let missing = await noSeed.refresh()
        XCTAssertNil(missing)
    }

    func testConcurrentRequestsAndCacheExpiry() async throws {
        let counter = FetchCount()
        let data = try fixture("updated", count: 3, revision: "b")
        let store = ContributorStore(seed: seed, cache: cache) {
            await counter.increment()
            try await Task.sleep(nanoseconds: 20_000_000)
            return data
        }
        let now = Date()
        async let a = store.refresh(now: now)
        async let b = store.refresh(now: now)
        let results = await [a, b]
        XCTAssertEqual(results.compactMap { $0?.totalCommits }, [3, 3])
        XCTAssertEqual(try Data(contentsOf: cache), data)
        let restarted = ContributorStore(seed: seed, cache: cache) {
            await counter.increment()
            return Data("{}".utf8)
        }
        let fresh = await restarted.refresh(now: now.addingTimeInterval(60))
        XCTAssertEqual(fresh?.totalCommits, 3)
        let firstCount = await counter.value
        XCTAssertEqual(firstCount, 1)
        let stale = await restarted.refresh(now: now.addingTimeInterval(7 * 3600))
        XCTAssertEqual(stale?.totalCommits, 3)
        let secondCount = await counter.value
        XCTAssertEqual(secondCount, 2)
        XCTAssertEqual(try Data(contentsOf: cache), data)
    }

    func testOlderSnapshotCannotReplaceNewerBuildOrDiskData() async throws {
        let stale = try fixture("stale", count: 1)
        try stale.write(to: cache)
        let store = ContributorStore(seed: seed, cache: cache) { stale }
        let value = await store.refresh()
        XCTAssertEqual(value?.people.first?.login, "author")
    }
}

private actor FetchCount {
    var value = 0
    func increment() { value += 1 }
}
