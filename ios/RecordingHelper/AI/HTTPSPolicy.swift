import Foundation

/// Public model assets may redirect between HTTPS hosts. Private text stays on the configured origin.
final class HTTPSPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let origin: URL?
    init(origin: URL? = nil) { self.origin = origin }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let next = request.url, next.scheme == "https", next.user == nil, next.password == nil else { completionHandler(nil); return }
        if let origin, next.host != origin.host || (next.port ?? 443) != (origin.port ?? 443) { completionHandler(nil); return }
        completionHandler(request)
    }
}
