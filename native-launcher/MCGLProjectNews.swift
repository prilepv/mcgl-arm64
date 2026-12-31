import Foundation
import ImageIO

extension MCGLNewsSource {
    var allNews: URL {
        self == .vk ? URL(string: "https://vk.ru/projectgalaxy")! : MCGLProjectNews.allNews
    }
}

struct MCGLProjectNews {
    struct VKTrack {
        let title: String
        let artist: String
        let duration: Int?
        let stream: URL?
    }

    struct VKPost {
        let id: Int
        let heading: String?
        let body: String
        let photos: [URL]
        let thumbnail: URL?
        let tracks: [VKTrack]
        let commentCount: Int
    }

    struct VKDetail {
        struct Comment {
            let author: String
            let text: String
        }
        let heading: String?
        let comments: [Comment]
    }

    let title: String?
    let date: String?
    let text: String
    let link: URL?
    let symbol: String
    var vkPost: VKPost? = nil

    static let allNews = URL(string: "https://forum.minecraft-galaxy.ru/lastevents/")!
    private static let forum = "forum.minecraft-galaxy.ru"
    private static let vkOwner = -23775954
    private static let vkWall = URL(string: "https://vk.ru/wall\(vkOwner)")!
    private static let compactWall = URL(string: "https://vk.ru/wall\(vkOwner)?offset=0")!
    private static let forumLimit = 128 * 1024
    private static let vkLimit = 2 * 1024 * 1024
    private static let extendedWallLimit = 4 * 1024 * 1024
    private static let vkAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    // One cancellation covers all attempts. Only touch this state on the main queue.
    final class FeedRequest {
        fileprivate var task: URLSessionDataTask?
        func cancel() {
            task?.cancel()
            task = nil
        }
    }

    static func feedURLs(_ source: MCGLNewsSource, count: Int) -> [URL] {
        guard source == .vk else { return [source.allNews] }
        // The community landing page may contain only group metadata. The compact
        // wall returns ten posts, even when VK receives a larger offset.
        return count <= 10 ? [compactWall, vkWall, source.allNews] : [vkWall, compactWall, source.allNews]
    }

    static func fetch(_ source: MCGLNewsSource, count: Int = MCGLLauncherPreferences.defaultNewsCount,
                      completion: @escaping ([MCGLProjectNews]) -> Void) -> FeedRequest {
        let request = FeedRequest()
        let urls = feedURLs(source, count: count)
        func load(_ index: Int) {
            let url = urls[index]
            request.task = fetchData(url, agent: source == .vk ? vkAgent : "Minecraft-Launcher 2.0",
                                     limit: source == .vk ? extendedWallLimit : forumLimit,
                                     mimePrefix: "text/html", accepts: { address in
                source == .vk ? isVKPage(address, path: url.path) : address.host == forum && address.path == url.path
            }) { data in
                let items = data.map { source == .vk ? parseVK($0, count: count) : parse($0, count: count) } ?? []
                DispatchQueue.main.async {
                    guard request.task != nil else { return }
                    request.task = nil
                    if items.isEmpty && index + 1 < urls.count {
                        load(index + 1)
                    } else {
                        completion(items)
                    }
                }
            }
        }
        load(0)
        return request
    }

    static func fetchVKDetail(_ post: VKPost, completion: @escaping (VKDetail?) -> Void) -> URLSessionDataTask {
        let path = "/wall\(vkOwner)_\(post.id)"
        return fetchData(URL(string: "https://vk.ru\(path)")!, agent: vkAgent, limit: vkLimit,
                         mimePrefix: "text/html", accepts: { isVKPage($0, path: path) }) { data in
            let detail = data.flatMap { parseVKDetail($0, postID: post.id) }
            DispatchQueue.main.async { completion(detail) }
        }
    }

    static func fetchVKPhoto(_ url: URL, thumbnail: Bool = false, completion: @escaping (CGImage?) -> Void) -> URLSessionDataTask {
        fetchData(url, agent: vkAgent, limit: (thumbnail ? 512 : 6 * 1024) * 1024,
                  mimePrefix: "image/", accepts: isVKPhoto) { data in
            let image = data
                .flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                .flatMap {
                    CGImageSourceCreateThumbnailAtIndex($0, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: thumbnail ? 96 : 1600
                    ] as CFDictionary)
                }
            DispatchQueue.main.async { completion(image) }
        }
    }

    private static func fetchData(_ url: URL, agent: String, limit: Int, mimePrefix: String,
                                  accepts: @escaping (URL) -> Bool, completion: @escaping (Data?) -> Void) -> URLSessionDataTask {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 15
        let reply = NewsReply(limit: limit, mimePrefix: mimePrefix, accepts: accepts, completion: completion)
        let session = URLSession(configuration: configuration, delegate: reply, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        return task
    }

    private final class NewsReply: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let limit: Int
        let mimePrefix: String
        let acceptsURL: (URL) -> Bool
        let completion: (Data?) -> Void
        private var bytes = Data()

        init(limit: Int, mimePrefix: String, accepts: @escaping (URL) -> Bool, completion: @escaping (Data?) -> Void) {
            self.limit = limit
            self.mimePrefix = mimePrefix
            self.acceptsURL = accepts
            self.completion = completion
        }

        private func accepts(_ url: URL?) -> Bool {
            guard let url, isHTTPS(url) else { return false }
            return acceptsURL(url)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(accepts(request.url) ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let accepted = (response as? HTTPURLResponse)?.statusCode == 200 && accepts(response.url)
                && response.mimeType?.hasPrefix(mimePrefix) == true && response.expectedContentLength <= limit
            completionHandler(accepted ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard chunk.count <= limit - bytes.count else { dataTask.cancel(); return }
            bytes.append(chunk)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            completion(error == nil ? bytes : nil)
        }
    }

    private static func isHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil
    }

    private static func isVKPage(_ url: URL, path: String) -> Bool {
        (url.host == "vk.ru" || url.host == "vk.com") && url.path == path
    }

    private static func isVKPhoto(_ url: URL) -> Bool {
        guard isHTTPS(url), let host = url.host else { return false }
        return host.hasSuffix(".userapi.com") || host.hasSuffix(".vkuserphoto.ru") || host.hasSuffix(".vk-cdn.net")
    }

    static func parseVK(_ data: Data, count: Int = MCGLLauncherPreferences.defaultNewsCount) -> [MCGLProjectNews] {
        guard data.count <= extendedWallLimit,
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251) else { return [] }
        if let payload = matches(
                #"<script\b[^>]*>\s*window\.cur\.apiPrefetchCache\s*=\s*(\[.*?\])\s*;\s*(?:window\.apiPrefetchReadyResolve\s*\(\s*\)\s*;?\s*)?</script>"#,
                in: html).first?.first,
           let entries = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [[String: Any]] {
            let posts = entries.filter { $0["method"] as? String == "wall.get" }.flatMap { entry in
                (entry["response"] as? [String: Any])?["items"] as? [Any] ?? []
            }
            let items = vkItems(posts, count: count)
            if !items.isEmpty { return items }
        }
        // On the public wall archive the same post data is in the HTML widget's JSON attribute.
        let posts = matches(#"data-exec="(\{&quot;PostContentContainer[^"]*)""#, in: html).compactMap { fields -> [String: Any]? in
            guard let root = try? JSONSerialization.jsonObject(with: Data(decodeEntities(fields[0]).utf8)) as? [String: Any],
                  let widget = root["PostContentContainer/init"] as? [String: Any] else { return nil }
            return widget["item"] as? [String: Any]
        }
        return vkItems(posts, count: count)
    }

    private static func vkItems(_ posts: [Any], count: Int) -> [MCGLProjectNews] {
        guard MCGLLauncherPreferences.newsCountRange.contains(count) else { return [] }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(identifier: "Europe/Moscow")
        date.dateFormat = "yyyy-MM-dd"
        var seen = Set<Int>()
        var result: [MCGLProjectNews] = []
        // VK puts a pinned entry first, even if it is weeks old.
        let ordered = posts.compactMap { $0 as? [String: Any] }.sorted {
            ($0["date"] as? Int ?? 0) > ($1["date"] as? Int ?? 0)
        }
        for post in ordered {
            guard post["owner_id"] as? Int == vkOwner, post["from_id"] as? Int == vkOwner,
                  post["post_type"] as? String == "post", post["marked_as_ads"] as? Int != 1,
                  let id = post["id"] as? Int, id > 0, !seen.contains(id),
                  let timestamp = post["date"] as? Int, timestamp > 0,
                  let link = URL(string: "https://vk.ru/wall\(vkOwner)_\(id)") else { continue }
            let body = String((post["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(16000))
            let text = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let attached = post["attachments"] as? [[String: Any]] ?? []
            let attachments = attached.compactMap { $0["type"] as? String }
            guard !text.isEmpty || !attachments.isEmpty else { continue }
            let summary: String
            let symbol: String
            if !text.isEmpty {
                summary = String(text.prefix(2200))
                symbol = "newspaper"
            } else if attachments.contains("video") || attachments.contains("clip") {
                summary = "Видео из сообщества"
                symbol = "video"
            } else if attachments.contains("photo") {
                summary = attachments.contains("audio") ? "Фото и аудио из сообщества" : "Фото из сообщества"
                symbol = "photo"
            } else {
                summary = "Публикация с вложениями"
                symbol = "paperclip"
            }
            let photoAttachments = attached.filter { $0["type"] as? String == "photo" }
            let photos = photoAttachments.compactMap { vkPhoto($0, maximumSize: 1600) }
            let firstPhoto = photoAttachments.first { vkPhoto($0, maximumSize: 1600) != nil }
            let thumbnail = firstPhoto.flatMap { vkPhoto($0, maximumSize: 240) } ?? photos.first
            let tracks = attached.filter { $0["type"] as? String == "audio" }.compactMap(vkTrack)
            let heading = body.split(whereSeparator: \.isNewline).first.flatMap { line -> String? in
                let text = line.trimmingCharacters(in: .whitespaces)
                return text.count <= 110 ? text : nil
            }
            let comments = (post["comments"] as? [String: Any])?["count"] as? Int ?? 0
            let detail = VKPost(id: id, heading: heading, body: body, photos: Array(photos.prefix(10)),
                                thumbnail: thumbnail, tracks: Array(tracks.prefix(10)), commentCount: max(0, comments))
            result.append(MCGLProjectNews(title: nil, date: date.string(from: Date(timeIntervalSince1970: Double(timestamp))),
                                          text: summary, link: link, symbol: symbol, vkPost: detail))
            seen.insert(id)
            if result.count == count { return result }
        }
        return result
    }

    private static func vkPhoto(_ attachment: [String: Any], maximumSize: Int) -> URL? {
        let photo = attachment["photo"] as? [String: Any]
        let sizes = photo?["sizes"] as? [[String: Any]] ?? []
        return sizes.compactMap { image -> (size: Int, url: URL)? in
            guard let width = image["width"] as? Int, width > 0,
                  let height = image["height"] as? Int, height > 0,
                  max(width, height) <= maximumSize,
                  let raw = image["url"] as? String, let url = URL(string: raw), isVKPhoto(url) else { return nil }
            return (max(width, height), url)
        }.max(by: { $0.size < $1.size })?.url
    }

    private static func vkTrack(_ attachment: [String: Any]) -> VKTrack? {
        guard let track = attachment["audio"] as? [String: Any], let name = track["title"] as? String else { return nil }
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        guard !title.isEmpty else { return nil }
        let artist = String((track["artist"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        let duration = (track["duration"] as? Int).flatMap { (1...86400).contains($0) ? $0 : nil }
        let stream = (track["url"] as? String).flatMap { URL(string: $0) }.flatMap { url -> URL? in
            guard isHTTPS(url), let host = url.host, host.hasSuffix(".vkuseraudio.net") || host.hasSuffix(".vkuseraudio.ru"),
                  url.pathExtension.lowercased() == "mp3", url.lastPathComponent != "audio_api_unavailable.mp3" else { return nil }
            return url
        }
        return VKTrack(title: title, artist: artist, duration: duration, stream: stream)
    }

    static func parseVKDetail(_ data: Data, postID: Int) -> VKDetail? {
        guard data.count <= vkLimit,
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251),
              html.contains("id=\"post\(vkOwner)_\(postID)\"") else { return nil }
        let heading = matches(#"<title>(.*?)\s+\|\s+Project Galaxy\b"#, in: html)
            .first?.first.map { String(plainText($0).prefix(110)) }
        guard let start = html.range(of: "id=\"replies\(vkOwner)_\(postID)\"") else {
            return VKDetail(heading: heading, comments: [])
        }
        let replies = String(html[start.upperBound...])
        let blocks = matches(#"<div\s+class="reply_author"[^>]*>(.*?)(?=<div\s+class="reply_author"|\z)"#, in: replies)
        let comments = blocks.compactMap { fields -> VKDetail.Comment? in
            guard let author = matches(#"<a\b[^>]*>(.*?)</a>"#, in: fields[0]).first?.first,
                  let body = matches(#"<div\s+class="wall_reply_text"[^>]*>(.*?)</div>"#, in: fields[0]).first?.first else { return nil }
            let name = plainText(author), text = plainText(body)
            guard !name.isEmpty, !text.isEmpty else { return nil }
            return VKDetail.Comment(author: String(name.prefix(100)), text: text)
        }
        return VKDetail(heading: heading, comments: Array(comments.prefix(5)))
    }

    static func parse(_ data: Data, count: Int = MCGLLauncherPreferences.defaultNewsCount) -> [MCGLProjectNews] {
        guard MCGLLauncherPreferences.newsCountRange.contains(count), data.count <= forumLimit,
              let html = String(data: data, encoding: .utf8) else { return [] }
        let updates = matches(
            #"<div\s+class=['"]frame['"]\s*>\s*<div[^>]*>\s*([0-9]{4}-[0-9]{2}-[0-9]{2})\s+\d\d:\d\d:\d\d\s*</div>\s*<div\s+id=['"]text-\d+['"]\s*>\s*<table[^>]*>\s*<tr[^>]*>\s*<td[^>]*>(.*?)</td>\s*<td[^>]*>(.*?)</td>\s*(?:</tr>\s*)?</table>"#,
            in: html).compactMap { fields -> MCGLProjectNews? in
                let text = plainText(fields[2])
                guard !text.isEmpty else { return nil }
                let symbol = fields[1].contains("/twits/3.png") ? "gift" : "megaphone"
                return MCGLProjectNews(title: nil, date: fields[0], text: text, link: nil, symbol: symbol)
            }
        return Array(updates.prefix(count))
    }

    private static func matches(_ pattern: String, in value: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let text = value as NSString
        return regex.matches(in: value, range: NSRange(location: 0, length: text.length)).map { match in
            (1..<match.numberOfRanges).map { text.substring(with: match.range(at: $0)) }
        }
    }

    private static func plainText(_ html: String) -> String {
        let text = html.replacingOccurrences(of: #"<br\s*/?\s*>"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        return String(decodeEntities(text).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(2200))
    }

    private static func decodeEntities(_ value: String) -> String {
        var text = value
        let entities = ["&nbsp;": " ", "&#160;": " ", "&quot;": "\"", "&#39;": "'",
                        "&laquo;": "«", "&raquo;": "»", "&mdash;": "—", "&ndash;": "–",
                        "&lt;": "<", "&gt;": ">"]
        for (entity, replacement) in entities { text = text.replacingOccurrences(of: entity, with: replacement) }
        let decoded = NSMutableString(string: text)
        let numeric = try! NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|[0-9]+);"#)
        for match in numeric.matches(in: text, range: NSRange(location: 0, length: decoded.length)).reversed() {
            let value = decoded.substring(with: match.range(at: 1))
            if let code = value.hasPrefix("x") ? UInt32(value.dropFirst(), radix: 16) : UInt32(value),
               let scalar = Unicode.Scalar(code) {
                decoded.replaceCharacters(in: match.range, with: String(scalar))
            }
        }
        return (decoded as String).replacingOccurrences(of: "&amp;", with: "&")
    }
}
