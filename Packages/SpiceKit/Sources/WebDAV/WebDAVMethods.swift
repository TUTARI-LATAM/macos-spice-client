import Foundation

/// Mutable sharing state owned by the server actor and shared by every guest
/// connection of the session: the live policy plus the per-session write and
/// entry budgets.
final class WebDAVSessionState {
    var policy: SharedFolderPolicy
    /// Bytes written by the guest this session (PUT + COPY).
    var writtenBytes = 0
    /// Entries created by the guest this session (PUT/MKCOL/COPY; MOVE counts its
    /// new name conservatively).
    var createdEntries = 0

    init(policy: SharedFolderPolicy) {
        self.policy = policy
    }
}

/// Implements the WebDAV method set for one guest HTTP connection. Runs inside
/// the server actor: all filesystem work here is synchronous and therefore
/// serialized with every other connection's request processing.
final class WebDAVRequestProcessor: HTTPConnectionDelegate {
    let directory: SharedDirectory?
    let session: WebDAVSessionState
    private let rootError: SharedDirectoryError?

    /// Response generated at request-head time for methods that ignore their
    /// body; returned once the body has been consumed (`PROPFIND`, `GET`, ...).
    var pendingResponse: HTTPResponse?
    /// Mutation deferred until after the (ignored) request body is consumed.
    var pendingOperation: (() -> HTTPResponse)?
    /// Active PUT temp file.
    var pendingWrite: SharedFileWriter?
    var pendingWritePath: WebDAVPath?

    init(directory: SharedDirectory?, session: WebDAVSessionState, rootError: SharedDirectoryError?) {
        self.directory = directory
        self.session = session
        self.rootError = rootError
    }

    // MARK: - HTTPConnectionDelegate

    func httpConnection(_ connection: HTTPConnection, didBegin request: HTTPRequest) -> HTTPRequestDisposition {
        if let rootError {
            return .reject(errorResponse(rootError))
        }
        guard let directory else {
            return .reject(HTTPResponse(status: .serviceUnavailable))
        }
        if request.method == .options && request.target == "*" {
            return .respond(optionsResponse())
        }
        guard let path = WebDAVPath.requestPath(from: request.target) else {
            return reject(HTTPResponse(status: .badRequest), for: request)
        }
        guard let method = request.method else {
            return methodNotAllowed(for: request)
        }

        switch method {
        case .options:
            return .respond(optionsResponse())
        case .propfind:
            return respondAfterDiscardingBody(
                for: request,
                response: propfindResponse(request: request, path: path, directory: directory)
            )
        case .get, .head:
            switch fileResponse(request: request, path: path, directory: directory) {
            case .response(let response):
                return respondAfterDiscardingBody(for: request, response: response)
            case .reject(let response):
                return .reject(response)
            }
        case .put:
            return beginPut(request: request, path: path, directory: directory)
        case .mkcol:
            return mutateAfterDiscardingBody(for: request) { [weak self] in
                self?.mkcolResponse(path: path, directory: directory)
                    ?? HTTPResponse(status: .internalServerError)
            }
        case .delete:
            return mutateAfterDiscardingBody(for: request) { [weak self] in
                self?.deleteResponse(path: path, directory: directory)
                    ?? HTTPResponse(status: .internalServerError)
            }
        case .move:
            return mutateAfterDiscardingBody(for: request) { [weak self] in
                self?.moveResponse(request: request, path: path, directory: directory)
                    ?? HTTPResponse(status: .internalServerError)
            }
        case .copy:
            return mutateAfterDiscardingBody(for: request) { [weak self] in
                self?.copyResponse(request: request, path: path, directory: directory)
                    ?? HTTPResponse(status: .internalServerError)
            }
        case .lock, .unlock:
            // Class 1 only: no locks. RFC 4918 §10.1 says a server that does not
            // support locking answers LOCK with 405.
            //
            // Consequence for real guests: Linux `gvfs`/`davfs2` mount and write
            // without class-2 locking, but Windows `WebClient` may insist on
            // LOCK/UNLOCK before it writes a file. Windows write support is
            // therefore not claimed until tested with class-2 locking.
            return methodNotAllowed(for: request)
        case .proppatch:
            return methodNotAllowed(for: request)
        }
    }

    func httpConnection(
        _ connection: HTTPConnection,
        didReceiveBodyChunk chunk: ArraySlice<UInt8>
    ) -> HTTPBodyChunkDisposition {
        guard let writer = pendingWrite else { return .continue }
        guard session.policy.allowsGuestWrite else {
            writer.abort()
            clearWrite()
            return .abort(HTTPResponse(status: .forbidden, closeConnection: true))
        }
        let projectedSessionBytes = session.writtenBytes + writer.bytesWritten + chunk.count
        if projectedSessionBytes > session.policy.maxSessionWriteBytes {
            writer.abort()
            clearWrite()
            return .abort(HTTPResponse(status: .insufficientStorage, closeConnection: true))
        }
        if writer.bytesWritten + chunk.count > session.policy.maxFileWriteBytes {
            writer.abort()
            clearWrite()
            return .abort(HTTPResponse(status: .payloadTooLarge, closeConnection: true))
        }
        do {
            try writer.write(chunk)
            return .continue
        } catch let error as SharedDirectoryError {
            writer.abort()
            clearWrite()
            return .abort(errorResponse(error, closeConnection: true))
        } catch {
            writer.abort()
            clearWrite()
            return .abort(HTTPResponse(status: .internalServerError, closeConnection: true))
        }
    }

    func httpConnection(_ connection: HTTPConnection, didFinishRequest request: HTTPRequest) -> HTTPResponse? {
        if let pendingResponse {
            self.pendingResponse = nil
            return pendingResponse
        }
        if let pendingOperation {
            self.pendingOperation = nil
            return pendingOperation()
        }
        guard let writer = pendingWrite, let path = pendingWritePath else {
            return nil
        }
        clearWrite()
        guard session.policy.allowsGuestWrite else {
            writer.abort()
            return HTTPResponse(status: .forbidden)
        }
        let written = writer.bytesWritten
        do {
            let replaced = try writer.finish()
            session.writtenBytes += written
            if !replaced { session.createdEntries += 1 }
            var headers = HTTPHeaders()
            if let entry = try? directory?.entry(path) {
                headers.append(name: "ETag", value: entry.etag)
                headers.append(name: "Last-Modified", value: HTTPDate.rfc1123(entry.modified))
            }
            return HTTPResponse(status: replaced ? .noContent : .created, headers: headers)
        } catch let error as SharedDirectoryError {
            return errorResponse(error)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }
    }

    func httpConnectionDidClose(_ connection: HTTPConnection) {
        pendingWrite?.abort()
        clearWrite()
        pendingResponse?.closeBodyStream()
        pendingResponse = nil
        pendingOperation = nil
    }

    // MARK: - Method implementations

    private func optionsResponse() -> HTTPResponse {
        var headers = HTTPHeaders()
        headers.append(name: "DAV", value: "1")
        headers.append(name: "Allow", value: allowHeader)
        headers.append(name: "MS-Author-Via", value: "DAV")
        headers.append(name: "Accept-Ranges", value: "bytes")
        return HTTPResponse(status: .ok, headers: headers)
    }

    var allowHeader: String {
        var methods = ["OPTIONS", "GET", "HEAD", "PROPFIND"]
        if session.policy.allowsGuestWrite {
            methods += ["PUT", "MKCOL", "MOVE", "COPY", "DELETE"]
        }
        return methods.joined(separator: ", ")
    }

    private enum FileResponseResult {
        case response(HTTPResponse)
        case reject(HTTPResponse)
    }

    private func fileResponse(
        request: HTTPRequest,
        path: WebDAVPath,
        directory: SharedDirectory
    ) -> FileResponseResult {
        let entry: SharedEntry
        do {
            entry = try directory.entry(path)
        } catch let error as SharedDirectoryError {
            return .reject(errorResponse(error))
        } catch {
            return .reject(HTTPResponse(status: .internalServerError))
        }
        guard !entry.isDirectory else {
            return .reject(errorResponse(.isADirectory, allow: allowHeader))
        }

        var headers = HTTPHeaders()
        headers.append(name: "ETag", value: entry.etag)
        headers.append(name: "Last-Modified", value: HTTPDate.rfc1123(entry.modified))
        headers.append(name: "Accept-Ranges", value: "bytes")

        var range: HTTPRange?
        if let rangeHeader = request.headers.first("Range") {
            switch HTTPRangeParser.resolve(header: rangeHeader, totalSize: entry.size) {
            case .full:
                range = nil
            case .partial(let parsed, let total):
                range = parsed
                headers.append(name: "Content-Range",
                               value: "bytes \(parsed.offset)-\(parsed.end)/\(total)")
            case .unsatisfiable:
                var failure = HTTPHeaders()
                failure.append(name: "Content-Range", value: "bytes */\(max(0, entry.size))")
                return .reject(HTTPResponse(status: .rangeNotSatisfiable, headers: failure))
            }
        }

        do {
            let opened = try directory.openFileStream(path, range: range)
            headers.append(name: "Content-Type",
                           value: WebDAVContentType.type(for: entry.name, isDirectory: false))
            let status: HTTPStatus = range == nil ? .ok : .partialContent
            let response = HTTPResponse(status: status, headers: headers, body: .stream(opened.stream))
            return .response(response)
        } catch let error as SharedDirectoryError {
            return .reject(errorResponse(error))
        } catch {
            return .reject(HTTPResponse(status: .internalServerError))
        }
    }

    private func propfindResponse(request: HTTPRequest, path: WebDAVPath, directory: SharedDirectory) -> HTTPResponse {
        let depthText = request.headers.first("Depth")?.trimmingCharacters(in: .whitespaces).lowercased()
        let depth: Int
        switch depthText {
        case "0": depth = 0
        case "1": depth = 1
        case "infinity", nil:
            // No Depth means infinity (RFC 4918 §9.1); we refuse infinity.
            var headers = HTTPHeaders()
            headers.append(name: "Content-Type", value: "application/xml; charset=utf-8")
            return HTTPResponse(
                status: .forbidden,
                headers: headers,
                body: .bytes(WebDAVPropertyList.propfindFiniteDepthError())
            )
        default:
            return HTTPResponse(status: .badRequest)
        }

        let entry: SharedEntry
        do {
            entry = try directory.entry(path)
        } catch let error as SharedDirectoryError {
            return errorResponse(error)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }

        let collectionPath = WebDAVPath(components: path.components, trailingSlash: entry.isDirectory)
        var resources: [(path: WebDAVPath, entry: SharedEntry)] = [(collectionPath, entry)]

        if depth == 1 && entry.isDirectory {
            do {
                let listing = try directory.children(of: path, limit: WebDAVLimit.maxPropfindEntries)
                if listing.truncated {
                    // Refuse an over-large listing rather than return a silently
                    // partial multistatus that a client would treat as complete.
                    return errorResponse(.entryLimit)
                }
                for child in listing.entries {
                    resources.append((
                        WebDAVPath(components: path.components + [child.name],
                                   trailingSlash: child.isDirectory),
                        child
                    ))
                }
            } catch let error as SharedDirectoryError {
                return errorResponse(error)
            } catch {
                return HTTPResponse(status: .internalServerError)
            }
        }

        var headers = HTTPHeaders()
        headers.append(name: "Content-Type", value: "application/xml; charset=utf-8")
        return HTTPResponse(status: .multiStatus, headers: headers,
                            body: .bytes(WebDAVPropertyList.multistatus(resources: resources)))
    }

    // MARK: - Helpers

    func optionalEntry(_ path: WebDAVPath, directory: SharedDirectory) throws -> SharedEntry? {
        do {
            return try directory.entry(path)
        } catch SharedDirectoryError.notFound {
            return nil
        }
    }

    private func respondAfterDiscardingBody(
        for request: HTTPRequest,
        response: HTTPResponse
    ) -> HTTPRequestDisposition {
        if case .none = request.bodyFraming {
            return .respond(response)
        }
        pendingResponse = response
        return .receiveBody(.discard(limit: WebDAVLimit.maxIgnoredBodyBytes))
    }

    /// Mutation deferred until the (ignored) request body is consumed, so a
    /// malformed body cannot leave a half-created resource behind.
    private func mutateAfterDiscardingBody(
        for request: HTTPRequest,
        operation: @escaping () -> HTTPResponse
    ) -> HTTPRequestDisposition {
        if case .none = request.bodyFraming {
            return .respond(operation())
        }
        pendingOperation = operation
        return .receiveBody(.discard(limit: WebDAVLimit.maxIgnoredBodyBytes))
    }

    private func reject(_ response: HTTPResponse, for request: HTTPRequest) -> HTTPRequestDisposition {
        if case .none = request.bodyFraming {
            return .respond(response)
        }
        return .reject(response)
    }

    private func methodNotAllowed(for request: HTTPRequest) -> HTTPRequestDisposition {
        var headers = HTTPHeaders()
        headers.append(name: "Allow", value: allowHeader)
        return reject(HTTPResponse(status: .methodNotAllowed, headers: headers), for: request)
    }

    func errorResponse(
        _ error: SharedDirectoryError,
        allow: String? = nil,
        closeConnection: Bool = false
    ) -> HTTPResponse {
        let status: HTTPStatus
        switch error {
        case .notFound, .notADirectory: status = .notFound
        case .forbidden: status = .forbidden
        case .isADirectory: status = .methodNotAllowed
        case .alreadyExists: status = .methodNotAllowed
        case .destinationExists: status = .preconditionFailed
        case .parentMissing, .conflict, .crossDevice: status = .conflict
        case .depthLimit, .entryLimit, .quotaExceeded, .insufficientSpace: status = .insufficientStorage
        case .fileTooLarge: status = .payloadTooLarge
        case .rangeNotSatisfiable: status = .rangeNotSatisfiable
        case .invalidPath: status = .badRequest
        case .invalidRoot: status = .serviceUnavailable
        case .io: status = .internalServerError
        }
        var headers = HTTPHeaders()
        if status == .methodNotAllowed, let allow {
            headers.append(name: "Allow", value: allow)
        }
        return HTTPResponse(status: status, headers: headers, closeConnection: closeConnection)
    }

    func clearWrite() {
        pendingWrite = nil
        pendingWritePath = nil
    }
}
