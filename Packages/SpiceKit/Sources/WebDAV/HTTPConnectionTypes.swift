import Foundation

// The connection's contract with the WebDAV request processor. These types are
// module-internal: only `WebDAVServerCore` owns connections.

/// What the engine wants done with the request body.
enum HTTPBodyDelivery {
    /// Consume and discard the body (e.g. a PROPFIND body we ignore), then call
    /// `didFinishRequest` for the response. `limit` bounds the ignored bytes.
    case discard(limit: Int)
    /// Forward each chunk to `didReceiveBodyChunk` (PUT).
    case forward
}

enum HTTPBodyChunkDisposition {
    case `continue`
    /// Stop reading the request body and send this response, then close (the
    /// unread body would desync the connection).
    case abort(HTTPResponse)
}

enum HTTPRequestDisposition {
    /// The request was fully handled without reading a body. If the request
    /// declared a body it is not consumed, so the connection is closed after the
    /// response (no request smuggling across a body boundary).
    case respond(HTTPResponse)
    /// Read the request body, then produce the response in `didFinishRequest`.
    case receiveBody(HTTPBodyDelivery)
    /// Refuse the request and close the connection after this response.
    case reject(HTTPResponse)
}

protocol HTTPConnectionDelegate: AnyObject {
    func httpConnection(_ connection: HTTPConnection, didBegin request: HTTPRequest) -> HTTPRequestDisposition
    func httpConnection(_ connection: HTTPConnection, didReceiveBodyChunk chunk: ArraySlice<UInt8>) -> HTTPBodyChunkDisposition
    func httpConnection(_ connection: HTTPConnection, didFinishRequest request: HTTPRequest) -> HTTPResponse?
    /// Called exactly once when the connection closes (releases temp files).
    func httpConnectionDidClose(_ connection: HTTPConnection)
}
