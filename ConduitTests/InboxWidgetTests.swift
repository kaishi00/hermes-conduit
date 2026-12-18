import XCTest
@testable import Conduit

/// The Inbox widget: its reads of the plugin's unread reports, the last
/// good read it keeps, and its tap's link.
final class InboxWidgetTests: XCTestCase {
    private let dashboard = UUID()

    private func access(_ sources: [InboxWidgetSource], token: String = "a") -> InboxWidgetAccess {
        InboxWidgetAccess(dashboardID: dashboard, sources: sources,
                          pass: LocationHostPass(dashboardID: dashboard, baseURL: "https://hermes.example",
                                                 headers: ["Authorization": "Bearer \(token)"], expiresAt: nil,
                                                 savedAt: Date()))
    }

    private func row(_ id: String, feed: String = "f_0123456789ab", at: Double, title: String = "Backup failed",
                     severity: String = "critical") -> [String: Any] {
        ["id": id, "feed": feed, "at": at, "title": title, "body": "x", "severity": severity, "links": [],
         "read": false, "feed_name": "Backups"]
    }

    func testTheStoresReadAsOneListNewestFirstWithTheirNames() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InboxWidgetStore(directory: directory)
        let mine = InboxWidgetSource(profile: "default", label: nil)
        let work = InboxWidgetSource(profile: "work", label: "Work")
        let kept = access([mine, work])
        var paths: [String] = []
        let snapshot = await InboxWidgetFeed.read(access: kept, store: store, language: "de",
                                                  currentAccess: { kept }) { pass, path in
            XCTAssertEqual(pass, kept.pass)
            paths.append(path)
            if path.contains("profile=work") {
                return ["reports": [self.row("r_0000000000000002", at: 20, title: "Disk full\n  now")], "next": "20:r"]
            }
            return ["reports": [self.row("r_0000000000000003", at: 30, severity: "info"),
                                self.row("r_0000000000000001", at: 10),
                                ["id": "nope", "feed": "f_0123456789ab", "at": 5]], "next": NSNull()]
        }
        XCTAssertEqual(paths, ["/api/plugins/conduit_push/feeds/reports?unread=true&unmuted=true&limit=99",
                               "/api/plugins/conduit_push/feeds/reports?unread=true&unmuted=true&limit=99&profile=work"])
        XCTAssertEqual(snapshot?.reports.map(\.id), ["r_0000000000000003", "r_0000000000000002", "r_0000000000000001"])
        XCTAssertEqual(snapshot?.reports.map(\.source), [nil, "Work", nil])
        XCTAssertEqual(snapshot?.reports.map(\.critical), [false, true, true])
        XCTAssertEqual(snapshot?.reports[1].title, "Disk full now")
        XCTAssertEqual(snapshot?.unread, 3)
        XCTAssertEqual(snapshot?.more, true, "a store with more than it counted says so")
        XCTAssertEqual(store.read(), snapshot)
    }

    /// The other combined dashboards' feeds read beside the one in use's,
    /// each with its own pass, their rows named and tapped open there; one
    /// that can't be read keeps its last rows and count without failing the
    /// read; one Conduit leaves out takes its rows and count with it.
    func testTheOtherCombinedDashboardsFeedsReadBesideTheOneInUse() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InboxWidgetStore(directory: directory)
        let far = UUID()
        let farPass = LocationHostPass(dashboardID: far, baseURL: "https://far.example",
                                       headers: ["Authorization": "Bearer far"], expiresAt: nil, savedAt: Date())
        let mine = access([InboxWidgetSource(profile: "default", label: nil)])
        let kept = InboxWidgetAccess(dashboardID: dashboard, sources: mine.sources, pass: mine.pass, others: [
            InboxWidgetOtherDashboard(dashboardID: far, sources: [InboxWidgetSource(profile: "default", label: "Lab")],
                                      pass: farPass),
        ])
        func read(farFails: Bool, current: InboxWidgetAccess) async -> InboxWidgetSnapshot? {
            await InboxWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { current }) { pass, _ in
                if pass == farPass {
                    if farFails { throw LocationHostError.http(status: 502, detail: "") }
                    return ["reports": [self.row("r_0000000000000002", at: 20)], "next": "20:r"]
                }
                return ["reports": [self.row("r_0000000000000001", at: 10)]]
            }
        }
        let good = await read(farFails: false, current: kept)
        XCTAssertEqual(good?.reports.map(\.id), ["r_0000000000000002", "r_0000000000000001"])
        XCTAssertEqual(good?.reports.map(\.dashboardID), [far, nil])
        XCTAssertEqual(good?.reports.map(\.source), ["Lab", nil])
        XCTAssertEqual(good?.unread, 2)
        XCTAssertEqual(good?.more, true)
        if let report = good?.reports.first, let snapshot = good {
            XCTAssertEqual(InboxWidgetLink(dashboardID: report.dashboardID ?? snapshot.dashboardID, report: report).dashboardID, far)
        }
        let down = await read(farFails: true, current: kept)
        XCTAssertEqual(down?.reports, good?.reports, "the far one's last rows stay")
        XCTAssertEqual(down?.unread, 2)
        // Another dashboard's stores changed meanwhile: not this read's.
        let narrowed = await read(farFails: false, current: mine)
        XCTAssertNil(narrowed)
        // Left out: its rows and count go, the one in use's stay.
        let left = good?.relabeled(mine)
        XCTAssertEqual(left?.reports.map(\.id), ["r_0000000000000001"])
        XCTAssertEqual(left?.unread, 1)
        XCTAssertEqual(left?.more, false)
        XCTAssertNil(left?.others)
        // At most eight stores in all, the one in use's first.
        let crowded = InboxWidgetAccess(
            dashboardID: dashboard, sources: (1...6).map { InboxWidgetSource(profile: "p\($0)", label: nil) }, pass: mine.pass,
            others: [InboxWidgetOtherDashboard(dashboardID: far, sources: (1...5).map {
                InboxWidgetSource(profile: "q\($0)", label: nil) }, pass: farPass)])
        XCTAssertEqual(crowded.others.first?.sources.count, 2)
        // An item saved before other dashboards were read still decodes.
        let old = try? JSONDecoder().decode(InboxWidgetAccess.self, from: JSONEncoder().encode(mine))
        XCTAssertEqual(old?.others, [])
    }

    /// A store that can't be read keeps the last read whole, as does an
    /// unreachable host; a signed-out pass shows it under Open Conduit; a
    /// pass taken away leaves nothing, on disk too.
    func testAFailedReadKeepsTheLastWholeRead() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InboxWidgetStore(directory: directory)
        let kept = access([InboxWidgetSource(profile: "default", label: nil),
                           InboxWidgetSource(profile: "work", label: "Work")])
        func read(work: Error?, current: InboxWidgetAccess?) async -> InboxWidgetSnapshot? {
            await InboxWidgetFeed.read(access: kept, store: store, language: "de", currentAccess: { current }) { _, path in
                if path.contains("profile=work") {
                    if let work { throw work }
                    return ["reports": [self.row("r_0000000000000002", at: 20)]]
                }
                return ["reports": [self.row("r_0000000000000001", at: 10)]]
            }
        }
        let good = await read(work: nil, current: kept)
        XCTAssertEqual(good?.unread, 2)
        let partial = await read(work: LocationHostError.http(status: 502, detail: ""), current: kept)
        XCTAssertEqual(partial, good)
        let expired = await read(work: LocationHostError.signInRequired, current: kept)
        XCTAssertEqual(expired?.needsConduit, true)
        XCTAssertEqual(expired?.reports, good?.reports)
        // An answer that isn't a page keeps the last read, not a zero.
        let malformed = await InboxWidgetFeed.read(access: kept, store: store, language: "de",
                                                   currentAccess: { kept }) { _, _ in ["detail": "Not Found"] }
        XCTAssertEqual(malformed?.reports, good?.reports)
        // A profile gone since Conduit saved the list has nothing to read.
        let gone = await read(work: LocationHostError.http(status: 404, detail: ""), current: kept)
        XCTAssertEqual(gone?.reports.map(\.id), ["r_0000000000000001"])
        // Another dashboard's pass meanwhile: the answer isn't this widget's.
        let elsewhere = await read(work: nil, current: InboxWidgetAccess(dashboardID: UUID(), sources: [], pass: kept.pass))
        XCTAssertNil(elsewhere)
        // Nor is it after a profile change or All turned off: other stores.
        let fewer = access([InboxWidgetSource(profile: "default", label: nil)])
        let narrowed = await read(work: nil, current: fewer)
        XCTAssertNil(narrowed)
        XCTAssertNil(store.read().flatMap { $0.showing(fewer) ? $0 : nil }, "the kept read was of other stores")
        let none = await InboxWidgetFeed.read(access: nil, store: store, language: "de", currentAccess: { nil }) { _, _ in
            XCTFail("no pass, no read")
            return [:]
        }
        XCTAssertNil(none)
        XCTAssertNil(store.read())
    }

    /// A pass refused as signed out after Conduit saved a renewed one: read
    /// once more with the renewed pass; that one refused too, the last read
    /// shows under Open Conduit.
    func testASignedOutPassReadsOnceMoreWithTheRenewedOne() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InboxWidgetStore(directory: directory)
        let sources = [InboxWidgetSource(profile: "default", label: nil)]
        let old = access(sources, token: "old")
        let renewed = access(sources, token: "new")
        var passes: [String] = []
        let snapshot = await InboxWidgetFeed.read(access: old, store: store, language: "de",
                                                  currentAccess: { renewed }) { pass, _ in
            passes.append(pass.headers["Authorization"] ?? "")
            if pass == old.pass { throw LocationHostError.signInRequired }
            return ["reports": [self.row("r_0000000000000001", at: 10)]]
        }
        XCTAssertEqual(passes, ["Bearer old", "Bearer new"])
        XCTAssertEqual(snapshot?.unread, 1)
        XCTAssertEqual(snapshot?.needsConduit, false)
        let refused = await InboxWidgetFeed.read(access: old, store: store, language: "de",
                                                 currentAccess: { renewed }) { _, _ in
            throw LocationHostError.signInRequired
        }
        XCTAssertEqual(refused?.needsConduit, true)
        XCTAssertEqual(refused?.reports, snapshot?.reports)
    }

    /// A store renamed (or the stores reordered) is still the read's: a
    /// failed read after it keeps the reports, under the new name.
    func testARenamedStoreKeepsTheLastReadUnderItsNewName() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InboxWidgetStore(directory: directory)
        let before = access([InboxWidgetSource(profile: "default", label: nil),
                             InboxWidgetSource(profile: "work", label: "Work")])
        let good = await InboxWidgetFeed.read(access: before, store: store, language: "de",
                                              currentAccess: { before }) { _, path in
            ["reports": [self.row(path.contains("profile=work") ? "r_0000000000000002" : "r_0000000000000001", at: 10)]]
        }
        XCTAssertEqual(good?.unread, 2)
        let renamed = access([InboxWidgetSource(profile: "work", label: "Office"),
                              InboxWidgetSource(profile: "default", label: nil)])
        let kept = await InboxWidgetFeed.read(access: renamed, store: store, language: "de",
                                              currentAccess: { renamed }) { _, _ in
            throw LocationHostError.http(status: 502, detail: "")
        }
        XCTAssertEqual(kept?.reports.map(\.id), good?.reports.map(\.id))
        XCTAssertEqual(Set(kept?.reports.compactMap(\.source) ?? []), ["Office"])
        XCTAssertEqual(kept?.sources, renamed.sources)
    }

    func testARenameDuringAReadSavesTheNewNameAndAnotherProfileInUseDropsIt() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InboxWidgetStore(directory: directory)
        let started = access([InboxWidgetSource(profile: "default", label: nil),
                              InboxWidgetSource(profile: "work", label: "Work")])
        let renamed = access([InboxWidgetSource(profile: "default", label: nil),
                              InboxWidgetSource(profile: "work", label: "Office")])
        let read = await InboxWidgetFeed.read(access: started, store: store, language: "de",
                                              currentAccess: { renamed }) { _, path in
            ["reports": [self.row(path.contains("profile=work") ? "r_0000000000000002" : "r_0000000000000001", at: 10)]]
        }
        XCTAssertEqual(read?.sources, renamed.sources)
        XCTAssertTrue(read?.reports.contains { $0.source == "Office" } == true)
        XCTAssertEqual(store.read()?.sources, renamed.sources, "saved under the new name")
        // The profile in use changed meanwhile: a gone store was skipped
        // for the old one's sake, so the read isn't the widget's.
        let switched = access([InboxWidgetSource(profile: "work", label: nil),
                               InboxWidgetSource(profile: "default", label: "Default")])
        let dropped = await InboxWidgetFeed.read(access: started, store: store, language: "de",
                                                 currentAccess: { switched }) { _, path in
            guard !path.contains("profile=work") else { throw LocationHostError.http(status: 404, detail: "") }
            return ["reports": [self.row("r_0000000000000001", at: 10)]]
        }
        XCTAssertNil(dropped)
        XCTAssertEqual(store.read()?.unread, 2, "the last whole read stays")
    }

    func testATappedReportsLinkNamesItsDashboardProfileFeedAndReport() throws {
        let report = InboxWidgetReport(id: "r_0123456789abcdef", feedID: "f_0123456789ab", feedName: "Backups",
                                       title: "Failed", critical: true, at: Date(), profile: "work", source: "Work")
        let link = InboxWidgetLink(dashboardID: dashboard, report: report)
        XCTAssertEqual(InboxWidgetLink(url: link.url), link)
        XCTAssertNil(PulseWidgetLink(url: link.url))
        XCTAssertNil(WidgetLaunchLink(url: link.url))
        var parts = try XCTUnwrap(URLComponents(url: link.url, resolvingAgainstBaseURL: false))
        parts.queryItems = parts.queryItems?.filter { $0.name != "report" }
        XCTAssertNil(InboxWidgetLink(url: try XCTUnwrap(parts.url)), "every part named")
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "report", value: "r_x")]
        XCTAssertNil(InboxWidgetLink(url: try XCTUnwrap(parts.url)), "a report id as the plugin makes them")
    }

    func testTheAccessKeepsAtMostEightStores() {
        let many = (0..<12).map { InboxWidgetSource(profile: "p\($0)", label: "P\($0)") }
        XCTAssertEqual(access(many).sources.count, InboxWidgetAccess.maximumSources)
        XCTAssertEqual(access(many).sources.first?.profile, "p0")
    }
}
