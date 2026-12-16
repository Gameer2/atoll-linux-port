/*
 * Atoll (DynamicIsland) — Claude notch bridge
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * A tiny HTTP endpoint that Claude Code hooks (and Codex `notify`) post to.
 *
 * Safety:
 *  - Bound to the loopback address only, and every peer is checked again.
 *  - Every request must carry the secret from ~/.atoll/claude-token (0600),
 *    so a web page or another user cannot drive approvals.
 *  - If anything goes wrong the hook gets an empty answer and Claude Code
 *    falls back to its own permission prompt. Nothing blocks on Atoll.
 */

import Foundation
import Network
import Security

@MainActor
final class ClaudeNotchServer {
    static let shared = ClaudeNotchServer()
    static let port: UInt16 = 47823

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.ebullioscopic.Atoll.claude-notch", qos: .userInitiated)
    private(set) var token: String = ""

    private init() {}

    // MARK: Token

    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".atoll", isDirectory: true)
    }

    static var tokenURL: URL { supportDirectory.appendingPathComponent("claude-token") }

    private func loadOrCreateToken() -> String {
        let fm = FileManager.default
        let dir = Self.supportDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let existing = try? String(contentsOf: Self.tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), existing.count >= 32 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let fresh = bytes.map { String(format: "%02x", $0) }.joined()
        fm.createFile(atPath: Self.tokenURL.path, contents: Data(fresh.utf8), attributes: [.posixPermissions: 0o600])
        return fresh
    }

    // MARK: Lifecycle

    func start() {
        guard listener == nil else { return }
        token = loadOrCreateToken()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
        do {
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    Task { @MainActor in
                        self?.listener?.cancel()
                        self?.listener = nil
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        self?.start()
                    }
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("[ClaudeNotch] could not start listener: \(error)")
        }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard Self.isLoopback(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private nonisolated static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address == .loopback
        case .ipv6(let address): return address == .loopback
        case .name(let name, _): return name == "localhost" || name == "127.0.0.1"
        @unknown default: return false
        }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if buffer.count > 2_000_000 || error != nil {
                    connection.cancel()
                    return
                }
                switch Self.parse(buffer) {
                case .incomplete:
                    if isComplete { connection.cancel() } else { self.receive(on: connection, buffer: buffer) }
                case .invalid:
                    self.respond(connection, status: 400, body: "")
                case let .request(headers, body):
                    self.handle(headers: headers, body: body, connection: connection)
                }
            }
        }
    }

    private enum ParseResult {
        case incomplete
        case invalid
        case request(headers: [String: String], body: Data)
    }

    private nonisolated static func parse(_ data: Data) -> ParseResult {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: data[data.startIndex..<range.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, requestLine.hasPrefix("POST /claude ") else { return .invalid }
        lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = range.upperBound
        guard data.count - bodyStart >= length else { return .incomplete }
        return .request(headers: headers, body: data.subdata(in: bodyStart..<(bodyStart + length)))
    }

    private func handle(headers: [String: String], body: Data, connection: NWConnection) {
        guard Self.constantTimeEquals(headers["x-atoll-token"] ?? "", token) else {
            respond(connection, status: 403, body: "")
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            respond(connection, status: 400, body: "")
            return
        }
        ClaudeNotchStore.shared.receive(event: object) { [weak self] reply in
            self?.respond(connection, status: 200, body: reply ?? "")
        }
    }

    private func respond(_ connection: NWConnection, status: Int, body: String) {
        let reason = status == 200 ? "OK" : (status == 403 ? "Forbidden" : "Bad Request")
        let payload = Data(body.utf8)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(payload)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private nonisolated static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count, !y.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
