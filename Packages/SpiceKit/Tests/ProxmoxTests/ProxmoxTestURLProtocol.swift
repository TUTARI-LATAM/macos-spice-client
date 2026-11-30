import Foundation
import Synchronization

/// One canned response for ``ProxmoxTestURLProtocol``.
struct ProxmoxStubResponse: Sendable {
    var status: Int
    var body: Data

    init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }

    init(status: Int, json: String) {
        self.init(status: status, body: Data(json.utf8))
    }
}

/// Path-keyed response router for the Proxmox API tests.
///
/// Each test uses a unique VM id (and therefore a unique request path), so tests can run in
/// parallel without overwriting a process-wide handler. Requests are recorded per path for
/// assertions. Protected by a `Mutex`, like the production code that needs shared state.
final class ProxmoxStubRouter: @unchecked Sendable {  // all state is Mutex-protected
    static let shared = ProxmoxStubRouter()

    private struct State {
        var responses: [String: ProxmoxStubResponse] = [:]
        var requests: [String: [URLRequest]] = [:]
    }

    private let state = Mutex(State())

    func install(_ response: ProxmoxStubResponse, forPath path: String) {
        state.withLock { $0.responses[path] = response }
    }

    func remove(_ path: String) {
        state.withLock {
            $0.responses[path] = nil
            $0.requests[path] = nil
        }
    }

    func response(forPath path: String) -> ProxmoxStubResponse? {
        state.withLock { $0.responses[path] }
    }

    func record(_ request: URLRequest, forPath path: String) {
        state.withLock { $0.requests[path, default: []].append(request) }
    }

    func requests(forPath path: String) -> [URLRequest] {
        state.withLock { $0.requests[path] ?? [] }
    }
}

/// `URLProtocol` stub answering from ``ProxmoxStubRouter``. Used only by the Proxmox tests.
final class ProxmoxTestURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            fail()
            return
        }
        let path = url.path
        ProxmoxStubRouter.shared.record(request, forPath: path)
        guard let stub = ProxmoxStubRouter.shared.response(forPath: path) else {
            fail()
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            fail()
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func fail() {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
    }

    /// The request body of a captured request. `URLSession` hands custom protocols a body
    /// stream rather than `httpBody` for most requests, so both forms are read here.
    static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    /// Decodes a form-encoded request body into its fields.
    static func formFields(of request: URLRequest) -> [String: String]? {
        guard let data = bodyData(of: request), let query = String(data: data, encoding: .utf8) else {
            return nil
        }
        var components = URLComponents()
        components.percentEncodedQuery = query
        var fields: [String: String] = [:]
        for item in components.queryItems ?? [] {
            fields[item.name] = item.value ?? ""
        }
        return fields
    }
}
