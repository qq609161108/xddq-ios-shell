import Foundation
import Network

final class LocalWebServer {
    private let root: URL
    private let queue = DispatchQueue(label: "local.web.server", attributes: .concurrent)
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private(set) var host: String = "127.0.0.1"

    init(root: URL) {
        self.root = root.standardizedFileURL
    }

    // Pages served from a loopback URL are treated as secure contexts by WebKit,
    // which then blocks XHR/WebSocket to plain-http game servers as mixed content.
    // Serving from the device's own LAN/cellular IP keeps the origin non-secure
    // (still on-device traffic) so those requests are allowed.
    static func primaryIPv4Address() -> String? {
        var best: (ip: String, priority: Int)?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var p = ifaddr
        while let cur = p {
            let ifa = cur.pointee
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuf)
                    let name = String(cString: ifa.ifa_name)
                    let priority: Int
                    if name == "en0" { priority = 100 }
                    else if name.hasPrefix("en") { priority = 80 }
                    else if name.hasPrefix("pdp_ip") { priority = 60 }
                    else if name == "lo0" { priority = 10 }
                    else { priority = 20 }
                    if !ip.hasPrefix("169.254."), best == nil || priority > best!.priority {
                        best = (ip, priority)
                    }
                }
            }
            p = cur.pointee.ifa_next
        }
        return best?.ip
    }

    func start() throws -> UInt16 {
        host = Self.primaryIPv4Address() ?? "127.0.0.1"
        var lastError: Error?
        for offset in 0..<20 {
            guard let wanted = NWEndpoint.Port(rawValue: 31613 + UInt16(offset)) else { continue }
            do {
                port = try startListener(wanted: wanted)
                return port
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "LocalWebServer", code: -1,
                                   userInfo: [NSLocalizedDescriptionKey: "no free port"])
    }

    private func startListener(wanted: NWEndpoint.Port) throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: wanted)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        let semaphore = DispatchSemaphore(value: 0)
        var readyPort: UInt16 = 0
        var failure: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let p = listener.port { readyPort = p.rawValue }
                semaphore.signal()
            case .failed(let error):
                failure = error
                semaphore.signal()
            case .cancelled:
                semaphore.signal()
            default:
                break
            }
        }
        listener.start(queue: queue)
        semaphore.wait()
        if let failure = failure { throw failure }
        guard readyPort != 0 else {
            throw NSError(domain: "LocalWebServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "no port"])
        }
        return readyPort
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // Raw TCP probe, independent of WebKit. Tests whether the OS-level network
    // path to the game server works (network permission, VPN tunnel, Wi-Fi).
    static func probeOutbound(host: String, port: UInt16, timeout: TimeInterval = 4,
                              completion: @escaping (String) -> Void) {
        guard let p = NWEndpoint.Port(rawValue: port) else {
            completion("端口错误"); return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        let queue = DispatchQueue(label: "local.web.probe")
        let box = NSLock()
        var finished = false
        var waitingError: NWError?
        let finish: (String) -> Void = { msg in
            box.lock(); let first = !finished; finished = true; box.unlock()
            if first {
                conn.cancel()
                DispatchQueue.main.async { completion(msg) }
            }
        }
        queue.asyncAfter(deadline: .now() + timeout) {
            if let e = waitingError { finish("受限:\(e)") } else { finish("超时(\(Int(timeout))秒，连接没建立)") }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: finish("OK")
            case .failed(let error): finish("失败:\(error)")
            case .waiting(let error):
                box.lock(); waitingError = error; box.unlock()
            case .cancelled: break
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { connection.cancel(); return }
            var buffer = buffer
            if let data = data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let header = buffer.subdata(in: 0..<range.lowerBound)
                self.respond(connection, header: header)
            } else if isComplete || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, header: Data) {
        guard let text = String(data: header, encoding: .utf8),
              let requestLine = text.components(separatedBy: "\r\n").first else {
            connection.cancel(); return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { connection.cancel(); return }
        let method = String(parts[0]).uppercased()
        var rawPath = String(parts[1])

        var rangeHeader: String?
        var hostHeader: String?
        for line in text.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if name == "range" {
                rangeHeader = value
            } else if name == "host" {
                hostHeader = value
            }
        }

        // Only serve the app itself, not other devices on the LAN.
        if let hostHeader = hostHeader {
            let lower = hostHeader.lowercased()
            let allowed: Set<String> = ["\(host):\(port)", "\(host)", "127.0.0.1:\(port)",
                                        "127.0.0.1", "localhost:\(port)", "localhost"]
            if !allowed.contains(lower) {
                sendSimple(connection, status: "403 Forbidden")
                return
            }
        }

        if let query = rawPath.firstIndex(of: "?") { rawPath = String(rawPath[..<query]) }
        guard let decoded = rawPath.removingPercentEncoding else { send404(connection); return }
        if decoded == "/" { rawPath = "/index.html" } else { rawPath = decoded }

        let clean = rawPath.split(separator: "/")
            .filter { $0 != ".." && $0 != "." && !$0.isEmpty }
            .joined(separator: "/")
        let fileURL = root.appendingPathComponent(clean).standardizedFileURL
        guard fileURL.path.hasPrefix(root.path + "/") || fileURL.path == root.path else {
            send404(connection); return
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? UInt64, size > 0 else {
            send404(connection); return
        }

        var start: UInt64 = 0
        var end: UInt64 = size - 1
        var partial = false
        if let range = rangeHeader, range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6)
            let comps = spec.split(separator: "-", omittingEmptySubsequences: false)
            if comps.count == 2 {
                if let s = UInt64(comps[0]) {
                    start = s
                    if let e = UInt64(comps[1]) { end = min(e, size - 1) }
                    partial = true
                } else if let suffix = UInt64(comps[1]), suffix > 0 {
                    start = size > suffix ? size - suffix : 0
                    partial = true
                }
            }
        }
        if start >= size || start > end {
            sendSimple(connection, status: "416 Range Not Satisfiable",
                       headers: ["Content-Range": "bytes */\(size)"])
            return
        }

        let length = end - start + 1
        var headers = [
            "Content-Type": Self.mimeType(for: fileURL.pathExtension),
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "Connection": "close",
            "Cache-Control": "no-cache"
        ]
        if partial { headers["Content-Range"] = "bytes \(start)-\(end)/\(size)" }
        let status = partial ? "206 Partial Content" : "200 OK"
        let head = "HTTP/1.1 \(status)\r\n" +
            headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n\r\n"

        guard method == "GET" || method == "HEAD" else {
            sendSimple(connection, status: "405 Method Not Allowed"); return
        }
        if method == "HEAD" {
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { send404(connection); return }
        do { try handle.seek(toOffset: start) } catch {
            try? handle.close(); send404(connection); return
        }
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { try? handle.close(); connection.cancel(); return }
            self?.stream(connection, handle: handle, remaining: length)
        })
    }

    private func stream(_ connection: NWConnection, handle: FileHandle, remaining: UInt64) {
        guard remaining > 0 else {
            try? handle.close(); connection.cancel(); return
        }
        let count = Int(min(remaining, 65536))
        let data = (try? handle.readData(ofLength: count)) ?? Data()
        guard !data.isEmpty else {
            try? handle.close(); connection.cancel(); return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { try? handle.close(); connection.cancel(); return }
            self?.stream(connection, handle: handle, remaining: remaining - UInt64(data.count))
        })
    }

    private func send404(_ connection: NWConnection) {
        sendSimple(connection, status: "404 Not Found")
    }

    private func sendSimple(_ connection: NWConnection, status: String, headers: [String: String] = [:]) {
        var all = headers
        all["Content-Length"] = "0"
        all["Connection"] = "close"
        let head = "HTTP/1.1 \(status)\r\n" +
            all.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "mp4", "m4v": return "video/mp4"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "wasm": return "application/wasm"
        case "xml": return "application/xml"
        case "txt": return "text/plain; charset=utf-8"
        case "zip": return "application/zip"
        case "bin", "bytes", "atlas", "spine", "manifest", "jsc", "mem": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}