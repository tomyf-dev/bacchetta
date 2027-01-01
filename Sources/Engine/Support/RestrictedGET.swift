import Bridge
import Foundation

/// Separate, short-lived sessions for billing and public embeds. Never follow
/// redirects, attach cookies, persist a response or echo service diagnostics.
final class RestrictedGET: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    // Delegate callbacks run on a serial queue. Read only after the final signal.
    private var bytes = Data()
    private var ok = false
    private let maxBytes = 262_144

    static func request(_ request: URLRequest) throws -> Object {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil, request.httpMethod == "GET",
              (url.host == "publish.x.com" && url.path == "/oembed" && request.allHTTPHeaderFields?.isEmpty != false)
                || url.absoluteString == "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
        else { throw Failure.invalid }
        let receiver = RestrictedGET()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForResource = 10
        let session = URLSession(configuration: cfg, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request).resume()
        guard receiver.done.wait(timeout: .now() + 12) == .success, receiver.ok,
              let result = try? JSONSerialization.jsonObject(with: receiver.bytes) as? Object
        else { throw Failure("照会できません。接続先とログインを確認してください。") }
        return result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard bytes.count + data.count <= maxBytes else { dataTask.cancel(); return }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        ok = error == nil && (task.response as? HTTPURLResponse)?.statusCode == 200
        done.signal()
    }
}
