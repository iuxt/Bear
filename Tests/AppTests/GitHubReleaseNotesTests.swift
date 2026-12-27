import BearCore
import Foundation
import Testing
@testable import BearApp

@Suite("GitHub release notes")
struct GitHubReleaseNotesTests {
    private let release = GitHubReleaseNotes(tag: "1.1.1")
    private let compare = "https://github.com/iuxt/Bear/compare/1.1.0...1.1.1"

    @Test("The signed feed's display version determines the GitHub tag")
    func fetchByTag() async {
        let body = await release.fetchBody { request in
            let url = try #require(request.url)
            #expect(url.absoluteString == "https://api.github.com/repos/iuxt/Bear/releases/tags/1.1.1")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
            let data = Data(#"{"tag_name":"1.1.1","body":"- 更新菜单栏\n- Fix crash"}"#.utf8)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(body == "- 更新菜单栏\n- Fix crash")
    }

    @Test("Missing, mismatched and unreachable releases never supply update text")
    func invalidResponses() async {
        for (status, json) in [
            (403, #"{"tag_name":"1.1.1","body":"Rate limited"}"#),
            (200, #"{"tag_name":"1.1.2","body":"Wrong version"}"#),
            (200, #"{"tag_name":"1.1.1","body":null}"#),
            (200, "Invalid JSON")
        ] {
            let body = await release.fetchBody { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (Data(json.utf8), response)
            }
            #expect(body == nil)
        }
        let offline = await release.fetchBody { _ in throw URLError(.notConnectedToInternet) }
        #expect(offline == nil)
    }

    @Test("Sparkle receives localized Markdown and all titles without the installation section")
    @MainActor
    func generatedBody() throws {
        let entries = (1...100).map { "- 更新 \($0) " + String(repeating: "Long title ", count: 8) + "end" }
        let body = """
        <!-- bear:changelog:start -->
        ## What's New

        \(entries.joined(separator: "\n"))

        [Full Changelog](\(compare))
        <!-- bear:changelog:end -->

        ## Installation

        Drag Bear to Applications.
        """
        let markdown = release.markdown(body: body.replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(markdown.contains(entries.joined(separator: "\n")))
        #expect(!markdown.contains("<!--"))
        #expect(!markdown.contains("Installation"))
        #expect(markdown.contains(L10n.tr("settings.updates.changelog")))
        let parsed = try AttributedString(markdown: markdown)
        let links = parsed.runs.compactMap { $0.link?.absoluteString }
        #expect(links == [compare, "https://github.com/iuxt/Bear/releases/tag/1.1.1"])
    }

    @Test("Older GitHub-generated bodies retain their comparison link")
    @MainActor
    func legacyBody() {
        let linkOnly = release.markdown(body: "**Full Changelog**: \(compare)")
        #expect(linkOnly.contains("[\(L10n.tr("settings.updates.full_changelog"))](\(compare))"))
        #expect(linkOnly.contains(L10n.tr("settings.updates.no_notes")))
        let legacy = release.markdown(body: "## What's Changed\n* Fixes\n\n**Full Changelog**: \(compare)")
        #expect(legacy.contains("* Fixes"))
        #expect(!legacy.contains("What's Changed"))
        #expect(!legacy.contains("**Full Changelog**"))
    }

    @Test("Missing notes and unrelated history links use this tag's commit history")
    @MainActor
    func fallback() {
        for body in [nil, "", "**Full Changelog**: https://example.org", "[Full Changelog](\(compare)0)"] {
            let markdown = release.markdown(body: body)
            #expect(markdown.contains(L10n.tr("settings.updates.no_notes")))
            #expect(markdown.contains("https://github.com/iuxt/Bear/commits/1.1.1"))
            #expect(!markdown.contains("example.org"))
            #expect(!markdown.contains("\(compare)0"))
        }
    }
}
