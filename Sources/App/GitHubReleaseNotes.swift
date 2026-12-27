import BearCore
import Foundation

/// The signed appcast selects the update. GitHub supplies display text only.
struct GitHubReleaseNotes {
    let tag: String
    private static let repository = URL(string: "https://github.com/iuxt/Bear")!

    var apiURL: URL {
        URL(string: "https://api.github.com/repos/iuxt/Bear/releases/tags")!.appending(component: tag)
    }

    private struct Release: Decodable {
        let tag_name: String
        let body: String?
    }

    func fetchBody(
        using load: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async -> String? {
        var request = URLRequest(url: apiURL, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bear", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await load(request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let release = try? JSONDecoder().decode(Release.self, from: data),
              release.tag_name == tag else { return nil }
        return release.body
    }

    @MainActor
    func markdown(body: String?) -> String {
        var text = (body ?? "").replacingOccurrences(of: "\r\n", with: "\n")
        // Mirror scripts/release_notes.py. Older releases have no markers and
        // may contain just GitHub's "**Full Changelog**" line.
        if let start = text.range(of: "<!-- bear:changelog:start -->"),
           let end = text.range(of: "<!-- bear:changelog:end -->", range: start.upperBound..<text.endIndex) {
            text = String(text[start.upperBound..<end.lowerBound])
        }

        var history = Self.repository.appending(path: "commits").appending(component: tag)
        let compare = #/https://github\.com/iuxt/Bear/compare/(v?\d+\.\d+\.\d+)\.\.\.(v?\d+\.\d+\.\d+)\)?$/#
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "## What's New" || trimmed == "## What's Changed" { continue }
            if trimmed.hasPrefix("[Full Changelog](") || trimmed.hasPrefix("**Full Changelog**:") {
                if let match = trimmed.firstMatch(of: compare), match.2 == tag {
                    history = Self.repository.appending(path: "compare/\(match.1)...\(tag)")
                }
                continue
            }
            lines.append(line)
        }
        let notes = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let release = Self.repository.appending(path: "releases/tag").appending(component: tag)
        return """
        ## \(L10n.tr("settings.updates.changelog"))

        [\(L10n.tr("settings.updates.full_changelog"))](\(history.absoluteString)) · [\(L10n.tr("settings.updates.release_page"))](\(release.absoluteString))

        \(notes.isEmpty ? L10n.tr("settings.updates.no_notes") : notes)
        """
    }
}
