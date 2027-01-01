import Bridge
import Foundation

/// Only construct the public oEmbed request from a validated handle and integer ID.
/// The model's URL is never followed or embedded as HTML in the UI.
struct XReference: Sendable {
    let handle: String
    let id: UInt64
    var url: String { "https://x.com/\(handle)/status/\(id)" }

    private init(handle: String, id: UInt64) {
        self.handle = handle
        self.id = id
    }

    static func parse(_ body: String) -> [Self] {
        let pattern = #"(?m)^[ \t]*(?:[-*] )?https://(?:x|twitter)\.com/([A-Za-z0-9_]{1,15})/status/([1-9][0-9]{14,18})[ \t]*\r?$"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = body as NSString
        var ids = Set<UInt64>()
        var found: [Self] = []
        for match in expression.matches(in: body, range: NSRange(location: 0, length: source.length)) {
            guard let id = UInt64(source.substring(with: match.range(at: 2))), id <= Int64.max,
                  ids.insert(id).inserted else { continue }
            found.append(Self(handle: source.substring(with: match.range(at: 1)), id: id))
            if found.count == XQuery.limit { break }
        }
        return found
    }

    func fetch() throws -> XPost {
        var target = URLComponents()
        target.scheme = "https"
        target.host = "publish.x.com"
        target.path = "/oembed"
        target.queryItems = [URLQueryItem(name: "url", value: url), URLQueryItem(name: "omit_script", value: "true"),
                             URLQueryItem(name: "dnt", value: "true"), URLQueryItem(name: "lang", value: "en")]
        guard let endpoint = target.url else { throw Failure.invalid }
        return try verify(RestrictedGET.request(URLRequest(url: endpoint)))
    }

    /// Public post IDs encode UTC milliseconds. Check the day independently
    /// against X's own English permalink, including its handle and status ID.
    func verify(_ payload: Object) throws -> XPost {
        guard ["X", "Twitter"].contains(payload["provider_name"] as? String ?? ""),
              payload["type"] as? String == "rich", let raw = payload["url"] as? String,
              let author = payload["author_url"] as? String, let html = payload["html"] as? String,
              html.utf8.count <= 65_536, let verified = Self.parse(raw).first,
              verified.id == id, verified.handle.lowercased() == handle.lowercased(),
              raw == verified.url || raw == "https://twitter.com/\(verified.handle)/status/\(id)",
              ["https://x.com/\(handle)", "https://twitter.com/\(handle)"].map({ $0.lowercased() }).contains(author.lowercased())
        else { throw Failure.invalid }
        let ms = (id >> 22) + 1_288_834_974_657
        let time = Date(timeIntervalSince1970: Double(ms) / 1000)
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "MMMM d, yyyy"
        // Quoted/reposted content can describe a different original post.
        let parts = html.components(separatedBy: "</p>")
        guard parts.count == 2, let start = parts[0].range(of: #"<p(?:\s[^>]*)?>"#, options: .regularExpression),
              let link = parts[1].range(of: #"<a href="https://(?:x|twitter)\.com/[A-Za-z0-9_]{1,15}/status/[0-9]+(?:\?[^"]*)?">[^<>]+</a>\s*</blockquote>\s*$"#,
                                        options: .regularExpression) else { throw Failure.invalid }
        let anchor = parts[1][link]
        let href = anchor.dropFirst(9).prefix { $0 != "\"" && $0 != "?" }.lowercased()
        guard href == url.lowercased() || href == "https://twitter.com/\(handle.lowercased())/status/\(id)",
              anchor.contains(">" + day.string(from: time) + "</a>") else { throw Failure.invalid }
        let body = String(parts[0][start.upperBound...])
        let stripped = body.replacingOccurrences(of: #"<br\s*/?>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"</?a(?:\s[^>]*)?>"#, with: "", options: .regularExpression)
        guard !stripped.contains("<"), !stripped.contains(">") else { throw Failure.invalid }
        let text = Self.decode(stripped).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty, text.range(of: #"(?i)(?:xai-[a-z0-9_-]{12,}|eyJ[\w-]+\.[\w-]+\.)"#,
                                      options: .regularExpression) == nil else { throw Failure.invalid }
        try Material.validateText(text)
        let stamp = ISO8601DateFormatter().string(from: time)
        return XPost(url: url, author: verified.handle, timestamp: stamp, excerpt: text)
    }

    private static func decode(_ value: String) -> String {
        let entities = ["amp": "&", "quot": "\"", "lt": "<", "gt": ">", "apos": "'", "nbsp": " "]
        var text = ""
        var rest = value[...]
        while let i = rest.firstIndex(of: "&") {
            text += rest[..<i]
            rest = rest[rest.index(after: i)...]
            guard let j = rest.prefix(12).firstIndex(of: ";") else { text += "&"; continue }
            let token = String(rest[..<j])
            rest = rest[rest.index(after: j)...]
            let hex = token.hasPrefix("#x") || token.hasPrefix("#X")
            if let entity = entities[token] { text += entity }
            else if token.hasPrefix("#"), let value = UInt32(token.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                    let scalar = UnicodeScalar(value) { text.unicodeScalars.append(scalar) }
            else { text += "&" + token + ";" }
        }
        return text + rest
    }
}

package struct XPost: Codable, Sendable {
    package let url: String
    package let author: String
    package let timestamp: String
    package let excerpt: String
}
