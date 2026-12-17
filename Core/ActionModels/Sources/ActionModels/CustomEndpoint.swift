import Foundation

public enum CustomEndpoint {
    public static func fastOptions(model: String, enabled: Bool) -> [String: JSONValue] {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard enabled, ["deepseek-v4.1-flash", "deepseek-v4.1-flash-1214"].contains(id) else { return [:] }
        return ["thinking": ["type": "disabled"]]
    }

    public static func resolve(_ input: String) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains(where: { $0.isWhitespace }),
              var u = URLComponents(string: value), u.scheme?.lowercased() == "https",
              let host = u.host, !host.isEmpty, u.user == nil, u.password == nil,
              u.fragment == nil, u.query == nil, (1...65535).contains(u.port ?? 443)
        else { return nil }
        var path = u.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/v1" }
        if !path.hasSuffix("/chat/completions") { path += "/chat/completions" }
        u.percentEncodedPath = path
        return u.url
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
