import Foundation
import Network

/// OpenAI-compatible local speech-to-text server.
///
/// Security model: the listener is bound to 127.0.0.1 only (not reachable from the network),
/// every connection's remote address must be loopback, and the Host/Origin headers must be
/// localhost — this blocks DNS-rebinding and foreign web pages in the user's browser.
/// No token is required: any process on this Mac may use it (owner's decision).
///
/// Endpoints:
///   GET  /health
///   GET  /v1/models
///   POST /v1/audio/transcriptions   (multipart: file, model, language, response_format)
final class LocalASRServer: @unchecked Sendable {
    enum State: Equatable {
        case stopped
        case starting(UInt16)
        case running(UInt16)
        case failed(String)
    }

    static let defaultPort: UInt16 = 8791
    static let maxBodyBytes = 200 * 1024 * 1024
    static let maxQueuedRequests = 8

    let engine: LocalASREngine
    private let queue = DispatchQueue(label: "voicecapture.server", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var _state: State = .stopped
    private let gate = AsyncSerialGate()

    /// Called on the main queue whenever the state changes (menu refresh).
    var onStateChange: ((State) -> Void)?

    init(engine: LocalASREngine) {
        self.engine = engine
    }

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    var baseURL: String? {
        if case .running(let port) = state { return "http://127.0.0.1:\(port)/v1" }
        return nil
    }

    private func setState(_ new: State) {
        lock.lock()
        _state = new
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onStateChange?(new) }
    }

    // MARK: - Lifecycle

    func start(port: UInt16) {
        switch state {
        case .running(let p) where p == port: return
        case .starting(let p) where p == port: return
        default: break
        }
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            setState(.failed("неверный порт \(port)"))
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.acceptLocalOnly = true
        // Bind strictly to IPv4 loopback: the port is not reachable from LAN/Internet.
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        do {
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    NSLog("[Server] Слушаю http://127.0.0.1:\(port)/v1 (только локально)")
                    self.setState(.running(port))
                case .failed(let error):
                    NSLog("[Server] Ошибка: \(error.localizedDescription)")
                    listener?.cancel()
                    let message: String
                    if case .posix(let code) = error, code == .EADDRINUSE {
                        message = "порт \(port) занят"
                    } else {
                        message = error.localizedDescription
                    }
                    self.setState(.failed(message))
                case .cancelled:
                    break
                default:
                    break
                }
            }
            lock.lock()
            self.listener = listener
            lock.unlock()
            setState(.starting(port))
            listener.start(queue: queue)
        } catch {
            NSLog("[Server] Не удалось запустить: \(error.localizedDescription)")
            setState(.failed(error.localizedDescription))
        }
    }

    func stop() {
        lock.lock()
        let current = listener
        listener = nil
        lock.unlock()
        guard let current else { return }
        current.cancel()
        NSLog("[Server] Остановлен")
        setState(.stopped)
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        guard Self.isLoopback(connection.endpoint) else {
            NSLog("[Server] Отклонено нелокальное подключение: \(connection.endpoint)")
            connection.cancel()
            return
        }
        let handler = HTTPConnection(connection: connection, queue: queue) {
            [weak self] request, conn in
            guard let self else {
                conn.send(HTTPResponse.error(503, "server stopped", type: "server_error"))
                return
            }
            Task { conn.send(await self.route(request)) }
        }
        handler.start()
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address):
            return address.isLoopback || address.asIPv4?.isLoopback == true
        case .name(let name, _): return ["localhost", "127.0.0.1", "::1"].contains(name)
        @unknown default: return false
        }
    }

    // MARK: - Routing

    private func route(_ request: HTTPRequest) async -> HTTPResponse {
        if request.method == "OPTIONS" {
            return HTTPResponse(status: 204, contentType: nil, body: Data())
        }
        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/v1"):
            return HTTPResponse.text(
                200,
                "VoiceCapture local speech-to-text server (OpenAI-compatible).\n"
                    + "POST /v1/audio/transcriptions  (multipart: file, model, language, response_format)\n"
                    + "GET  /v1/models\nGET  /health\n")
        case ("GET", "/health"):
            let models = LocalASREngine.availableModels()
            return HTTPResponse.json(
                200,
                [
                    "status": "ok", "app": "VoiceCapture", "version": Self.appVersion,
                    "models": models.count,
                ])
        case ("GET", "/v1/models"):
            let settings = await engine.currentSettings()
            let defaultID = LocalASREngine.defaultModelID(settings: settings)
            let created = Int(Date().timeIntervalSince1970)
            let data: [[String: Any]] = LocalASREngine.availableModels().map {
                [
                    "id": $0.id, "object": "model", "created": created, "owned_by": "voicecapture",
                    "title": $0.title, "default": $0.id == defaultID,
                ]
            }
            return HTTPResponse.json(200, ["object": "list", "data": data])
        case ("POST", "/v1/audio/transcriptions"), ("POST", "/audio/transcriptions"):
            return await transcribe(request)
        default:
            return HTTPResponse.error(
                404, "not found: \(request.method) \(request.path)", type: "not_found")
        }
    }

    private func transcribe(_ request: HTTPRequest) async -> HTTPResponse {
        var fields = request.query
        var audio: Data?
        var filename = "audio"

        let contentType = request.headers["content-type"] ?? ""
        if contentType.lowercased().hasPrefix("multipart/form-data") {
            guard let boundary = Multipart.boundary(from: contentType) else {
                return HTTPResponse.error(400, "multipart boundary is missing")
            }
            for part in Multipart.parse(request.body, boundary: boundary) {
                if part.name == "file" || (part.filename != nil && audio == nil) {
                    audio = part.data
                    filename = part.filename ?? filename
                } else {
                    fields[part.name] = String(decoding: part.data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        } else if !request.body.isEmpty {
            // Raw upload: body is the audio file itself, parameters in the query string.
            audio = request.body
            filename = "audio." + Self.fileExtension(forMIME: contentType)
        }

        guard let audio, !audio.isEmpty else {
            return HTTPResponse.error(400, "field 'file' with audio is required")
        }
        let format = (fields["response_format"] ?? "json").lowercased()
        guard ["json", "text", "verbose_json"].contains(format) else {
            return HTTPResponse.error(400, "response_format must be json, text or verbose_json")
        }

        guard await gate.acquire(limit: Self.maxQueuedRequests) else {
            return HTTPResponse.error(
                503, "server busy: too many queued requests", type: "server_busy")
        }
        let started = Date()
        do {
            let result = try await engine.transcribe(
                LocalASRRequest(
                    audio: audio, filename: filename, model: fields["model"],
                    language: fields["language"]))
            await gate.release()
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            NSLog(
                "[Server] %@: %.1f с аудио за %d мс, %d символов", result.model, result.duration,
                ms,
                result.text.count)
            switch format {
            case "text":
                return HTTPResponse.text(200, result.text)
            case "verbose_json":
                var body = Self.jsonBody(result, ms: ms)
                body["task"] = "transcribe"
                body["language"] = result.language
                body["segments"] = [
                    [
                        "id": 0, "start": 0,
                        "end": NSDecimalNumber(string: String(format: "%.3f", result.duration)),
                        "text": result.text,
                    ]
                ]
                return HTTPResponse.json(200, body)
            default:
                return HTTPResponse.json(200, Self.jsonBody(result, ms: ms))
            }
        } catch {
            await gate.release()
            NSLog("[Server] Ошибка: \(error.localizedDescription)")
            if let e = error as? LocalASRError {
                return HTTPResponse.error(e.status, e.localizedDescription, type: e.type)
            }
            return HTTPResponse.error(500, error.localizedDescription, type: "server_error")
        }
    }

    private static func jsonBody(_ result: LocalASRResult, ms: Int) -> [String: Any] {
        [
            "text": result.text, "model": result.model,
            // NSDecimalNumber keeps "3.751" instead of 3.7509999999999999 in JSON.
            "duration": NSDecimalNumber(string: String(format: "%.3f", result.duration)),
            "processing_ms": ms,
        ]
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static func fileExtension(forMIME mime: String) -> String {
        let m = mime.lowercased().split(separator: ";").first.map(String.init) ?? ""
        switch m.trimmingCharacters(in: .whitespaces) {
        case "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave": return "wav"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac": return "m4a"
        case "audio/ogg", "audio/opus": return "ogg"
        case "audio/webm", "video/webm": return "webm"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/aiff", "audio/x-aiff": return "aiff"
        case "audio/x-caf": return "caf"
        default: return "bin"
        }
    }
}

// MARK: - Serial gate (one recognition at a time, FIFO)

actor AsyncSerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Returns false when more than `limit` requests are already running or queued.
    func acquire(limit: Int) async -> Bool {
        if !busy {
            busy = true
            return true
        }
        guard waiters.count + 1 < limit else { return false }
        await withCheckedContinuation { waiters.append($0) }
        return true
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - HTTP primitives

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
}

struct HTTPResponse {
    let status: Int
    let contentType: String?
    let body: Data

    static func json(_ status: Int, _ object: Any) -> HTTPResponse {
        let data =
            (try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return HTTPResponse(
            status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    static func text(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(
            status: status, contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
    }

    static func error(_ status: Int, _ message: String, type: String = "invalid_request_error")
        -> HTTPResponse
    {
        json(status, ["error": ["message": message, "type": type, "code": status]])
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 100: return "Continue"
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

/// One request per connection (`Connection: close`) — simple and enough for local clients.
private final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onRequest: (HTTPRequest, HTTPConnection) -> Void
    private var buffer = Data()
    private var head: (method: String, target: String, headers: [String: String], length: Int)?
    private var finished = false
    private var corsOrigin: String?
    private var timeout: DispatchWorkItem?

    private static let headerLimit = 64 * 1024
    private static let localHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    init(
        connection: NWConnection, queue: DispatchQueue,
        onRequest: @escaping (HTTPRequest, HTTPConnection) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.onRequest = onRequest
    }

    /// The connection's handlers hold `self` strongly; the cycle is broken in `close()`.
    func start() {
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        connection.start(queue: queue)
        // Upload deadline; recognition time itself is not limited here.
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.send(HTTPResponse.error(408, "request upload timed out"))
        }
        timeout = work
        queue.asyncAfter(deadline: .now() + 300, execute: work)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            data, _, isComplete, error in
            guard !self.finished else { return }
            if let data { self.buffer.append(data) }
            if error != nil {
                self.close()
                return
            }
            self.process()
            guard !self.finished else { return }
            if isComplete {
                self.close()
            } else {
                self.receive()
            }
        }
    }

    private func process() {
        if head == nil {
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > Self.headerLimit {
                    send(HTTPResponse.error(431, "headers too large"))
                }
                return
            }
            let text = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            buffer = Data(buffer[end.upperBound...])
            guard parseHead(text) else { return }
        }
        guard let head, buffer.count >= head.length else { return }
        finished = true
        timeout?.cancel()
        let body = Data(buffer.prefix(head.length))
        buffer = Data()
        let (path, query) = Self.splitTarget(head.target)
        onRequest(
            HTTPRequest(
                method: head.method, path: path, query: query, headers: head.headers, body: body),
            self)
    }

    /// Returns false if a response was already sent.
    private func parseHead(_ text: String) -> Bool {
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else {
            send(HTTPResponse.error(400, "malformed request line"))
            return false
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        // DNS-rebinding protection: Host must be a loopback name.
        if let host = headers["host"], !Self.localHosts.contains(Self.hostOnly(host)) {
            send(HTTPResponse.error(403, "only local Host is allowed", type: "forbidden"))
            return false
        }
        // Browser protection: foreign web pages may not call the local server.
        if let origin = headers["origin"] {
            let originHost = URL(string: origin)?.host?.lowercased() ?? ""
            guard
                Self.localHosts.contains(originHost) || Self.localHosts.contains("[\(originHost)]")
            else {
                send(HTTPResponse.error(403, "origin \(origin) is not allowed", type: "forbidden"))
                return false
            }
            corsOrigin = origin
        }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            send(HTTPResponse.error(411, "chunked upload is not supported, send Content-Length"))
            return false
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else {
            send(HTTPResponse.error(400, "invalid Content-Length"))
            return false
        }
        guard length <= LocalASRServer.maxBodyBytes else {
            send(HTTPResponse.error(413, "file is larger than 200 MB"))
            return false
        }
        if headers["expect"]?.lowercased() == "100-continue" {
            connection.send(
                content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                completion: .contentProcessed { _ in })
        }
        head = (String(requestLine[0]).uppercased(), String(requestLine[1]), headers, length)
        return true
    }

    func send(_ response: HTTPResponse) {
        queue.async { [self] in
            finished = true
            timeout?.cancel()
            var header = "HTTP/1.1 \(response.status) \(HTTPResponse.reason(response.status))\r\n"
            if let type = response.contentType { header += "Content-Type: \(type)\r\n" }
            header += "Content-Length: \(response.body.count)\r\n"
            header += "Connection: close\r\n"
            header += "Server: VoiceCapture/\(LocalASRServer.appVersion)\r\n"
            if let origin = corsOrigin {
                header += "Access-Control-Allow-Origin: \(origin)\r\n"
                header += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
                header += "Access-Control-Allow-Headers: Authorization, Content-Type\r\n"
                header += "Vary: Origin\r\n"
            }
            header += "\r\n"
            var data = Data(header.utf8)
            data.append(response.body)
            connection.send(
                content: data,
                completion: .contentProcessed { _ in self.close() })
        }
    }

    private var closed = false

    private func close() {
        guard !closed else { return }
        closed = true
        finished = true
        timeout?.cancel()
        timeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private static func hostOnly(_ host: String) -> String {
        let h = host.lowercased()
        if h.hasPrefix("[") {
            return h.firstIndex(of: "]").map { String(h[...$0]) } ?? h
        }
        return h.split(separator: ":").first.map(String.init) ?? h
    }

    private static func splitTarget(_ target: String) -> (String, [String: String]) {
        guard let components = URLComponents(string: target) else { return (target, [:]) }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        var path = components.path
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return (path.isEmpty ? "/" : path, query)
    }
}

// MARK: - multipart/form-data

enum Multipart {
    struct Part {
        let name: String
        let filename: String?
        let data: Data
    }

    static func boundary(from contentType: String) -> String? {
        for item in contentType.split(separator: ";") {
            let pair = item.trimmingCharacters(in: .whitespaces)
            guard pair.lowercased().hasPrefix("boundary=") else { continue }
            var value = String(pair.dropFirst("boundary=".count))
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            return value.isEmpty ? nil : value
        }
        return nil
    }

    static func parse(_ body: Data, boundary: String) -> [Part] {
        let open = Data(("--" + boundary).utf8)
        let separator = Data(("\r\n--" + boundary).utf8)
        let crlf = Data("\r\n".utf8)
        let headerEnd = Data("\r\n\r\n".utf8)
        let dashes = Data("--".utf8)

        guard let first = body.range(of: open) else { return [] }
        var parts: [Part] = []
        var cursor = first.upperBound
        while cursor < body.endIndex {
            if body[cursor...].starts(with: dashes) { break }
            if body[cursor...].starts(with: crlf) { cursor += crlf.count }
            guard let next = body.range(of: separator, in: cursor..<body.endIndex) else { break }
            let chunk = body[cursor..<next.lowerBound]
            if let split = chunk.range(of: headerEnd) {
                let headers = String(
                    decoding: chunk[chunk.startIndex..<split.lowerBound], as: UTF8.self)
                let (name, filename) = disposition(headers)
                if let name {
                    parts.append(
                        Part(name: name, filename: filename, data: Data(chunk[split.upperBound...]))
                    )
                }
            }
            cursor = next.upperBound
        }
        return parts
    }

    private static func disposition(_ headers: String) -> (String?, String?) {
        var name: String?
        var filename: String?
        for line in headers.components(separatedBy: "\r\n")
        where line.lowercased().hasPrefix("content-disposition:") {
            for item in line.split(separator: ";").dropFirst() {
                let pair = item.trimmingCharacters(in: .whitespaces)
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let key = pair[..<eq].lowercased()
                var value = String(pair[pair.index(after: eq)...])
                if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                if key == "name" { name = value }
                if key == "filename" { filename = value }
            }
        }
        return (name, filename)
    }
}
