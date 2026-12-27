import Foundation

/// Signs in to Wi-Fi that shows a login page before it lets anything through.
public struct Portal {
    public enum State: Equatable { case online, needsLogin, offline }
    public enum Failure: Error, Equatable {
        case noForm
        case unknownHost(String)
        case refused
    }
    struct Form: Equatable {
        var action: URL
        var fields: [(String, String)]
        var userField: String
        var passwordField: String
        static func == (a: Form, b: Form) -> Bool {
            a.action == b.action && a.userField == b.userField && a.passwordField == b.passwordField && a.fields.elementsEqual(b.fields, by: ==)
        }
    }

    /// The page macOS itself uses to notice a login page.
    public var probe = URL(string: "http://captive.apple.com/hotspot-detect.html")!
    /// The password is only ever sent to these hosts, whatever page turns up.
    public var trustedHosts: Set<String>
    private let web = Web()

    public init(trustedHosts: Set<String>) { self.trustedHosts = trustedHosts }

    public func state() -> State {
        guard let page = web.fetch(URLRequest(url: probe, timeoutInterval: 8)) else { return .offline }
        return page.status == 200 && page.body.contains("Success") ? .online : .needsLogin
    }

    public func signIn(user: String, password: String) throws {
        guard let (form, page) = try findForm() else { throw Failure.noForm }
        for url in [page, form.action] where !trustedHosts.contains(url.host() ?? "") { throw Failure.unknownHost(url.host() ?? "?") }
        var request = URLRequest(url: form.action, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(page.absoluteString, forHTTPHeaderField: "Referer")
        let fields = form.fields + [(form.userField, user), (form.passwordField, password)]
        request.httpBody = fields.map { "\(Self.encode($0))=\(Self.encode($1))" }.joined(separator: "&").data(using: .utf8)
        _ = web.fetch(request)
        for _ in 0..<5 {
            if state() == .online { return }
            Thread.sleep(forTimeInterval: 1)
        }
        throw Failure.refused
    }

    /// Follows redirects by hand, because login pages also redirect with
    /// scripts and meta tags that URLSession doesn't know about.
    func findForm() throws -> (Form, URL)? {
        var url = probe
        for _ in 0..<8 {
            guard let page = web.fetch(URLRequest(url: url, timeoutInterval: 10)) else { return nil }
            if let form = Self.form(in: page.body, at: url) { return (form, url) }
            guard let next = page.location ?? Self.redirect(in: page.body), let target = URL(string: next, relativeTo: url)?.absoluteURL else { return nil }
            url = target
        }
        return nil
    }

    static func redirect(in html: String) -> String? {
        let patterns = [
            #"<LoginURL>\s*(?:<!\[CDATA\[)?([^<\]\s]+)"#,
            #"http-equiv=["']?refresh["']?[^>]*url=["']?([^"'>\s]+)"#,
            #"location(?:\.href)?\s*=\s*["']([^"']+)["']"#,
            #"location\.(?:replace|assign)\(\s*["']([^"']+)["']"#,
        ]
        return patterns.lazy.compactMap { matches($0, in: html).first?[1] }.first.map(decode)
    }

    static func form(in html: String, at page: URL) -> Form? {
        for match in matches(#"<form\b([^>]*)>(.*?)</form>"#, in: html) {
            var fields: [(String, String)] = [], user: String?, password: String?
            for tag in matches(#"<(?:input|button)\b([^>]*)>"#, in: match[2]) {
                let attributes = attributes(tag[1])
                guard let name = attributes["name"], !name.isEmpty else { continue }
                let value = attributes["value"] ?? ""
                switch attributes["type"]?.lowercased() ?? "text" {
                case "password": password = password ?? name
                case "text", "email", "tel", "number": if user == nil { user = name } else { fields.append((name, value)) }
                case "checkbox": fields.append((name, value.isEmpty ? "on" : value))
                case "button", "reset", "image", "file", "radio": continue
                default: fields.append((name, value))
                }
            }
            guard let user, let password else { continue }
            let action = attributes(match[1])["action"] ?? ""
            guard let target = action.isEmpty ? page : URL(string: action, relativeTo: page)?.absoluteURL else { continue }
            return Form(action: target, fields: fields, userField: user, passwordField: password)
        }
        return nil
    }

    private static func attributes(_ tag: String) -> [String: String] {
        var found: [String: String] = [:]
        for match in matches(#"([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, in: tag) {
            found[match[1].lowercased()] = decode(match[2] + match[3] + match[4])
        }
        return found
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        let regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    private static func decode(_ text: String) -> String {
        [("&quot;", "\""), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    private static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.intersection(.init(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128))).union(.init(charactersIn: "-._~")))!
    }
}

private final class Web: NSObject, URLSessionTaskDelegate {
    struct Page { var status: Int; var location: String?; var body: String }
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"]
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func fetch(_ request: URLRequest) -> Page? {
        let done = DispatchSemaphore(value: 0)
        var page: Page?
        session.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                page = Page(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"), body: String(decoding: data ?? Data(), as: UTF8.self))
            }
            done.signal()
        }.resume()
        done.wait()
        return page
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// The Wi-Fi login, kept in the login keychain. The `security` tool asks for
/// the password itself, so it never passes through Headroom's arguments.
public enum WiFiLogin {
    static let service = "headroom-wifi"
    public static func load() -> (user: String, password: String)? {
        let details = Shell.run("/usr/bin/security", ["find-generic-password", "-s", service]).output
        let password = Shell.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"])
        guard password.status == 0, let start = details.range(of: "\"acct\"<blob>=\""), let end = details[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return (String(details[start.upperBound..<end]), password.output.trimmingCharacters(in: .newlines))
    }
}
