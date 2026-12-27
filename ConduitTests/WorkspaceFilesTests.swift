//
//  WorkspaceFilesTests.swift
//  ConduitTests
//
//  The Folder tab (#1389): the plugin's answers read into entries, file
//  paths in replies made tappable, the link they open and the path it
//  names. Written as an extension of an existing suite: the CI test
//  planner keeps new XCTestCase classes to a budget.
//

import XCTest
@testable import Conduit

@MainActor
extension HermesVoiceGatewayTimeoutTests {
    private func workspaceClient(
        answer: @escaping @MainActor (String, String, [String: Any]?) -> [String: Any],
        requests: @escaping @MainActor (String, String, [String: Any]?) -> Void = { _, _, _ in }
    ) -> WorkspaceFilesClient {
        WorkspaceFilesClient(profile: "work") { path, method, body in
            requests(path, method, body)
            return answer(path, method, body)
        }
    }

    func testWorkspaceListingReadsEntriesWithSizesAndDates() async throws {
        var asked: [String] = []
        let client = workspaceClient(answer: { _, _, _ in
            [
                "ok": true,
                "path": "/w/app",
                "truncated": false,
                "entries": [
                    ["name": "src", "path": "/w/app/src", "isDirectory": true, "mtime": 1_700_000_000.5],
                    ["name": "README.md", "path": "/w/app/README.md", "isDirectory": false, "size": 1234, "mtime": 1_700_000_100],
                    ["name": "", "path": "/w/app/blank"],
                ],
            ]
        }, requests: { path, method, _ in asked.append("\(method) \(path)") })

        let listing = try await client.list(root: "/w/app", path: "/w/app")

        XCTAssertEqual(listing.entries.map(\.name), ["src", "README.md"], "a row without a name is left out")
        XCTAssertTrue(listing.entries[0].isDirectory)
        XCTAssertEqual(listing.entries[1].size, 1234)
        XCTAssertEqual(listing.entries[1].modified, Date(timeIntervalSince1970: 1_700_000_100))
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked[0].hasPrefix("GET /api/plugins/conduit_push/workspace/list?"), asked[0])
        XCTAssertTrue(asked[0].contains("root=%2Fw%2Fapp"), asked[0])
        XCTAssertTrue(asked[0].contains("profile=work"), asked[0])
    }

    /// A folder's listing and recent files are kept as the plugin gave
    /// them, so the folder opens on them next time (#1533), as one
    /// folder's of many; an answer without ok, or one the folder can't
    /// read, isn't kept over them.
    func testWorkspaceListingAndRecentFilesAreKeptForNextTime() async throws {
        var saved: [String: [String: Any]] = [:]
        let answers = KeptAnswers(
            kept: { saved[$0] },
            keep: { route, _, read in
                let answer = try await read()
                saved[route] = answer
                return answer
            }
        )
        var ok = true
        var readable = true
        let client = workspaceClient(answer: { path, _, _ in
            guard readable else { return ["ok": true] }
            return path.contains("/recent")
                ? ["ok": ok, "entries": [["name": "notes.md", "path": "/w/app/notes.md", "mtime": 1_700_000_200]]]
                : ["ok": ok, "truncated": true, "entries": [["name": "src", "path": "/w/app/src", "isDirectory": true]]]
        })

        let listing = try await client.list(root: "/w/app", path: "/w/app", keptIn: answers)
        let recent = try await client.recent(root: "/w/app", keptIn: answers)
        _ = try await client.list(root: "/w/app", path: "/w/app/src")

        XCTAssertEqual(saved.count, 2, "a folder opened in the tree isn't kept unless asked")
        XCTAssertTrue(saved.keys.allSatisfy { $0.hasPrefix(OfflineChatCacheStore.lastOpenedRoutePrefix) })
        XCTAssertEqual(client.keptListing(root: "/w/app", path: "/w/app", in: answers), listing)
        XCTAssertEqual(client.keptListing(root: "/w/app", path: "/w/app", in: answers)?.truncated, true)
        XCTAssertEqual(client.keptRecent(root: "/w/app", in: answers), recent)
        XCTAssertNil(client.keptListing(root: "/w/other", path: "/w/other", in: answers), "another folder")

        ok = false
        _ = try? await client.list(root: "/w/app", path: "/w/app", keptIn: answers)
        XCTAssertEqual(client.keptListing(root: "/w/app", path: "/w/app", in: answers), listing)
        ok = true
        readable = false
        _ = try? await client.list(root: "/w/app", path: "/w/app", keptIn: answers)
        _ = try? await client.recent(root: "/w/app", keptIn: answers)
        XCTAssertEqual(client.keptListing(root: "/w/app", path: "/w/app", in: answers), listing)
        XCTAssertEqual(client.keptRecent(root: "/w/app", in: answers), recent)

        // What's kept from the plugin's routes shows until it says what it
        // serves, and only while that includes them.
        let capability = WorkspaceFilesClient.capability
        XCTAssertTrue(NotifierPluginStatus(state: .unknown).mayServe(capability))
        XCTAssertTrue(NotifierPluginStatus(state: .reported(version: "0.122.0", capabilities: [capability])).mayServe(capability))
        XCTAssertFalse(NotifierPluginStatus(state: .reported(version: "0.108.0", capabilities: ["artifacts"])).mayServe(capability))
        XCTAssertFalse(NotifierPluginStatus(state: .predatesCapabilities).mayServe(capability), "no plugin, or one older than 0.4")
        // The Artifacts list's update notice waits the same way, kept rows
        // or none.
        XCTAssertTrue(NotifierPluginStatus(state: .unknown).mayServe(ArtifactsClient.capability))
        XCTAssertFalse(NotifierPluginStatus(state: .predatesCapabilities).mayServe(ArtifactsClient.capability))
    }

    /// A search that stopped early says so, also when it found nothing, and
    /// suggests narrowing it only when the list is full (notifier issue 2007).
    func testASearchThatStoppedEarlySaysSoAndAWholeOneDoesNot() async throws {
        func note(names: Int, matches: Int, truncated: Bool) async throws -> String? {
            let client = workspaceClient(answer: { _, _, _ in
                [
                    "ok": true,
                    "truncated": truncated,
                    "names": (0..<names).map { ["name": "n\($0)", "path": "/w/n\($0)"] },
                    "matches": (0..<matches).map { ["path": "/w/m\($0)", "lines": [["line": 1, "text": "a"], ["line": 2, "text": "a"]]] },
                ]
            })
            return try await client.search(root: "/w", query: "a").partialNote
        }
        let stopped = AppLocalization.string("The search stopped before it reached the whole folder. There may be matches deeper inside.", table: .chat)
        let first = AppLocalization.string("Showing the first matches. Search for something more specific to find the rest.", table: .chat)

        let whole = [try await note(names: 0, matches: 0, truncated: false), try await note(names: 200, matches: 200, truncated: false)]
        XCTAssertEqual(whole, [nil, nil], "a whole search adds nothing")
        let nothing = try await note(names: 0, matches: 0, truncated: true)
        XCTAssertEqual(nothing, stopped, "finding nothing in part of a folder isn't finding nothing in it")
        let few = try await note(names: 1, matches: 199, truncated: true)
        XCTAssertEqual(few, stopped)
        let fullMatches = try await note(names: 0, matches: 200, truncated: true)
        XCTAssertEqual(fullMatches, first)
        let fullNames = try await note(names: 200, matches: 0, truncated: true)
        XCTAssertEqual(fullNames, first)
    }

    func testWorkspaceSearchReadsNamesAndMatchedLines() async throws {
        let client = workspaceClient(answer: { _, _, _ in
            [
                "ok": true,
                "truncated": true,
                "names": [["name": "notes.md", "path": "/w/notes.md"]],
                "matches": [[
                    "path": "/w/src/main.py",
                    "lines": [["line": 12, "text": "    print('hello')", "matchStart": 11, "matchLength": 5]],
                ]],
            ]
        })

        let result = try await client.search(root: "/w", query: "hello")

        XCTAssertEqual(result.query, "hello")
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.names.map(\.path), ["/w/notes.md"])
        XCTAssertEqual(result.matches.first?.name, "main.py", "a match without a name takes its file's")
        XCTAssertEqual(result.matches.first?.lines, [.init(number: 12, text: "    print('hello')", matchStart: 11, matchLength: 5)])
    }

    /// Copy, then Paste into another folder (issue 1438): the copy names
    /// the folder; a plain Duplicate doesn't. A drag to a folder moves only
    /// somewhere new, never a folder into itself; a drag to the chat puts
    /// the paths in the draft, one with a space in inline code.
    func testAPastedCopyNamesItsFolderAndADragMovesOnlySomewhereNew() async throws {
        var bodies: [[String: Any]] = []
        let client = workspaceClient(answer: { _, _, _ in ["ok": true, "entry": ["name": "a.md", "path": "/w/out/a.md"]] },
                                     requests: { _, _, body in bodies.append(body ?? [:]) })
        _ = try await client.duplicate(root: "/w", path: "/w/docs/a.md", into: "/w/out")
        _ = try await client.duplicate(root: "/w", path: "/w/docs/a.md")
        XCTAssertEqual(bodies.first?["to"] as? String, "/w/out")
        XCTAssertNil(bodies.last?["to"])

        XCTAssertTrue(WorkspaceExplorer.canMove("/w/docs/a.md", into: "/w/out"))
        XCTAssertTrue(WorkspaceExplorer.canMove("/w/docs", into: "/w/docs2"), "a sibling sharing its start")
        XCTAssertFalse(WorkspaceExplorer.canMove("/w/docs/a.md", into: "/w/docs"), "already there")
        XCTAssertFalse(WorkspaceExplorer.canMove("/w/docs", into: "/w/docs"))
        XCTAssertFalse(WorkspaceExplorer.canMove("/w/docs", into: "/w/docs/sub"), "into itself")
        // A Windows host's paths, with backslashes.
        XCTAssertTrue(WorkspaceExplorer.canMove(#"C:\dev\Site\a.md"#, into: #"C:\dev\Site\out"#))
        XCTAssertFalse(WorkspaceExplorer.canMove(#"C:\dev\Site\docs"#, into: #"C:\dev\Site\docs\sub"#), "into itself")
        XCTAssertTrue(AppState.workspacePath(#"C:\dev\Site\a.md"#, isIn: #"C:\dev\Site"#))
        XCTAssertFalse(AppState.workspacePath(#"C:\dev\Site2\a.md"#, isIn: #"C:\dev\Site"#))
        XCTAssertFalse(AppState.workspacePath(#"/w/odd\name"#, isIn: "/w/odd"), "a POSIX name may hold a backslash")
        XCTAssertEqual(AppState.workspaceName(#"C:\dev\Site\a.md"#), "a.md")
        XCTAssertEqual(AppState.workspaceName(#"/w/odd\name"#), #"odd\name"#)
        XCTAssertEqual(AppState.workspaceName(#"/w/notes\"#), #"notes\"#, "a POSIX name may end in a backslash")
        XCTAssertEqual(AppState.normalizedWorkspacePath(#"/w/notes\"#), #"/w/notes\"#, "only slashes are trimmed on POSIX")
        XCTAssertEqual(AppState.normalizedWorkspacePath("/w/notes/"), "/w/notes")
        XCTAssertEqual(AppState.normalizedWorkspacePath(#"C:\dev\"#), #"C:\dev"#)

        XCTAssertEqual(WorkspaceDrag.reference(to: ["/w/a.md", "/w/My Notes/b.md"]), "/w/a.md `/w/My Notes/b.md`")
        XCTAssertEqual(WorkspaceDrag.appending("/w/a.md", to: "Read"), "Read /w/a.md")
        XCTAssertEqual(WorkspaceDrag.appending("/w/a.md", to: "Read "), "Read /w/a.md")
        XCTAssertEqual(WorkspaceDrag.appending("/w/a.md", to: ""), "/w/a.md")
        let provider = WorkspaceDrag.provider(for: WorkspaceEntry(name: "a.md", path: "/w/a.md", isDirectory: false))
        XCTAssertTrue(WorkspaceDrag.isEntry(provider))
        XCTAssertFalse(AttachmentDrop.takes(provider), "a Folder drag is never staged as an upload")
        let path = await WorkspaceDrag.path(from: provider)
        XCTAssertEqual(path, "/w/a.md")
    }

    func testWorkspaceAnswerWithoutOKIsRefused() async {
        let client = workspaceClient(answer: { _, _, _ in ["entries": []] })
        do {
            _ = try await client.recent(root: "/w")
            XCTFail("an answer without ok isn't read as an empty folder")
        } catch {}
    }

    func testAReplysFileNameIsResolvedForTheChat() async throws {
        var asked = ""
        var answer: [String: Any] = ["ok": true, "path": "/root/audits/Conduit/AppState.swift", "via": "chat"]
        let client = workspaceClient(answer: { _, _, _ in answer }, requests: { path, method, _ in
            asked = path
            XCTAssertEqual(method, "GET")
        })
        let found = try await client.resolve(path: "Conduit/App State.swift", sessionIDs: ["live-1", "20261105_a"])
        XCTAssertEqual(found, "/root/audits/Conduit/AppState.swift")
        XCTAssertTrue(asked.hasPrefix("/api/plugins/conduit_push/workspace/resolve?path=Conduit%2FApp%20State.swift"), asked)
        XCTAssertTrue(asked.contains("session_id=live-1&session_id=20261105_a"), asked)
        XCTAssertTrue(asked.contains("profile=work"), asked)

        answer = ["ok": true, "path": NSNull()]
        let missing = try await client.resolve(path: "gone.md", sessionIDs: ["live-1"])
        XCTAssertNil(missing, "no such file on the host")

        answer = ["ok": true]
        do {
            _ = try await client.resolve(path: "gone.md", sessionIDs: ["live-1"])
            XCTFail("an answer without a path is a failed lookup, not a missing file")
        } catch {}
    }

    /// Desktop issue 686: a folder the lookup found comes back with its
    /// trailing slash, so the Folder opens it as a folder.
    func testAFolderTheLookupFoundEndsInItsSeparator() async throws {
        var answer: [String: Any] = ["ok": true, "path": "/Users/r/project/.agents/skills/x", "via": "chat", "isDirectory": true]
        let client = workspaceClient(answer: { _, _, _ in answer }, requests: { _, _, _ in })
        let folder = try await client.resolve(path: ".agents/skills/x/", sessionIDs: ["live-1"])
        XCTAssertEqual(folder, "/Users/r/project/.agents/skills/x/")
        answer = ["ok": true, "path": "/Users/r/project/a.md", "via": "folder", "isDirectory": false]
        let file = try await client.resolve(path: "a.md", sessionIDs: ["live-1"])
        XCTAssertEqual(file, "/Users/r/project/a.md")

        XCTAssertEqual(WorkspaceFolderView.revealedFolder("/Users/r/project/.agents/skills/x/"), "/Users/r/project/.agents/skills/x")
        XCTAssertEqual(WorkspaceFolderView.revealedFolder("C:\\dev\\app\\"), "C:\\dev\\app")
        XCTAssertEqual(WorkspaceFolderView.revealedFolder("/"), "/")
        XCTAssertNil(WorkspaceFolderView.revealedFolder("/Users/r/project/a.md"))
        // A POSIX name ending in a backslash is a name, not a folder (issue 2303).
        XCTAssertNil(WorkspaceFolderView.revealedFolder("/srv/reports\\"))
        XCTAssertEqual(WorkspaceFolderView.revealedFolder("/srv/reports\\/"), "/srv/reports\\")
        // A relative name isn't a Windows path: its backslash is its own.
        XCTAssertNil(WorkspaceFolderView.revealedFolder("reports\\"))
        XCTAssertEqual(WorkspaceFolderView.revealedFolder("\\\\nas\\share\\"), "\\\\nas\\share")
        answer = ["ok": true, "path": "/srv/reports\\", "via": "folder", "isDirectory": true]
        let named = try await client.resolve(path: "reports\\/", sessionIDs: ["live-1"])
        XCTAssertEqual(named, "/srv/reports\\/")
    }

    /// Issue 3438: where a folder a reply names goes.
    func testAFolderARepliesNamesGoesToTheFolderHoldingIt() {
        let roots = ["/Users/r/project", "/Users/r/project/sub", "C:\\dev\\app"]
        // Held by a chat's or project's folder: the first one holding it, by containment.
        XCTAssertEqual(WorkspaceFolderView.folderRoute("/Users/r/project/sub/x", roots: roots), .inside(root: "/Users/r/project"))
        XCTAssertEqual(WorkspaceFolderView.folderRoute("C:\\dev\\app\\src", roots: roots), .inside(root: "C:\\dev\\app"))
        // A prefix that isn't a folder of it doesn't hold it.
        XCTAssertEqual(WorkspaceFolderView.folderRoute("/Users/r/projects", roots: roots), .own)
        // One of the folders itself, with or without its separator: it opens.
        XCTAssertEqual(WorkspaceFolderView.folderRoute("/Users/r/project/", roots: roots), .root("/Users/r/project"))
        XCTAssertEqual(WorkspaceFolderView.folderRoute("C:\\dev\\app", roots: roots), .root("C:\\dev\\app"))
        // Absolute and outside them all: a folder of its own, a share's too.
        XCTAssertEqual(WorkspaceFolderView.folderRoute("/srv/reports", roots: roots), .own)
        XCTAssertEqual(WorkspaceFolderView.folderRoute("\\\\nas\\share", roots: roots), .own)
        XCTAssertEqual(WorkspaceFolderView.folderRoute("/srv/reports", roots: []), .own)
        // A relative name nothing placed: not found, named by its last part.
        XCTAssertEqual(WorkspaceFolderView.folderRoute(".agents/skills/x", roots: roots), .notFound(name: "x"))
        XCTAssertEqual(WorkspaceFolderView.folderRoute("reports", roots: []), .notFound(name: "reports"))
    }

    func testWorkspaceSaveSendsTheDateItWasReadAt() async throws {
        var sent: [String: Any]?
        var path = ""
        let client = workspaceClient(answer: { _, _, _ in ["ok": true] }, requests: { asked, _, body in
            path = asked
            sent = body
        })

        try await client.save(root: "/w", path: "/w/a.txt", content: "new", readAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(sent?["expected_mtime"] as? Double, 1_700_000_000)
        XCTAssertTrue(path.hasPrefix("/api/plugins/conduit_push/workspace/save"), path)

        try await client.save(root: "/w", path: "/w/a.txt", content: "new", readAt: nil)
        XCTAssertNil(sent?["expected_mtime"], "Replace It saves over whatever is there")
    }

    /// An upload, and a save past 64 KB, are encoded off the main thread
    /// and sent without the page (issue 2356); a small save goes the usual
    /// way.
    func testAnUploadAndABigSaveAreSentEncoded() async throws {
        var asked: [String] = []
        var encoded: [(path: String, body: [String: Any])] = []
        let client = WorkspaceFilesClient(profile: "work", request: { path, _, _ in
            asked.append(path)
            return ["ok": true]
        }, sendEncoded: { path, body in
            encoded.append((path, try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])))
            return ["ok": true, "entry": ["name": "a.bin", "path": "/w/a.bin", "isDirectory": false]]
        })

        let entry = try await client.upload(root: "/w", in: "/w", name: "a.bin", data: Data([1, 2, 3]))
        XCTAssertEqual(entry?.path, "/w/a.bin")
        XCTAssertEqual(encoded.count, 1)
        XCTAssertTrue(encoded[0].path.hasPrefix("/api/plugins/conduit_push/workspace/upload"), encoded[0].path)
        XCTAssertEqual(encoded[0].body["data"] as? String, Data([1, 2, 3]).base64EncodedString())
        XCTAssertEqual(encoded[0].body["name"] as? String, "a.bin")
        XCTAssertEqual(encoded[0].body["overwrite"] as? Bool, false)
        XCTAssertTrue(asked.isEmpty)

        try await client.save(root: "/w", path: "/w/a.txt", content: "small", readAt: nil)
        XCTAssertEqual(asked.count, 1, "a small save goes the usual way")
        let big = String(repeating: "x", count: WorkspaceFilesClient.encodedSaveBytes + 1)
        try await client.save(root: "/w", path: "/w/a.txt", content: big, readAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(encoded.count, 2)
        XCTAssertEqual(encoded[1].body["content"] as? String, big)
        XCTAssertEqual(encoded[1].body["expected_mtime"] as? Double, 1_700_000_000)
    }

    /// The editor colors a file from tokens found off the main thread
    /// (issue 2354): the same colors the chat's code takes.
    func testTheEditorsTokensColorAsTheChatsCode() throws {
        let source = "let x = 42 // done\nprint(\"héllo\") /* a\nb */ if"
        let tokens = try XCTUnwrap(SyntaxHighlighter.coloredTokens(in: source))
        let text = source as NSString
        let named = tokens.map { (text.substring(with: $0.range), $0.kind) }
        XCTAssertEqual(named.map(\.0), ["let", "42", "// done", "\"héllo\"", "/* a\nb */", "if"])
        XCTAssertEqual(named.map(\.1), [.keyword, .number, .comment, .string, .comment, .keyword])
        let highlighted = SyntaxHighlighter.highlight(source, language: "swift")
        for token in tokens {
            let range = try XCTUnwrap(Range(token.range, in: source))
            let start = try XCTUnwrap(AttributedString.Index(range.lowerBound, within: highlighted))
            XCTAssertEqual(highlighted[start...].runs.first?.foregroundColor, token.kind.color)
        }
    }

    /// The gutter numbers lines from an index found once per change, a
    /// wrapped line once and the line after a final newline too.
    func testTheEditorsLineIndexNumbersLines() {
        let index = WorkspaceLineIndex()
        let text = NSMutableString(string: "one\ntwo\n\nfour")
        XCTAssertEqual(index.count(in: text), 4)
        XCTAssertEqual(index.line(at: 0, in: text), 1)
        XCTAssertEqual(index.line(at: 3, in: text), 1, "the newline ends its own line")
        XCTAssertEqual(index.line(at: 4, in: text), 2)
        XCTAssertEqual(index.line(at: 8, in: text), 3)
        XCTAssertEqual(index.line(at: 9, in: text), 4)
        text.append("\n")
        XCTAssertEqual(index.count(in: text), 4, "kept until the text changes")
        index.invalidate()
        XCTAssertEqual(index.count(in: text), 5)
        XCTAssertEqual(index.line(at: text.length, in: text), 5)
        XCTAssertEqual(WorkspaceLineIndex().count(in: NSMutableString()), 1)
    }

    func testCodeThatNamesAPathLinksToTheFile() throws {
        for path in ["docs/guide.md", "/srv/app/main.py", "~/notes.txt", "README.md", "src/app/", "./run.sh",
                     "src/app/models", "~/projects", "./out"] {
            let url = try XCTUnwrap(WorkspacePathLinks.url(forCode: path), path)
            XCTAssertEqual(ConduitAppLink(url: url), .file(path: path))
        }
        for code in ["let x = 1", "https://example.com/a.md", "--flag", "@bot", "1/2", "v1.2", "e.g.", "/"] {
            XCTAssertNil(WorkspacePathLinks.url(forCode: code), code)
        }
    }

    /// A repository, image or model named in code isn't a file on the host:
    /// drawn as a link, a click opened the Folder on a file the host never
    /// had (issue 1585, a table of GitHub skills). Nor is a site written
    /// without its scheme.
    func testCodeThatNamesARepositoryOrASiteIsNotAFileLink() {
        for code in [
            "coleam00/excalidraw-diagram-skill", "github/awesome-copilot", "meta-llama/Llama-3.1-8B",
            "library/nginx", "my-app.vercel.app/docs", "example.com/a.html", "ghcr.io/owner/image",
        ] {
            XCTAssertNil(WorkspacePathLinks.url(forCode: code), code)
        }
        let text = "See example.com/guide.html or docs/guide.md."
        let found = WorkspacePathLinks.links(inText: text).map { (text as NSString).substring(with: $0.range) }
        XCTAssertEqual(found, ["docs/guide.md"])
    }

    func testPlainTextLinksOnlyPathsWithAFolderAndAFileType() {
        let text = "I wrote meta-app-review/tutorial.md and ~/notes/today.txt. Use and/or e.g. v1.2 here."
        let found = WorkspacePathLinks.links(inText: text).map { (text as NSString).substring(with: $0.range) }
        XCTAssertEqual(found, ["meta-app-review/tutorial.md", "~/notes/today.txt"], "a sentence's period stays out")
    }

    func testMarkdownLinksToHostFilesOpenInTheFolder() throws {
        let cases: [(String, String)] = [
            ("clients/acme/report.xlsx", "clients/acme/report.xlsx"),
            ("report.json", "report.json"),
            ("/srv/out/summary.pdf", "/srv/out/summary.pdf"),
            ("~/notes/today.md", "~/notes/today.md"),
            ("./out/a.csv#L12", "./out/a.csv"),
            ("file:///srv/data/notes.txt", "/srv/data/notes.txt"),
            ("Client%20Files/Q3%20report.xlsx", "Client Files/Q3 report.xlsx"),
            ("C:/work/a.md", "C:/work/a.md"),
        ]
        for (destination, path) in cases {
            let link = try XCTUnwrap(URL(string: destination), destination)
            let url = try XCTUnwrap(WorkspacePathLinks.url(forLink: link), destination)
            XCTAssertEqual(ConduitAppLink(url: url), .file(path: path), destination)
        }
        for destination in [
            "https://example.com/a.md", "mailto:me@example.com", "#section-2", "guide", "docs/guide",
            "example.com/a.html", "conduit://session/abc", "file://nas/share/a.md", "tel:123",
        ] {
            let link = try XCTUnwrap(URL(string: destination), destination)
            XCTAssertNil(WorkspacePathLinks.url(forLink: link), destination)
        }
    }

    func testAReplysMarkdownFileLinkIsDrawnAsAFolderLink() throws {
        let markdown = "Saved [the report](clients/acme/report.xlsx) and [site](https://example.com)."
        let attributed = try AttributedString(markdown: markdown, options: .init(interpretedSyntax: .full))
        let bridged = SelectableTextView.bridge(attributed, defaultFont: .systemFont(ofSize: 17), defaultColor: .label, linkColor: .link)
        var links: [URL] = []
        bridged.enumerateAttribute(.link, in: NSRange(location: 0, length: bridged.length)) { value, _, _ in
            if let url = value as? URL { links.append(url) }
        }
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links.first.flatMap(ConduitAppLink.init(url:)), .file(path: "clients/acme/report.xlsx"))
        XCTAssertEqual(links.last?.absoluteString, "https://example.com")
    }

    func testFileLinksOpenOnlyInsideTheApp() throws {
        let url = ConduitAppLink.file(path: "/w/a b+c.md").url
        XCTAssertEqual(ConduitAppLink(url: url), .file(path: "/w/a b+c.md"))
        XCTAssertNil(ConduitAppLink(externalURL: url))
        XCTAssertNil(ConduitAppLink(url: try XCTUnwrap(URL(string: "conduit://file?path=%20"))))
    }

    func testRelativePathsInRepliesAreInTheChatsFolder() throws {
        let suite = "WorkspaceFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)

        XCTAssertEqual(appState.absoluteWorkspacePath("docs/a.md"), "docs/a.md", "no folder reported yet")
        appState.runtime.cwd = "/home/me/app/"
        XCTAssertEqual(appState.absoluteWorkspacePath("docs/a.md"), "/home/me/app/docs/a.md")
        XCTAssertEqual(appState.absoluteWorkspacePath("./docs/a.md"), "/home/me/app/docs/a.md")
        XCTAssertEqual(appState.absoluteWorkspacePath("/etc/hosts"), "/etc/hosts")
        XCTAssertEqual(appState.absoluteWorkspacePath("~/x.txt"), "~/x.txt")
        XCTAssertEqual(appState.absoluteWorkspacePath("C:\\work\\a.md"), "C:\\work\\a.md")
        appState.runtime.cwd = "/w/odd\\"
        XCTAssertEqual(appState.absoluteWorkspacePath("docs/a.md"), "/w/odd\\/docs/a.md", "a POSIX name may end in a backslash")
        appState.runtime.cwd = "C:\\work\\"
        XCTAssertEqual(appState.absoluteWorkspacePath("a.md"), "C:\\work\\a.md")
        appState.runtime.cwd = "/home/me/app/"

        appState.revealWorkspaceFile("docs/a.md", line: 3)
        XCTAssertEqual(appState.workspaceReveal?.path, "/home/me/app/docs/a.md")
        XCTAssertEqual(appState.workspaceReveal?.line, 3)
    }

    func testAFileLookupOpensTheFileOrSaysItIsntOnTheServer() throws {
        let suite = "WorkspaceFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.runtime.cwd = "/home/me/app"

        appState.showWorkspaceLookup(.success("/root/audits/AppState.swift"), for: "AppState.swift", line: 4)
        XCTAssertEqual(appState.workspaceReveal?.path, "/root/audits/AppState.swift")
        XCTAssertEqual(appState.workspaceReveal?.line, 4)

        appState.workspaceReveal = nil
        appState.showWorkspaceLookup(.success(nil), for: "out/gone.xlsx", line: nil)
        XCTAssertNil(appState.workspaceReveal, "nothing to open")
        // Said above the composer, which shows while the chat is connected.
        XCTAssertEqual(appState.composerNotice?.hasPrefix("gone.xlsx isn"), true, appState.composerNotice ?? "")
        // A POSIX host's relative name keeps its backslash (issue 2303).
        appState.showWorkspaceLookup(.success(nil), for: #"out/odd\name.md"#, line: nil)
        XCTAssertEqual(appState.composerNotice?.hasPrefix(#"odd\name.md isn"#), true, appState.composerNotice ?? "")

        appState.showWorkspaceLookup(.failure(URLError(.timedOut)), for: "docs/a.md", line: nil)
        XCTAssertEqual(appState.workspaceReveal?.path, "/home/me/app/docs/a.md", "a failed lookup keeps the chat's folder")
        XCTAssertNil(appState.composerNotice, "a later tap's answer takes the earlier notice away")

        appState.composerNotice = "Your message wasn't sent. It's back in the composer."
        appState.showWorkspaceLookup(.success("/w/a.md"), for: "a.md", line: nil)
        XCTAssertEqual(appState.composerNotice, "Your message wasn't sent. It's back in the composer.", "other notices stay")
        appState.showWorkspaceLookup(.success(nil), for: "gone.xlsx", line: nil)
        XCTAssertEqual(appState.composerNotice?.hasPrefix("gone.xlsx isn"), true)
        appState.showWorkspaceLookup(.success("/w/b.md"), for: "b.md", line: nil)
        XCTAssertEqual(appState.composerNotice, "Your message wasn't sent. It's back in the composer.",
                       "the message that came back has its notice again")

        appState.composerNotice = nil
        appState.showWorkspaceLookup(.success(nil), for: "gone.xlsx", line: nil)
        appState.activeSessionId = "another-chat"
        XCTAssertNil(appState.composerNotice, "the notice was about the chat left")
    }

    func testToolsThatChangeFilesRefreshTheFolder() throws {
        let suite = "WorkspaceFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)

        appState.noteWorkspaceToolCompleted("read_file")
        XCTAssertEqual(appState.workspaceChanges, 0)
        appState.noteWorkspaceToolCompleted("write_file")
        appState.noteWorkspaceToolCompleted("Terminal")
        XCTAssertEqual(appState.workspaceChanges, 2)
    }

    func testWorkspaceRootsStartAtTheChatsFolderThenProjectsOnce() throws {
        let suite = "WorkspaceFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.runtime.cwd = "/w/app"

        let roots = appState.workspaceRoots(includingChat: true)
        XCTAssertEqual(roots.first?.path, "/w/app")
        XCTAssertEqual(roots.first?.kind, .chat)
        XCTAssertTrue(appState.workspaceRoots(includingChat: false).allSatisfy { $0.kind == .project })
    }

    // MARK: - New Project (issue 1661)

    func testProjectFolderPickerGoesUpToTheTopOfTheDisk() {
        XCTAssertEqual(AppState.parentWorkspacePath("/home/me/app"), "/home/me")
        XCTAssertEqual(AppState.parentWorkspacePath("/home/me/app/"), "/home/me")
        XCTAssertEqual(AppState.parentWorkspacePath("/home"), "/")
        XCTAssertNil(AppState.parentWorkspacePath("/"))
        XCTAssertEqual(AppState.parentWorkspacePath("~/work"), "~")
        XCTAssertNil(AppState.parentWorkspacePath("~"))
        XCTAssertEqual(AppState.parentWorkspacePath("C:\\Users\\me"), "C:\\Users")
        XCTAssertEqual(AppState.parentWorkspacePath("C:\\Users"), "C:\\")
        XCTAssertNil(AppState.parentWorkspacePath("C:\\"))
        XCTAssertNil(AppState.parentWorkspacePath(""))
        XCTAssertEqual(AppState.parentWorkspacePath("/home/me/a\\b"), "/home/me", "a backslash in a POSIX name isn't a separator")
    }

    func testAFolderThatMayStillBeMadeIsListedAgainOnlyWhereItWasAskedFor() {
        // Notifier issue 834: the host stopped waiting (504), and the folder may be there.
        let slow = DashboardTicketBridgeError.http(status: 504, detail: "")
        let after = ProjectFolderPickerSheet.afterFailedNewFolder(slow, in: "/w", showing: "/w")
        XCTAssertTrue(after.relists && after.saysSo)
        let refused = ProjectFolderPickerSheet.afterFailedNewFolder(DashboardTicketBridgeError.http(status: 409, detail: ""), in: "/w", showing: "/w")
        XCTAssertTrue(!refused.relists && refused.saysSo)
        // The user went to another folder meanwhile: it isn't moved back, and isn't told of the other's failure.
        let left = ProjectFolderPickerSheet.afterFailedNewFolder(slow, in: "/w", showing: "/w/app")
        XCTAssertTrue(!left.relists && !left.saysSo)
        // A folder tapped while New Folder was out counts as moved on, though its listing isn't in yet.
        let tapped = ProjectFolderPickerSheet.afterFailedNewFolder(slow, in: "/w", showing: "/w", openedSince: 1)
        XCTAssertTrue(!tapped.relists && !tapped.saysSo)
        let tappedAfterRefusal = ProjectFolderPickerSheet.afterFailedNewFolder(
            DashboardTicketBridgeError.http(status: 409, detail: ""), in: "/w", showing: "/w", openedSince: 1)
        XCTAssertFalse(tappedAfterRefusal.saysSo)
    }

    func testProjectFolderPickerStartsInTheChatsFolderElseHomes() throws {
        let suite = "WorkspaceFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)

        XCTAssertEqual(appState.projectFolderPickerRoot, "~", "no chat and no projects yet: the host's home folder (desktop issue 763)")
        XCTAssertEqual(AppState.listedFolder(asked: "~", entries: [
            WorkspaceEntry(name: "Desktop", path: "/Users/ruan/Desktop", isDirectory: true),
        ]), "/Users/ruan", "shown by its own path once Hermes lists it")
        XCTAssertEqual(AppState.listedFolder(asked: "~", entries: []), "~", "an empty home folder keeps ~, which can't be chosen")
        XCTAssertFalse(AppState.isSettledPickerFolder("~"), "Choose and New Folder stay off at ~")
        XCTAssertFalse(AppState.isSettledPickerFolder(""), "or before anything is listed")
        XCTAssertTrue(AppState.isSettledPickerFolder("/Users/ruan"))
        XCTAssertTrue(AppState.isSettledPickerFolder("~/dev"), "a folder below home is a real path Hermes expands")
        // An empty home folder says why and offers a typed path; a typed path that failed keeps the offer (#3473).
        XCTAssertTrue(AppState.pickerSaysHomeEmpty(at: "~", loading: false, failed: false))
        XCTAssertTrue(AppState.pickerOffersTypedPath(at: "~", loading: false))
        XCTAssertFalse(AppState.pickerSaysHomeEmpty(at: "~", loading: false, failed: true), "the error says what went wrong instead")
        XCTAssertTrue(AppState.pickerOffersTypedPath(at: "~", loading: false), "and Type a Folder Path stays to correct it")
        XCTAssertFalse(AppState.pickerOffersTypedPath(at: "~", loading: true), "nothing while it's still listing")
        XCTAssertFalse(AppState.pickerOffersTypedPath(at: "/Users/ruan", loading: false), "nor in a real folder")
        XCTAssertEqual(AppState.listedFolder(asked: "/srv", entries: [
            WorkspaceEntry(name: "site", path: "/srv/site", isDirectory: true),
        ]), "/srv")
        appState.setProjectsForTesting([
            ProjectSummary(id: "home", title: "Home", primaryPath: "/home/me", isHome: true, sessionCount: 0, previewSessions: []),
        ])
        XCTAssertEqual(appState.projectFolderPickerRoot, "/home/me", "Home's folder with no chat open")
        appState.runtime.cwd = "/home/me/app"
        XCTAssertEqual(appState.projectFolderPickerRoot, "/home/me", "a folder left from a chat that's closed isn't used")
        appState.activeSessionId = "chat"
        XCTAssertEqual(appState.projectFolderPickerRoot, "/home/me/app", "the open chat's folder first")
    }

    func testNewProjectRefusesAnotherProjectsNameOrFolder() throws {
        let suite = "WorkspaceFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.setProjectsForTesting([
            ProjectSummary(id: "home", title: "Home", primaryPath: "/home/me", isHome: true, sessionCount: 0, previewSessions: []),
            ProjectSummary(id: "p_1", title: "Skunkworks", primaryPath: "/home/me/skunk", isHome: false, sessionCount: 0, previewSessions: []),
            ProjectSummary(id: "repo", title: "found-repo", primaryPath: "/home/me/found-repo", isHome: false, isAuto: true,
                           sessionCount: 0, previewSessions: []),
        ])

        XCTAssertNil(appState.projectCreationProblem(name: "Atlas", folders: ["/home/me/atlas"]))
        XCTAssertNotNil(appState.projectCreationProblem(name: " skunkworks ", folders: ["/home/me/atlas"]))
        XCTAssertNotNil(appState.projectCreationProblem(name: "Atlas", folders: ["/home/me/skunk/"]))
        XCTAssertNil(appState.projectCreationProblem(name: "Home", folders: ["/home/me"]), "Home has no record to clash with")
        XCTAssertNil(appState.projectCreationProblem(name: "found-repo", folders: ["/home/me/found-repo"]),
                     "a repo Hermes found on its own can become a project")
    }

    func testNewProjectNeverWritesOverAnIdea() {
        XCTAssertTrue(AppState.folderHasProjectIdea([WorkspaceEntry(name: "idea.MD", path: "/p/idea.MD", isDirectory: false)]))
        XCTAssertFalse(AppState.folderHasProjectIdea([WorkspaceEntry(name: "README.md", path: "/p/README.md", isDirectory: false)]))
        XCTAssertFalse(AppState.folderHasProjectIdea([]))
    }

    /// Issue 4255: after a dateless save the draft takes the saved words as
    /// its baseline before the forced reload, so text typed back to the
    /// pre-save words is still a change, and only the draft the save
    /// started from takes the recovered date. A draft discarded and
    /// reopened meanwhile keeps its own baseline.
    func testADatelessSaveRebasesOnlyTheDraftItStartedFrom() {
        let path = "/w/notes.md"
        let readAt = Date(timeIntervalSince1970: 100)
        let recoveredAt = Date(timeIntervalSince1970: 200)
        var draft = WorkspaceFileDraft(text: "saved words", original: "pre-save words",
                                       readAt: readAt, resolvedPath: path)
        let startedID = draft.id
        let confirmation = draft
        // Typed back to the file's pre-save words while the save and its
        // reload waited: rebasing on the host's saved text keeps it changed.
        draft.text = "pre-save words"
        XCTAssertNotEqual(draft, confirmation, "a Replace confirmation cannot authorize edited words")
        let rebased = draft.acceptingSavedText("saved words", startedBy: startedID, readAt: readAt)
        XCTAssertEqual(rebased?.text, "pre-save words")
        XCTAssertEqual(rebased?.original, "saved words")
        XCTAssertEqual(rebased?.changed, true, "typed-back words are still the user's change during recovery")
        let recovered = rebased?.acceptingSavedText("saved words", startedBy: startedID, readAt: recoveredAt)
        XCTAssertEqual(recovered?.readAt, recoveredAt)
        XCTAssertEqual(recovered?.id, startedID)
        XCTAssertEqual(recovered?.text, "pre-save words")

        // Discarded and reopened while the save or its reload waited: the
        // old save's baseline and recovered date never apply to it.
        let reopened = WorkspaceFileDraft(text: "new draft", original: "pre-save words",
                                          readAt: readAt, resolvedPath: path)
        XCTAssertNotEqual(reopened.id, startedID)
        XCTAssertNotEqual(WorkspaceFileDraft(text: confirmation.text, original: confirmation.original,
                                             readAt: readAt, resolvedPath: path), confirmation,
                          "reopening the same words also retires a Replace confirmation")
        XCTAssertNil(reopened.acceptingSavedText("saved words", startedBy: startedID, readAt: recoveredAt))
        XCTAssertNil(reopened.acceptingSavedText("saved words", startedBy: startedID, readAt: readAt))
        XCTAssertEqual(reopened.original, "pre-save words")
        XCTAssertEqual(reopened.readAt, readAt)
        XCTAssertEqual(reopened.changed, true)
    }

    /// desktop#2498: words typed back to the original while a save carries
    /// others are the user's change, so closing the file asks first.
    func testWordsTypedBackDuringASaveAreUnsavedUntilItEnds() {
        var draft = WorkspaceFileDraft(text: "original", original: "original", readAt: nil, resolvedPath: "/w/notes.md")
        XCTAssertFalse(draft.hasUnsavedWords(during: nil), "nothing typed")

        draft.text = "changed"
        let save = WorkspaceFileSave(draftID: draft.id, text: draft.text)
        XCTAssertTrue(draft.hasUnsavedWords(during: save), "a save can still fail")

        draft.text = "original"
        XCTAssertTrue(draft.hasUnsavedWords(during: save), "the host is getting the other words")
        XCTAssertFalse(draft.hasUnsavedWords(during: nil), "a save that failed left the original there")

        let unchanged = WorkspaceFileSave(draftID: draft.id, text: "original")
        XCTAssertFalse(draft.hasUnsavedWords(during: unchanged), "the save carries these words")
        let reopened = WorkspaceFileDraft(text: "original", original: "original", readAt: nil, resolvedPath: "/w/notes.md")
        XCTAssertFalse(reopened.hasUnsavedWords(during: save), "another draft's save")
    }

    /// Issue 5372: a save that failed without a refusal may be on the host.
    /// Until the file says, the words it carried are what other text is
    /// compared with, the original included.
    func testASaveThatMayHaveLandedKeepsAnUndoUnsaved() {
        var draft = WorkspaceFileDraft(text: "original", original: "original", readAt: nil, resolvedPath: "/w/notes.md")
        draft.unsettled = "changed"
        XCTAssertTrue(draft.changed, "the host may have the other words")
        XCTAssertTrue(draft.hasUnsavedWords(during: nil))

        draft.text = "changed"
        XCTAssertTrue(draft.changed, "the host may still have the original")

        let settled = draft.acceptingSavedText("changed", startedBy: draft.id, readAt: nil)
        XCTAssertNil(settled?.unsettled)
        XCTAssertEqual(settled?.changed, false)

        var document = WorkspaceDocumentEditing.Draft(original: "original", version: .now, resolvedPath: "/w/notes.md", text: "original")
        XCTAssertFalse(document.hasChanges)
        document.unsettled = "changed"
        XCTAssertTrue(document.hasChanges)
    }

    func testTheFileReadAgainSaysWhatAFailedSaveLeft() async {
        XCTAssertEqual(WorkspaceSaveOutcome(sent: "new", before: "old", now: "new"), .landed)
        XCTAssertEqual(WorkspaceSaveOutcome(sent: "new", before: "old", now: "old"), .lost)
        XCTAssertEqual(WorkspaceSaveOutcome(sent: "new", before: "old", now: "theirs"), .unknown)
        XCTAssertEqual(WorkspaceSaveOutcome(sent: "new", before: "old", now: nil), .unknown)

        XCTAssertEqual(WorkspaceSaveOutcome.unknown.unsettled(sent: "new", before: "old", earlier: nil), "new")
        XCTAssertEqual(WorkspaceSaveOutcome.unknown.unsettled(sent: "old", before: "old", earlier: "new"), "new",
                       "putting the original back can't be told either: the host may still have the other words")
        XCTAssertNil(WorkspaceSaveOutcome.lost.unsettled(sent: "newer", before: "old", earlier: "new"))
        XCTAssertNil(WorkspaceSaveOutcome.landed.unsettled(sent: "newer", before: "old", earlier: "new"))

        for status in [400, 401, 403, 404, 409, 413, 422] {
            XCTAssertTrue(WorkspaceSaveOutcome.refused(DashboardTicketBridgeError.http(status: status, detail: "")), "\(status)")
        }
        XCTAssertTrue(WorkspaceSaveOutcome.refused(DashboardTicketBridgeError.signInRequired))
        XCTAssertTrue(WorkspaceSaveOutcome.refused(DashboardTicketBridgeError.requestFailed("not sent")))
        for status in [0, 408, 500, 502, 504] {
            XCTAssertFalse(WorkspaceSaveOutcome.refused(DashboardTicketBridgeError.http(status: status, detail: "")), "\(status)")
        }
        XCTAssertFalse(WorkspaceSaveOutcome.refused(DashboardTicketBridgeError.answeredAfterSwitch))
        XCTAssertFalse(WorkspaceSaveOutcome.refused(WorkspaceFilesClient.Failure.malformed))

        let answered = await WorkspaceSaveOutcome.readBack { "text" }
        XCTAssertEqual(answered, "text")
        let late = await WorkspaceSaveOutcome.readBack(within: .milliseconds(10)) { () async -> String? in
            try? await Task.sleep(for: .seconds(5))
            return "late"
        }
        XCTAssertNil(late, "a host that doesn't answer isn't waited for")
    }

    func testAFailedCreateFindsTheProjectHermesMadeAnyway() {
        let old = ProjectSummary(id: "p_1", title: "Atlas", primaryPath: "/home/me/old", isHome: false, sessionCount: 0, previewSessions: [])
        let other = ProjectSummary(id: "p_2", title: "Atlas", primaryPath: "/home/me/elsewhere", isHome: false, sessionCount: 0, previewSessions: [])
        let made = ProjectSummary(id: "p_3", title: "Atlas", primaryPath: "/home/me/atlas/", isHome: false, sessionCount: 0, previewSessions: [])
        let list = [old, other, made]

        XCTAssertEqual(AppState.projectMadeAnyway(name: "atlas", firstFolder: "/home/me/atlas", knownIDs: ["p_1"], in: list)?.id, "p_3")
        XCTAssertNil(AppState.projectMadeAnyway(name: "Atlas", firstFolder: "/home/me/old", knownIDs: ["p_1"], in: list),
                     "a project that was there before isn't this one")
        XCTAssertNil(AppState.projectMadeAnyway(name: "Atlas", firstFolder: "/home/me/new", knownIDs: [], in: list),
                     "a name alone could be another device's")
    }
}
