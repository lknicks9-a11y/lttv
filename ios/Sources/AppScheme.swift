import Foundation
import WebKit

/// Serves LTTV's web UI from the app (lttv://app/…) and plays the part of the computer helper for it:
///  - GET /api/caps   → what this "helper" can do (fetch anything; no ffmpeg).
///  - GET /api/fetch  → a playlist, guide or stream fetched by the app (no browser limits: plain http, any
///                      server, the provider's headers), streamed back. HLS playlists are rewritten so every
///                      segment also comes through here; .gz guides are unpacked.
///  - GET /api/probe  → what kind of stream an address is (HLS / MPEG-TS / a file).
/// Same address as the page, so the web UI reads it all like on a computer.
final class AppScheme: NSObject, WKURLSchemeHandler, URLSessionDataDelegate {
    static let scheme = "lttv"
    private let root = Bundle.main.url(forResource: "www", withExtension: nil)!
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 24 * 3600
        c.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()
    private static let userAgent = "Mozilla/5.0 (LTTV/1.0 iPhone) AppleWebKit/605.1.15 (KHTML, like Gecko)"

    private enum Mode { case pass, hls, gunzipAuto, probe }
    private final class Job {
        let page: WKURLSchemeTask
        let mode: Mode
        let target: URL
        let headers: [String: String]
        var stopped = false
        var answered = false
        var buffer = Data()
        var status = 200
        var contentType = ""
        var gzip: Bool?
        init(page: WKURLSchemeTask, mode: Mode, target: URL, headers: [String: String]) {
            self.page = page; self.mode = mode; self.target = target; self.headers = headers
        }
    }
    private var jobs: [Int: Job] = [:]
    /// Page requests still open (WebKit keeps each alive until it's finished or stopped).
    private var open = Set<ObjectIdentifier>()

    // MARK: WKURLSchemeHandler

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        open.insert(ObjectIdentifier(task))
        guard let url = task.request.url else { return fail(task, 400, "Bad request") }
        let path = url.path.isEmpty ? "/" : url.path
        if path.hasPrefix("/api/") { return api(task, path: path, url: url) }
        file(task, path: path)
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        open.remove(ObjectIdentifier(task))
        for (id, job) in jobs where job.page === task {
            job.stopped = true
            jobs[id] = nil
            session.getAllTasks { all in all.first { $0.taskIdentifier == id }?.cancel() }
        }
    }

    // MARK: files

    private func file(_ task: WKURLSchemeTask, path: String) {
        var rel = path.removingPercentEncoding ?? path
        if rel == "/" { rel = "/index.html" }
        let f = root.appendingPathComponent(String(rel.dropFirst())).standardizedFileURL
        guard f.path.hasPrefix(root.standardizedFileURL.path), let data = try? Data(contentsOf: f) else {
            return fail(task, 404, "Not found")
        }
        respond(task, status: 200, type: mime(f.pathExtension), body: data)
    }

    private func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "webmanifest": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "mp3": return "audio/mpeg"
        default: return "application/octet-stream"
        }
    }

    // MARK: helper API

    private func api(_ task: WKURLSchemeTask, path: String, url: URL) {
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func p(_ k: String) -> String? { q.first { $0.name == k }?.value }
        switch path {
        case "/api/caps":
            return json(task, 200, ["proxy": true, "ffmpeg": false, "version": "ios", "platform": "ios"])
        case "/api/fetch", "/api/probe":
            guard let raw = p("url"), let target = URL(string: raw), ["http", "https"].contains(target.scheme?.lowercased() ?? "") else {
                return json(task, 400, ["error": "Missing or invalid url"])
            }
            var headers: [String: String] = [:]
            if let h = p("h"), let d = h.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] { headers = o }
            let mode: Mode = path == "/api/probe" ? .probe : p("mode") == "hls" ? .hls : p("gunzip") == "auto" ? .gunzipAuto : .pass
            var r = URLRequest(url: target)
            r.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            r.setValue("*/*", forHTTPHeaderField: "Accept")
            for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
            if mode == .probe { r.setValue("bytes=0-4095", forHTTPHeaderField: "Range") }
            else if let range = task.request.value(forHTTPHeaderField: "Range") { r.setValue(range, forHTTPHeaderField: "Range") }
            let t = session.dataTask(with: r)
            jobs[t.taskIdentifier] = Job(page: task, mode: mode, target: target, headers: headers)
            t.resume()
        default:
            json(task, 404, ["error": "Not available on iPhone"])
        }
    }

    // MARK: URLSessionDataDelegate (main queue)

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let job = jobs[dataTask.taskIdentifier], !job.stopped else { return completionHandler(.cancel) }
        let http = response as? HTTPURLResponse
        job.status = http?.statusCode ?? 200
        job.contentType = (http?.value(forHTTPHeaderField: "Content-Type")) ?? ""
        if job.mode == .probe { return completionHandler(.allow) }
        if !(200..<300).contains(job.status) {
            let st = job.status
            let out = st == 404 ? 404 : (st == 401 || st == 403) ? st : 502
            json(job.page, out, ["error": "The source server answered \(st)", "status": st])
            job.answered = true
            jobs[dataTask.taskIdentifier] = nil
            return completionHandler(.cancel)
        }
        if job.mode == .pass {
            var h = baseHeaders(job.contentType.isEmpty ? "application/octet-stream" : job.contentType)
            if job.status == 206, let cr = http?.value(forHTTPHeaderField: "Content-Range") { h["Content-Range"] = cr }
            if let len = http?.value(forHTTPHeaderField: "Content-Length"), http?.value(forHTTPHeaderField: "Content-Encoding") == nil { h["Content-Length"] = len }
            send(job, HTTPURLResponse(url: job.page.request.url!, statusCode: job.status, httpVersion: "HTTP/1.1", headerFields: h)!)
            job.answered = true
        }
        completionHandler(.allow)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let job = jobs[dataTask.taskIdentifier], !job.stopped else { return }
        switch job.mode {
        case .pass:
            guard alive(job) else { return }
            job.page.didReceive(data)
        case .hls:
            job.buffer.append(data)
        case .probe:
            job.buffer.append(data)
            if job.buffer.count >= 512 { dataTask.cancel() }
        case .gunzipAuto:
            if job.gzip == nil {
                job.buffer.append(data)
                guard job.buffer.count >= 2 else { return }
                job.gzip = job.buffer[job.buffer.startIndex] == 0x1f && job.buffer[job.buffer.startIndex + 1] == 0x8b
                if job.gzip == false {
                    // Not compressed: pass it through as it comes.
                    send(job, HTTPURLResponse(url: job.page.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: baseHeaders(job.contentType.isEmpty ? "application/octet-stream" : job.contentType))!)
                    job.answered = true
                    if alive(job) { job.page.didReceive(job.buffer) }
                    job.buffer = Data()
                }
            } else if job.gzip == true {
                job.buffer.append(data)
            } else if alive(job) {
                job.page.didReceive(data)
            }
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let job = jobs.removeValue(forKey: task.taskIdentifier), !job.stopped else { return }
        if job.mode == .probe {
            return json(job.page, 200, ["kind": kind(job.buffer, job.contentType), "contentType": job.contentType, "status": job.status])
        }
        if let error, (error as NSError).code != NSURLErrorCancelled {
            if !job.answered { return json(job.page, 502, ["error": describe(error)]) }
            if alive(job) { open.remove(ObjectIdentifier(job.page)); job.page.didFailWithError(error) }
            return
        }
        switch job.mode {
        case .hls:
            let text = String(decoding: job.buffer, as: UTF8.self)
            let finalURL = task.response?.url ?? job.target
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                respond(job.page, status: 200, type: "application/vnd.apple.mpegurl", body: Data(rewriteM3u8(text, base: finalURL, headers: job.headers).utf8))
            } else {
                respond(job.page, status: 200, type: job.contentType.isEmpty ? "application/octet-stream" : job.contentType, body: job.buffer)
            }
            return
        case .gunzipAuto where job.gzip != false:
            if job.gzip == true, let out = gunzip(job.buffer) {
                var h = baseHeaders("text/plain; charset=utf-8")
                h["X-Lttv-Gunzipped"] = "1"
                send(job, HTTPURLResponse(url: job.page.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: h)!)
                if alive(job) { job.page.didReceive(out) }
            } else if !job.answered {
                respond(job.page, status: 200, type: "application/octet-stream", body: job.buffer)
                return
            }
        default:
            break
        }
        if alive(job) { finish(job.page) }
    }

    // MARK: helpers

    private func alive(_ job: Job) -> Bool { !job.stopped && open.contains(ObjectIdentifier(job.page)) }

    private func finish(_ task: WKURLSchemeTask) {
        guard open.remove(ObjectIdentifier(task)) != nil else { return }
        task.didFinish()
    }

    private func send(_ job: Job, _ r: URLResponse) {
        guard alive(job) else { return }
        job.page.didReceive(r)
    }

    private func baseHeaders(_ type: String) -> [String: String] {
        ["Content-Type": type, "Cache-Control": "no-store", "Access-Control-Allow-Origin": "*"]
    }

    private func respond(_ task: WKURLSchemeTask, status: Int, type: String, body: Data) {
        guard open.contains(ObjectIdentifier(task)) else { return }
        var h = baseHeaders(type)
        h["Content-Length"] = String(body.count)
        task.didReceive(HTTPURLResponse(url: task.request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: h)!)
        task.didReceive(body)
        finish(task)
    }

    private func json(_ task: WKURLSchemeTask, _ status: Int, _ obj: [String: Any]) {
        let d = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        respond(task, status: status, type: "application/json", body: d)
    }

    private func fail(_ task: WKURLSchemeTask, _ status: Int, _ msg: String) {
        respond(task, status: status, type: "text/plain; charset=utf-8", body: Data(msg.utf8))
    }

    private func describe(_ e: Error) -> String {
        switch (e as NSError).code {
        case NSURLErrorTimedOut: return "The source server did not respond in time."
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "The server name could not be found (DNS). Check the URL and your internet connection."
        case NSURLErrorCannotConnectToHost: return "The source server refused the connection."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate: return "Secure connection failed (certificate problem on the source server)."
        case NSURLErrorNotConnectedToInternet: return "This iPhone isn’t connected to the internet."
        default: return "Could not reach the source server."
        }
    }

    private func kind(_ b: Data, _ ctype: String) -> String {
        let bytes = [UInt8](b.prefix(200))
        let head = String(decoding: bytes.prefix(16), as: UTF8.self)
        if head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") || ctype.lowercased().contains("mpegurl") { return "hls" }
        if let f = bytes.first, f == 0x47, bytes.count < 189 || bytes[188] == 0x47 { return "ts" }
        if ctype.lowercased().contains("video/mp2t") { return "ts" }
        if ctype.range(of: "video/(mp4|webm)|audio/", options: .regularExpression) != nil { return "progressive" }
        if bytes.count >= 8, String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" { return "progressive" }
        return "unknown"
    }

    /// Every address in an HLS playlist goes through /api/fetch too (same as the computer helper).
    private func rewriteM3u8(_ text: String, base: URL, headers: [String: String]) -> String {
        func proxied(_ u: String) -> String {
            let abs = URL(string: u, relativeTo: base)?.absoluteURL.absoluteString ?? u
            var c = URLComponents()
            c.path = "/api/fetch"
            var items = [URLQueryItem(name: "url", value: abs), URLQueryItem(name: "mode", value: "hls")]
            if !headers.isEmpty, let d = try? JSONSerialization.data(withJSONObject: headers), let s = String(data: d, encoding: .utf8) {
                items.append(URLQueryItem(name: "h", value: s))
            }
            c.queryItems = items
            // "+" in a query means a space to most servers: spell it out.
            return (c.string ?? abs).replacingOccurrences(of: "+", with: "%2B")
        }
        let uri = try! NSRegularExpression(pattern: "URI=\"([^\"]+)\"")
        return text.components(separatedBy: .newlines).map { line -> String in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return line }
            if t.hasPrefix("#") {
                let ns = line as NSString
                var out = line
                for m in uri.matches(in: line, range: NSRange(location: 0, length: ns.length)).reversed() {
                    let u = ns.substring(with: m.range(at: 1))
                    out = (out as NSString).replacingCharacters(in: m.range, with: "URI=\"\(proxied(u))\"")
                }
                return out
            }
            return proxied(t)
        }.joined(separator: "\n")
    }

    /// .gz guide files: the gzip wrapper is removed and the deflate data unpacked.
    private func gunzip(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flags = b[3]
        var i = 10
        if flags & 0x04 != 0 { guard i + 2 <= b.count else { return nil }; i += 2 + Int(b[i]) + Int(b[i + 1]) << 8 }
        if flags & 0x08 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 }
        if flags & 0x10 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 }
        if flags & 0x02 != 0 { i += 2 }
        guard i < b.count - 8 else { return nil }
        let raw = Data(b[i..<(b.count - 8)])
        return try? (raw as NSData).decompressed(using: .zlib) as Data
    }
}
