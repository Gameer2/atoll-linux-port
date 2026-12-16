/*
 * Atoll (DynamicIsland) — Claude notch bridge
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * A tiny HTTP endpoint that Claude Code hooks post to.
 *
 * Safety:
 *  - A Unix socket at ~/.atoll/claude.sock, inside a 0700 folder, instead of
 *    a TCP port. Other user accounts cannot reach it, and nothing else can sit
 *    on a port pretending to be Atoll and answer "allow".
 *  - Every request must also carry the secret from ~/.atoll/claude-token
 *    (0600). The hook sends it from a 0600 header file, never on the command
 *    line, so it does not show up in the process list.
 *  - Requests are size- and time-limited, and malformed input is rejected
 *    before anything is trusted.
 *  - If anything goes wrong the hook gets an empty answer and Claude Code
 *    falls back to its own permission prompt. Nothing blocks on Atoll.
 */

import Foundation
import Network
import Security

@MainActor
final class ClaudeNotchServer {
    static let shared = ClaudeNotchServer()

    private static let maxBodyBytes = 1_000_000
    private static let maxConnections = 32
    private static let requestTimeout: TimeInterval = 10

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.ebullioscopic.Atoll.claude-notch", qos: .userInitiated)
    private(set) var token: String = ""
    private var openConnections: Set<ObjectIdentifier> = []

    private init() {}

    // MARK: Files

    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".atoll", isDirectory: true)
    }

    static var tokenURL: URL { supportDirectory.appendingPathComponent("claude-token") }
    static var headerURL: URL { supportDirectory.appendingPathComponent("claude-header") }
    static var socketURL: URL { supportDirectory.appendingPathComponent("claude.sock") }

    private func prepareDirectory() -> Bool {
        let fm = FileManager.default
        let dir = Self.supportDirectory
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dir.path, isDirectory: &isDir) {
            // Refuse a symlink or a plain file where our private folder should be.
            let attrs = try? fm.attributesOfItem(atPath: dir.path)
            if !isDir.boolValue || (attrs?[.type] as? FileAttributeType) == .typeSymbolicLink { return false }
        } else {
            do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return false }
        }
        return chmod(dir.path, 0o700) == 0
    }

    private func loadOrCreateToken() -> String? {
        if let existing = try? String(contentsOf: Self.tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count == 64, existing.allSatisfy(\.isHexDigit) {
            chmod(Self.tokenURL.path, 0o600)
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func writePrivate(_ text: String, to url: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else { return false }
        return chmod(url.path, 0o600) == 0
    }

    // MARK: Lifecycle

    func start() {
        guard listener == nil else { return }
        guard prepareDirectory(), let token = loadOrCreateToken(),
              writePrivate(token, to: Self.tokenURL),
              writePrivate("X-Atoll-Token: \(token)\n", to: Self.headerURL) else {
            NSLog("[ClaudeNotch] could not prepare ~/.atoll; Claude notch stays off")
            return
        }
        self.token = token
        unlink(Self.socketURL.path)

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .unix(path: Self.socketURL.path)
        do {
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        chmod(Self.socketURL.path, 0o600)
                    case .failed:
                        self?.listener?.cancel()
                        self?.listener = nil
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        self?.start()
                    default:
                        break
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
        guard case .unix = connection.endpoint, openConnections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        openConnections.insert(id)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                Task { @MainActor in self?.openConnections.remove(id) }
            default:
                break
            }
        }
        connection.start(queue: queue)

        // A client that never finishes its request is dropped.
        let deadline = DispatchWorkItem { [weak connection] in connection?.cancel() }
        queue.asyncAfter(deadline: .now() + Self.requestTimeout, execute: deadline)
        receive(on: connection, buffer: Data(), deadline: deadline)
    }

    private func receive(on connection: NWConnection, buffer: Data, deadline: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if buffer.count > Self.maxBodyBytes + 8_192 || error != nil {
                    connection.cancel()
                    return
                }
                switch Self.parse(buffer) {
                case .incomplete:
                    if isComplete { connection.cancel() } else { self.receive(on: connection, buffer: buffer, deadline: deadline) }
                case .invalid:
                    deadline.cancel()
                    self.respond(connection, status: 400, body: "")
                case let .request(headers, body):
                    deadline.cancel()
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
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 8_192 ? .invalid : .incomplete
        }
        guard let head = String(data: data[data.startIndex..<range.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, requestLine.hasPrefix("POST /claude ") else { return .invalid }
        lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard headers[key] == nil else { return .invalid } // no duplicate headers
            headers[key] = value
        }
        if headers["transfer-encoding"] != nil { return .invalid }
        guard let lengthText = headers["content-length"],
              lengthText.allSatisfy(\.isASCII), lengthText.allSatisfy(\.isNumber),
              let length = Int(lengthText), length >= 0, length <= maxBodyBytes else { return .invalid }
        let bodyStart = range.upperBound
        let available = data.endIndex - bodyStart
        guard available >= length else { return .incomplete }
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
        let agent: NotchAgent = headers["x-atoll-agent"] == "codex" ? .codex : .claude
        ClaudeNotchStore.shared.receive(event: object, agent: agent) { [weak self] reply in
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
