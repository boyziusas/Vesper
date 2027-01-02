import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// OpenSubtitles v3, the official Stremio subtitle add-on. Keyless: subtitles are listed by
/// IMDb id (with season and episode for a series) and downloaded as plain UTF-8 SRT.
public actor OpenSubtitlesClient {
    private let session: URLSession
    private let transport: HTTPTransport

    public init(session: URLSession? = nil) {
        let session = session ?? URLSession(configuration: .ephemeral)
        self.session = session
        transport = HTTPTransport(session: session, requestTimeout: 30)
    }

    public func search(media: MediaItem, videoID: String?, language: String) async throws
        -> [SubDLSubtitle]
    {
        guard ["movie", "series"].contains(media.type),
            let imdb = MediaIdentity.validIMDb(media.imdbID) ?? MediaIdentity.validIMDb(media.id)
        else { throw SubDLError.unidentified }
        var id = imdb
        var season: Int?, episode: Int?
        if media.type == "series" {
            guard let found = TraktClient.episode(videoID) else { throw SubDLError.unidentified }
            season = found.season
            episode = found.number
            id = "\(imdb):\(found.season):\(found.number)"
        }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        guard
            let url = URL(
                string: "https://opensubtitles-v3.strem.io/subtitles/\(media.type)/\(encoded).json")
        else { throw SubDLError.response }
        let data = try await fetch(url, limit: 4 * 1024 * 1024)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rows = root["subtitles"] as? [[String: Any]]
        else { throw SubDLError.response }
        let wanted = language.lowercased().prefix(2)
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let raw = row["url"] as? String, let url = URL(string: raw),
                url.scheme == "https", seen.insert(raw).inserted
            else { return nil }
            let lang = (row["lang"] as? String ?? "").lowercased()
            guard lang.hasPrefix(wanted) else { return nil }
            // The row id is a bare number ("14276462"); the track must read as a language.
            let languageName = Locale.current.localizedString(forLanguageCode: lang) ?? lang
            let name = "\(languageName.prefix(1).uppercased() + languageName.dropFirst()) (OpenSubtitles v3)"
            return SubDLSubtitle(
                id: raw, name: name, language: lang, url: url, season: season, episode: episode)
        }
    }

    public func download(_ subtitle: SubDLSubtitle) async throws -> URL {
        let data = try await fetch(subtitle.url, limit: 8 * 1024 * 1024)
        guard !data.isEmpty,
            let text = SubDLClient.decode(data, language: subtitle.language),
            text.contains("-->")
        else { throw SubDLError.archive }
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "VesperOpenSubtitles", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: UUID().uuidString).appendingPathExtension("srt")
        try Task.checkCancellation()
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://app.strem.io/", forHTTPHeaderField: "Referer")
        let (data, response) = try await transport.data(
            for: request, operation: .subdl, byteLimit: limit)
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else {
            throw SubDLError.rejected(response.statusCode)
        }
        return data
    }
}
