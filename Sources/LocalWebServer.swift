import Foundation
import Network

final class LocalWebServer {
    private let root: URL
    private let queue = DispatchQueue(label: "local.web.server", attributes: .concurrent)
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private(set) var host: String = "127.0.0.1"
    // Backend game server address. Read once from web/server_ip.txt so the IPA's
    // target server can be changed by editing one small text file (no rebuild,
    // no binary patching, the game's original phpApiUrl constant stays untouched
    // so scene skins / the tree keep rendering).
    private(set) var backendHost: String = LocalWebServer.defaultBackendHost
    static let defaultBackendHost = "1.15.228.167"

    init(root: URL) {
        self.root = root.standardizedFileURL
        if let raw = try? String(contentsOf: self.root.appendingPathComponent("server_ip.txt"), encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowed = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-")
            if !trimmed.isEmpty, trimmed.count <= 100, trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                backendHost = trimmed
            }
        }
    }

    // Bind to loopback only. Loopback needs no Local Network permission (so no
    // first-launch prompt / black screen), works with Wi-Fi off, and the origin
    // can never change. All game traffic goes through the same-origin tunnel below.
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
        host = "127.0.0.1"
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
                if Self.isTunnelPath(header) {
                    self.proxyRequest(connection, buffer: buffer)
                } else {
                    self.respond(connection, header: header)
                }
            } else if isComplete || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private static func isTunnelPath(_ header: Data) -> Bool {
        guard let text = String(data: header, encoding: .utf8),
              let requestLine = text.components(separatedBy: "\r\n").first else { return false }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return false }
        let p = String(parts[1])
        return p.hasPrefix("/api/") || p.hasPrefix("/ws/")
    }

    // Same-origin tunnel: /api/<port>/... and /ws/<port>/... are piped byte-for-byte
    // to 1.15.228.167:<port> over a native socket. WebKit sees only same-origin
    // requests, so mixed-content, ATS and CORS layers never apply. Raw piping also
    // carries WebSocket upgrades and frames without frame-level parsing.
    private func proxyRequest(_ connection: NWConnection, buffer: Data) {
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            readMore(connection, buffer: buffer) { [weak self] conn, buf in
                self?.proxyRequest(conn, buffer: buf)
            }
            return
        }
        let head = buffer.subdata(in: 0..<range.lowerBound)
        let rest = buffer.subdata(in: range.upperBound..<buffer.count)
        guard let text = String(data: head, encoding: .utf8),
              let (payload, port) = self.rewriteTunnelHeader(text) else {
            sendSimple(connection, status: "400 Bad Request"); return
        }
        var contentLength = 0
        for line in text.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                contentLength = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        if buffer.count < range.upperBound + contentLength {
            readMore(connection, buffer: buffer) { [weak self] conn, buf in
                self?.proxyRequest(conn, buffer: buf)
            }
            return
        }
        var out = payload
        out.append(rest)
        tunnel(connection, payload: out, port: port)
    }

    private func readMore(_ connection: NWConnection, buffer: Data,
                          handler: @escaping (NWConnection, Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if isComplete || error != nil { connection.cancel(); return }
            var b = buffer
            if let data = data { b.append(data) }
            handler(connection, b)
        }
    }

    func rewriteTunnelHeader(_ head: String) -> (payload: Data, port: UInt16)? {
        var lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 3 else { return nil }
        let rawPath = String(parts[1])
        let prefix: String
        if rawPath.hasPrefix("/api/") { prefix = "/api/" }
        else if rawPath.hasPrefix("/ws/") { prefix = "/ws/" }
        else { return nil }
        let after = rawPath.dropFirst(prefix.count)
        let portStr: String
        let inner: String
        if let slash = after.firstIndex(of: "/") {
            portStr = String(after[..<slash])
            inner = String(after[slash...])
        } else {
            portStr = String(after)
            inner = "/"
        }
        guard let backendPort = UInt16(portStr), backendPort > 0 else { return nil }
        lines[0] = "\(parts[0]) \(inner) \(parts[2])"
        var outLines = [lines[0]]
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            // Mirror the values the Android WebView sent, in case the backend
            // validates Origin/Referer.
            if lower.hasPrefix("host:") {
                outLines.append("Host: \(backendHost):\(backendPort)")
            } else if lower.hasPrefix("origin:") {
                outLines.append("Origin: https://appassets.androidplatform.net")
            } else if lower.hasPrefix("referer:") {
                outLines.append("Referer: https://appassets.androidplatform.net/")
            } else if lower.hasPrefix("connection:") {
                // WebSocket upgrade must keep "Connection: Upgrade"; everything
                // else is forced to close so the backend ends the socket after
                // one response (no lingering keep-alive to confuse clients).
                outLines.append(lower.contains("upgrade") ? line : "Connection: close")
            } else if lower.hasPrefix("keep-alive:") || lower.hasPrefix("proxy-connection:") {
                continue
            } else {
                outLines.append(line)
            }
        }
        let data = Data(outLines.joined(separator: "\r\n").utf8) + Data("\r\n\r\n".utf8)
        return (data, backendPort)
    }

    private func tunnel(_ client: NWConnection, payload: Data, port: UInt16) {
        guard let backendPort = NWEndpoint.Port(rawValue: port) else {
            sendSimple(client, status: "502 Bad Gateway"); return
        }
        NSLog("[XDDQ-TUNNEL] -> %@:%d", backendHost, port)
        let backend = NWConnection(host: NWEndpoint.Host(backendHost), port: backendPort, using: .tcp)
        let stateLock = NSLock()
        var isConnected = false
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            stateLock.lock(); let connected = isConnected; stateLock.unlock()
            guard !connected else { return }
            if backend.state != .ready {
                self?.sendSimple(client, status: "504 Gateway Timeout")
                client.cancel(); backend.cancel()
            }
        }
        backend.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                stateLock.lock(); isConnected = true; stateLock.unlock()
                backend.send(content: payload, completion: .contentProcessed { error in
                    if error != nil { client.cancel(); backend.cancel(); return }
                    Self.relayFirstResponse(backend: backend, client: client)
                })
            case .failed(let error):
                NSLog("[XDDQ-TUNNEL] backend %d failed: %@", port, String(describing: error))
                self?.sendSimple(client, status: "502 Bad Gateway")
                client.cancel()
            default:
                break
            }
        }
        backend.start(queue: queue)
    }

    // Reads the first chunk of the backend response, rewrites its headers so a
    // normal HTTP response always carries "Connection: close" (V3 bug: keeping
    // the backend's keep-alive made WebKit pool the local socket and send later
    // same-origin requests - static files, other API ports - into this tunnel,
    // where nginx answered 404 and the game froze on its loading screen).
    // 101 Switching Protocols (WebSocket upgrade) is forwarded untouched.
    private static func relayFirstResponse(backend: NWConnection, client: NWConnection) {
        backend.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            guard let data = data, !data.isEmpty else {
                client.cancel(); backend.cancel(); return
            }
            let first = patchResponseHead(data) ?? data
            client.send(content: first, completion: .contentProcessed { err in
                if err != nil { client.cancel(); backend.cancel(); return }
                Self.pipe(client, backend)
            })
        }
    }

    static func patchResponseHead(_ chunk: Data) -> Data? {
        guard let range = chunk.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: chunk.subdata(in: 0..<range.lowerBound), encoding: .isoLatin1) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        if statusLine.contains(" 101") { return nil }   // WebSocket upgrade
        var out: [String] = [statusLine]
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("connection:") || lower.hasPrefix("keep-alive:") || lower.hasPrefix("proxy-connection:") {
                continue
            }
            out.append(line)
        }
        out.append("Connection: close")
        var result = Data((out.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        result.append(chunk.subdata(in: range.upperBound..<chunk.count))
        return result
    }

    private static func pipe(_ a: NWConnection, _ b: NWConnection) {
        func forward(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 262144) { data, _, isComplete, error in
                if let data = data, !data.isEmpty {
                    to.send(content: data, completion: .contentProcessed { err in
                        if err != nil { a.cancel(); b.cancel(); return }
                        forward(from, to)
                    })
                } else if error != nil || isComplete {
                    a.cancel(); b.cancel()
                } else {
                    forward(from, to)
                }
            }
        }
        forward(a, b)
        forward(b, a)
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