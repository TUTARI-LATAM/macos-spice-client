import Foundation

/// Content-type guessing for `getcontenttype`/`Content-Type`. Deliberately
/// small and conservative: unknown extensions become application/octet-stream.
enum WebDAVContentType {
    static func type(for name: String, isDirectory: Bool) -> String {
        if isDirectory { return "httpd/unix-directory" }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return "application/octet-stream"
        }
        let ext = name[name.index(after: dot)...].lowercased()
        switch ext {
        case "txt", "log", "md", "markdown": return "text/plain; charset=utf-8"
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "zip": return "application/zip"
        case "gz", "tgz": return "application/gzip"
        case "tar": return "application/x-tar"
        case "mp4", "m4v": return "video/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "mov": return "video/quicktime"
        case "iso": return "application/x-iso9660-image"
        default: return "application/octet-stream"
        }
    }
}

/// `multistatus` XML generation. No incoming XML is ever parsed, so there is no
/// DTD/entity surface; all filesystem/guest-derived text is escaped.
enum WebDAVPropertyList {
    private static let xmlDeclaration = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"

    static func multistatus(resources: [(path: WebDAVPath, entry: SharedEntry)]) -> [UInt8] {
        var xml = xmlDeclaration
        xml += "<D:multistatus xmlns:D=\"DAV:\">\n"
        for resource in resources {
            xml += responseXML(path: resource.path, entry: resource.entry)
        }
        xml += "</D:multistatus>\n"
        return Array(xml.utf8)
    }

    /// 403 body for `PROPFIND Depth: infinity`, per RFC 4918 §9.1:
    /// `DAV:propfind-finite-depth` is the precondition this server enforces.
    static func propfindFiniteDepthError() -> [UInt8] {
        Array((xmlDeclaration
            + "<D:error xmlns:D=\"DAV:\"><D:propfind-finite-depth/></D:error>\n").utf8)
    }

    private static func responseXML(path: WebDAVPath, entry: SharedEntry) -> String {
        let href = href(for: path, entry: entry)
        var xml = "<D:response>\n<D:href>\(escape(href))</D:href>\n<D:propstat>\n<D:prop>\n"
        let displayName = entry.name.isEmpty ? "/" : entry.name
        xml += "<D:displayname>\(escape(displayName))</D:displayname>\n"
        if entry.isDirectory {
            xml += "<D:resourcetype><D:collection/></D:resourcetype>\n"
        } else {
            xml += "<D:resourcetype/>\n"
            xml += "<D:getcontentlength>\(max(0, entry.size))</D:getcontentlength>\n"
            xml += "<D:getcontenttype>"
                + escape(WebDAVContentType.type(for: entry.name, isDirectory: false))
                + "</D:getcontenttype>\n"
        }
        xml += "<D:getlastmodified>\(escape(HTTPDate.rfc1123(entry.modified)))</D:getlastmodified>\n"
        xml += "<D:getetag>\(escape(entry.etag))</D:getetag>\n"
        xml += "<D:creationdate>\(escape(HTTPDate.rfc3339(entry.created)))</D:creationdate>\n"
        xml += "</D:prop>\n<D:status>HTTP/1.1 200 OK</D:status>\n</D:propstat>\n</D:response>\n"
        return xml
    }

    private static func href(for path: WebDAVPath, entry: SharedEntry) -> String {
        // Root path is "/" already; collection hrefs end with "/".
        let withSlash = WebDAVPath(components: path.components, trailingSlash: entry.isDirectory)
        return withSlash.href
    }

    /// XML text escaping: all five predefined entities. Names may contain any
    /// valid UTF-8 character, so escaping (not sanitizing) is the correct fix.
    static func escape(_ text: String) -> String {
        var escaped = String()
        escaped.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&apos;"
            default:
                if scalar.value < 0x20 && scalar != "\t" && scalar != "\n" && scalar != "\r" {
                    escaped += "\u{FFFD}"
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped
    }
}
