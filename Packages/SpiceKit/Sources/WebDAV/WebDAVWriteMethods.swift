import Foundation

// Write methods (`PUT`, `MKCOL`, `DELETE`, `MOVE`, `COPY`) live in an extension
// so the dispatcher file stays focused on the request lifecycle. These run
// inside the server actor; all filesystem access is serialized with read methods.

extension WebDAVRequestProcessor {
    // MARK: - PUT

    func beginPut(request: HTTPRequest, path: WebDAVPath, directory: SharedDirectory) -> HTTPRequestDisposition {
        guard session.policy.allowsGuestWrite else {
            return .reject(HTTPResponse(status: .forbidden))
        }
        guard !path.isRoot else {
            return .reject(HTTPResponse(status: .forbidden))
        }
        guard path.components.count <= session.policy.maxDepth else {
            return .reject(HTTPResponse(status: .insufficientStorage))
        }

        let existing: SharedEntry?
        do {
            existing = try optionalEntry(path, directory: directory)
        } catch let error as SharedDirectoryError {
            return .reject(errorResponse(error))
        } catch {
            return .reject(HTTPResponse(status: .internalServerError))
        }

        if preconditionFailed(request: request, existing: existing) {
            return .reject(HTTPResponse(status: .preconditionFailed))
        }
        if let existing {
            if existing.isDirectory {
                return .reject(HTTPResponse(status: .conflict))
            }
            guard session.policy.allowsOverwrite else {
                return .reject(HTTPResponse(status: .forbidden))
            }
        } else if session.createdEntries >= session.policy.maxEntries {
            return .reject(HTTPResponse(status: .insufficientStorage))
        }

        let declaredLength: Int?
        switch request.bodyFraming {
        case .none:
            declaredLength = 0
        case .contentLength(let length):
            declaredLength = length
        case .chunked:
            declaredLength = nil
        }
        if let declaredLength {
            guard declaredLength <= session.policy.maxFileWriteBytes else {
                return .reject(HTTPResponse(status: .payloadTooLarge))
            }
            guard session.writtenBytes + declaredLength <= session.policy.maxSessionWriteBytes else {
                return .reject(HTTPResponse(status: .insufficientStorage))
            }
        }

        do {
            let writer = try directory.writeTarget(
                path,
                replaceAllowed: existing != nil,
                expectedLength: declaredLength,
                maxBytes: session.policy.maxFileWriteBytes,
                freeSpaceReserveBytes: session.policy.freeSpaceReserveBytes
            )
            pendingWrite = writer
            pendingWritePath = path
            return .receiveBody(.forward)
        } catch let error as SharedDirectoryError {
            return .reject(errorResponse(error))
        } catch {
            return .reject(HTTPResponse(status: .internalServerError))
        }
    }

    // MARK: - MKCOL

    func mkcolResponse(path: WebDAVPath, directory: SharedDirectory) -> HTTPResponse {
        guard session.policy.allowsGuestWrite else {
            return HTTPResponse(status: .forbidden)
        }
        guard !path.isRoot else {
            return errorResponse(.alreadyExists, allow: allowHeader)
        }
        guard path.components.count <= session.policy.maxDepth else {
            return errorResponse(.depthLimit)
        }
        if (try? directory.entry(path)) != nil {
            return errorResponse(.alreadyExists, allow: allowHeader)
        }
        guard session.createdEntries < session.policy.maxEntries else {
            return errorResponse(.entryLimit)
        }
        do {
            try directory.makeDirectory(path)
            session.createdEntries += 1
            return HTTPResponse(status: .created)
        } catch let error as SharedDirectoryError {
            return errorResponse(error, allow: allowHeader)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }
    }

    // MARK: - DELETE

    func deleteResponse(path: WebDAVPath, directory: SharedDirectory) -> HTTPResponse {
        guard session.policy.allowsGuestWrite else {
            return HTTPResponse(status: .forbidden)
        }
        guard !path.isRoot else {
            return HTTPResponse(status: .forbidden)
        }
        do {
            try directory.remove(path, maxEntries: session.policy.maxEntries,
                                 maxDepth: session.policy.maxDepth)
            return HTTPResponse(status: .noContent)
        } catch let error as SharedDirectoryError {
            return errorResponse(error)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }
    }

    // MARK: - MOVE

    func moveResponse(request: HTTPRequest, path: WebDAVPath, directory: SharedDirectory) -> HTTPResponse {
        guard session.policy.allowsGuestWrite else {
            return HTTPResponse(status: .forbidden)
        }
        guard let destination = destinationPath(for: request) else {
            return HTTPResponse(status: .badRequest)
        }
        guard let overwrite = overwriteAllowed(request: request) else {
            return HTTPResponse(status: .badRequest)
        }
        guard !path.isRoot, !destination.isRoot else {
            return HTTPResponse(status: .forbidden)
        }
        let destinationEntry: SharedEntry?
        do {
            guard (try optionalEntry(path, directory: directory)) != nil else {
                return HTTPResponse(status: .notFound)
            }
            destinationEntry = try optionalEntry(destination, directory: directory)
        } catch let error as SharedDirectoryError {
            return errorResponse(error)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }
        if destinationEntry != nil {
            guard overwrite else {
                return HTTPResponse(status: .preconditionFailed)
            }
            guard session.policy.allowsOverwrite else {
                return HTTPResponse(status: .forbidden)
            }
        } else {
            guard session.createdEntries < session.policy.maxEntries else {
                return errorResponse(.entryLimit)
            }
        }
        do {
            let replaced = try directory.move(path, to: destination, overwriteAllowed: overwrite)
            if !replaced { session.createdEntries += 1 }
            return HTTPResponse(status: replaced ? .noContent : .created)
        } catch let error as SharedDirectoryError {
            return errorResponse(error)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }
    }

    // MARK: - COPY

    func copyResponse(request: HTTPRequest, path: WebDAVPath, directory: SharedDirectory) -> HTTPResponse {
        guard session.policy.allowsGuestWrite else {
            return HTTPResponse(status: .forbidden)
        }
        guard let destination = destinationPath(for: request) else {
            return HTTPResponse(status: .badRequest)
        }
        guard let overwrite = overwriteAllowed(request: request) else {
            return HTTPResponse(status: .badRequest)
        }
        guard let depth = SharedCopyDepth(header: request.headers.first("Depth")) else {
            return HTTPResponse(status: .badRequest)
        }
        guard !path.isRoot, !destination.isRoot else {
            return HTTPResponse(status: .forbidden)
        }
        do {
            guard (try optionalEntry(path, directory: directory)) != nil else {
                return HTTPResponse(status: .notFound)
            }
            let destinationEntry = try optionalEntry(destination, directory: directory)
            if destinationEntry != nil {
                guard overwrite else { return HTTPResponse(status: .preconditionFailed) }
                guard session.policy.allowsOverwrite else {
                    return HTTPResponse(status: .forbidden)
                }
            }
            let entriesBudget = session.policy.maxEntries - session.createdEntries
            guard entriesBudget > 0 else { return errorResponse(.entryLimit) }
            let bytesBudget = min(session.policy.maxFileWriteBytes,
                                  session.policy.maxSessionWriteBytes - session.writtenBytes)
            guard bytesBudget > 0 else { return errorResponse(.quotaExceeded) }
            let result = try directory.copy(
                from: path,
                to: destination,
                depth: depth,
                overwriteAllowed: overwrite,
                maxEntries: entriesBudget,
                maxDepth: session.policy.maxDepth,
                maxBytes: bytesBudget,
                maxFileWriteBytes: session.policy.maxFileWriteBytes,
                freeSpaceReserveBytes: session.policy.freeSpaceReserveBytes
            )
            session.writtenBytes += result.bytesCopied
            session.createdEntries += result.entriesCreated
            return HTTPResponse(status: destinationEntry == nil ? .created : .noContent)
        } catch let error as SharedDirectoryError {
            return errorResponse(error)
        } catch {
            return HTTPResponse(status: .internalServerError)
        }
    }

    // MARK: - Header helpers

    /// Accepts an origin-form absolute path or an absolute `http`/`https` URI
    /// (RFC 4918 §10.3; gvfs sends the latter). The authority is irrelevant for an
    /// in-process server without a listening socket, so only the path is used.
    func destinationPath(for request: HTTPRequest) -> WebDAVPath? {
        guard let value = request.headers.first("Destination") else { return nil }
        return WebDAVPath.destinationPath(from: value)
    }

    func overwriteAllowed(request: HTTPRequest) -> Bool? {
        guard let value = request.headers.first("Overwrite") else { return true }
        switch value.trimmingCharacters(in: .whitespaces).lowercased() {
        case "t": return true
        case "f": return false
        default: return nil
        }
    }

    func preconditionFailed(request: HTTPRequest, existing: SharedEntry?) -> Bool {
        for value in request.headers.allValues("If-None-Match") {
            let tags = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if let existing {
                if tags.contains("*") || tags.contains(existing.etag) { return true }
            }
        }
        let ifMatch = request.headers.allValues("If-Match")
        if !ifMatch.isEmpty {
            guard let existing else { return true }
            let tags = ifMatch.flatMap { value in
                value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            if !tags.contains("*") && !tags.contains(existing.etag) { return true }
        }
        return false
    }
}
