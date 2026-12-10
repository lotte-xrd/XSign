import Foundation
import Network
import UIKit

// MARK: - Link de instalação de um app assinado no iPhone

/// Apps assinados no iPhone guardam um link `xsign-local://install?...` em vez
/// do link do servidor. Na hora de instalar, a IPA é servida por um servidor
/// HTTP local (só 127.0.0.1) e o servidor do XSign entrega apenas o manifesto
/// (uns poucos bytes: o iOS exige o manifesto em https). A IPA não sai do iPhone.
enum LocalInstall {
    static let scheme = "xsign-local"

    static func makeURL(file: String, bundleID: String, version: String, title: String) -> String {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "install"
        c.queryItems = [
            URLQueryItem(name: "file", value: file),
            URLQueryItem(name: "bundle", value: bundleID),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "title", value: title),
        ]
        return c.string ?? "\(scheme)://install"
    }

    static func isLocal(_ url: String?) -> Bool {
        url?.hasPrefix("\(scheme)://") == true
    }

    private static func value(_ name: String, in url: String) -> String? {
        URLComponents(string: url)?.queryItems?.first(where: { $0.name == name })?.value
    }

    static func fileURL(of url: String) -> URL? {
        guard let file = value("file", in: url), !file.isEmpty else { return nil }
        return Paths.resolve(file)
    }

    /// O arquivo assinado ainda está no aparelho?
    static func fileExists(_ url: String) -> Bool {
        guard let file = fileURL(of: url) else { return false }
        return FileManager.default.fileExists(atPath: file.path)
    }

    /// Sobe o servidor local e monta o link itms-services:// para abrir agora.
    static func itmsURL(for url: String) async throws -> URL {
        guard let file = fileURL(of: url), FileManager.default.fileExists(atPath: file.path) else {
            throw NSError(domain: "XSign.Install", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: L.tr("install.local.missing")])
        }
        let ipaURL = try await LocalInstallServer.shared.publish(file)
        let base = (UserDefaults.standard.string(forKey: "xsign.serverURL") ?? "https://exploiting-ios.online")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        var manifest = URLComponents(string: "\(base)/api/xsign/local-manifest")
        manifest?.queryItems = [
            URLQueryItem(name: "ipa", value: ipaURL.absoluteString),
            URLQueryItem(name: "bundle", value: value("bundle", in: url) ?? ""),
            URLQueryItem(name: "version", value: value("version", in: url) ?? "1.0"),
            URLQueryItem(name: "title", value: value("title", in: url) ?? "App"),
        ]
        guard let manifestString = manifest?.url?.absoluteString,
              manifestString.hasPrefix("https://") else {
            throw NSError(domain: "XSign.Install", code: -5,
                          userInfo: [NSLocalizedDescriptionKey: L.tr("signlog.error.badServer")])
        }
        // O link inteiro do manifesto vai como um só parâmetro.
        let encoded = manifestString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? manifestString
        guard let itms = URL(string: "itms-services://?action=download-manifest&url=\(encoded)") else {
            throw NSError(domain: "XSign.Install", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "URL de instalação inválida."])
        }
        return itms
    }
}

// MARK: - Servidor HTTP local (só 127.0.0.1)

/// Entrega a IPA assinada ao instalador do iOS pela interface de loopback.
/// Não usa a rede: nem pede a permissão de "rede local".
final class LocalInstallServer: @unchecked Sendable {
    static let shared = LocalInstallServer()

    private let queue = DispatchQueue(label: "xsign.local-install-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var files: [String: URL] = [:]
    private var activeTransfers = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// Publica o arquivo e devolve o endereço http://127.0.0.1:porta/… dele.
    func publish(_ file: URL) async throws -> URL {
        let port = try await start()
        let token = UUID().uuidString.lowercased()
        register(token, file)
        // Mantém o app vivo uns instantes enquanto o iOS pergunta e começa a baixar.
        beginBackground()
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/app.ipa") else {
            throw URLError(.badURL)
        }
        return url
    }

    // MARK: Ciclo de vida

    private func register(_ token: String, _ file: URL) {
        lock.lock()
        files[token] = file
        lock.unlock()
    }

    /// A porta se o servidor já está no ar; senão derruba o que sobrou.
    private func readyPortOrReset() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        if let listener, listener.state == .ready, port != 0 { return port }
        listener?.cancel()
        listener = nil
        port = 0
        return nil
    }

    private func adopt(_ newListener: NWListener) {
        lock.lock()
        listener = newListener
        lock.unlock()
    }

    private func setPort(_ value: UInt16) {
        lock.lock()
        port = value
        lock.unlock()
    }

    private func start() async throws -> UInt16 {
        if let ready = readyPortOrReset() { return ready }

        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: params, on: .any)

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = OneShot()
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                switch state {
                case .ready:
                    let port = newListener?.port?.rawValue ?? 0
                    self?.setPort(port)
                    if once.fire() {
                        if port == 0 { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
                        else { continuation.resume(returning: port) }
                    }
                case .failed(let error):
                    self?.reset(newListener)
                    if once.fire() { continuation.resume(throwing: error) }
                case .cancelled:
                    self?.reset(newListener)
                    if once.fire() { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            adopt(newListener)
            newListener.start(queue: queue)
        }
    }

    private func reset(_ failed: NWListener?) {
        lock.lock()
        if let failed, listener === failed {
            listener = nil
            port = 0
        }
        lock.unlock()
    }

    private func beginBackground() {
        DispatchQueue.main.async { [self] in
            guard backgroundTask == .invalid else { return }
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "xsign-local-install") { [weak self] in
                self?.endBackground()
            }
        }
    }

    private func endBackground() {
        DispatchQueue.main.async { [self] in
            guard backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: HTTP

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHead(connection, buffer: Data())
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                self.respond(connection, head: head)
            } else if error != nil || isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.receiveHead(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return sendStatus(connection, 400, "Bad Request") }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        guard method == "GET" || method == "HEAD" else { return sendStatus(connection, 405, "Method Not Allowed") }
        let token = path.split(separator: "/").first.map(String.init) ?? ""
        lock.lock()
        let file = files[token]
        lock.unlock()
        guard let file, let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 else {
            return sendStatus(connection, 404, "Not Found")
        }

        // Range opcional (bytes=início-fim).
        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        if let range = headers["range"], range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 2 {
                if bounds[0].isEmpty, let suffix = Int64(bounds[1]), suffix > 0 {
                    start = max(0, size - suffix)
                } else if let s = Int64(bounds[0]) {
                    start = s
                    if let e = Int64(bounds[1]) { end = min(e, size - 1) }
                }
                partial = true
            }
            if start > end || start >= size {
                return sendRaw(connection, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            }
        }

        let length = end - start + 1
        var response = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: application/octet-stream\r\n"
        response += "Content-Length: \(length)\r\n"
        response += "Accept-Ranges: bytes\r\n"
        if partial { response += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        response += "Connection: close\r\n\r\n"

        if method == "HEAD" { return sendRaw(connection, response) }

        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return sendStatus(connection, 500, "Internal Server Error")
        }
        do { try handle.seek(toOffset: UInt64(start)) } catch {
            try? handle.close()
            return sendStatus(connection, 500, "Internal Server Error")
        }
        transferStarted()
        // isComplete: false, senão o iOS fecha o envio logo depois do cabeçalho.
        connection.send(content: Data(response.utf8), contentContext: .defaultMessage, isComplete: false,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                try? handle.close()
                connection.cancel()
                self.transferEnded()
                return
            }
            self.stream(connection, handle: handle, remaining: length)
        })
    }

    /// Manda o arquivo em pedaços de 1 MB, um depois do outro (sem encher a memória).
    private func stream(_ connection: NWConnection, handle: FileHandle, remaining: Int64) {
        let piece: Data
        do {
            piece = try autoreleasepool { try handle.read(upToCount: Int(min(remaining, 1024 * 1024))) ?? Data() }
        } catch {
            try? handle.close()
            connection.cancel()
            transferEnded()
            return
        }
        let left = remaining - Int64(piece.count)
        let last = piece.isEmpty || left <= 0
        connection.send(content: piece, contentContext: .defaultMessage, isComplete: last,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil || last {
                try? handle.close()
                if error != nil { connection.cancel() }
                else { self.queue.asyncAfter(deadline: .now() + 1) { connection.cancel() } }
                self.transferEnded()
                return
            }
            self.stream(connection, handle: handle, remaining: left)
        })
    }

    private func transferStarted() {
        lock.lock()
        activeTransfers += 1
        lock.unlock()
        beginBackground()
    }

    private func transferEnded() {
        lock.lock()
        activeTransfers = max(0, activeTransfers - 1)
        let idle = activeTransfers == 0
        lock.unlock()
        // Dá um tempo para o iOS terminar de instalar antes de soltar o app.
        if idle {
            queue.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillIdle = self.activeTransfers == 0
                self.lock.unlock()
                if stillIdle { self.endBackground() }
            }
        }
    }

    private func sendStatus(_ connection: NWConnection, _ code: Int, _ text: String) {
        sendRaw(connection, "HTTP/1.1 \(code) \(text)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    }

    private func sendRaw(_ connection: NWConnection, _ text: String) {
        connection.send(content: Data(text.utf8), contentContext: .defaultMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}
