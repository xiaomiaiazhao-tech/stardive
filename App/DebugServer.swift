#if DEBUG
import Foundation
import Network
import CryptoKit
import ActionModels
import UIKit

enum AppState {
    @MainActor static var current: String {
        switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }
}

/// A loopback-only HTTP endpoint for development: a paired computer reaches it over the cable
/// (`iproxy 8201:8201`) to read session state, start or stop a session, and hand the app its
/// API keys. Debug builds only.
///
///     GET  /status                session state and the recent session log
///     GET  /look                  what the loop sees: the element list and timings
///     POST /start                 start a session (the app must be in front)
///     POST /start-without-speech  start one that recognises no speech, for scripted tests
///     POST /stop                  stop the session
///     POST /secrets               JSON object of secret name to value, stored in the Keychain
///     POST /utterance             the body is handled as if it had been spoken
///     POST /partial               the body is handled as speech still in progress
///     POST /cancel                cancel a pending risky action
@MainActor
final class DebugServer {
    static let shared = DebugServer()
    private var listener: NWListener?

    func start(port: UInt16 = 8201) {
        guard listener == nil, let port = NWEndpoint.Port(rawValue: port) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters, on: port) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                connection.start(queue: .main)
                self?.read(connection, buffer: Data())
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    /// Reads until the headers and the declared body have arrived, then answers.
    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if let request = Request(buffer) {
                    await self.answer(request, on: connection)
                } else if isComplete || error != nil || buffer.count > 2_097_152 {
                    connection.cancel()
                } else {
                    self.read(connection, buffer: buffer)
                }
            }
        }
    }

    private func answer(_ request: Request, on connection: NWConnection) async {
        let body = await Self.route(request)
        let payload = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8)
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(payload)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static var challenge: String?
    private static func configure(_ data: Data) -> [String:Any] {
        guard let nonce = challenge,
              let envelope = try? JSONDecoder().decode([String:Data].self, from:data),
              let payload = envelope["payload"], let signature = envelope["signature"],
              let pairingKey = Bundle.main.object(forInfoDictionaryKey: "StardiveMacPublicKey") as? String,
              !pairingKey.isEmpty,
              let raw = Data(base64Encoded: pairingKey.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")),
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation:raw),
              verifier.isValidSignature(signature, for:payload),
              let input = try? JSONDecoder().decode([String:String].self, from:payload),
              input["nonce"] == nonce else {return ["error":"Mac 配对校验失败，请重新连接。"]}
        challenge = nil
        let old = ModelProfile.load()
        func details(_ profile: ModelProfile?) -> [String:Any] {
            ["address":profile?.endpoint.absoluteString ?? "", "model":profile?.model ?? "", "saved":profile != nil]
        }
        if input["action"] == "read" {return details(old)}
        guard input["action"] == "save", !SessionController.shared.isRunning, AppState.current == "active" else {
            return ["error":"请在 iPhone 打开 Stardive 首页并停止当前会话。"]
        }
        guard let url = CustomEndpoint.resolve(input["address"] ?? "") else {return ["error":"请填写有效的 HTTPS 接口地址。"]}
        let model = (input["model"] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        guard !model.isEmpty else {return ["error":"请填写模型 ID。"]}
        var key = (input["key"] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        if key.isEmpty, old?.endpoint == url {key = old?.key ?? ""}
        guard !key.isEmpty, key.utf8.allSatisfy({(33...126).contains($0)}) else {
            return ["error":"新增或切换地址时，请填写该服务的 API Key，不能含空格或换行。"]
        }
        let profile = ModelProfile(endpoint:url,model:model,key:key)
        guard let json = try? JSONEncoder().encode(profile),
              SecretStore.set(String(decoding:json,as:UTF8.self),for:.customModel),
              let stored = ModelProfile.load(), stored.endpoint == url, stored.key == key, stored.model == model else {
            return ["error":"手机钥匙串写入或回读失败。"]
        }
        ModelProfile.isCustom = true
        NotificationCenter.default.post(name:.init("USBProfileSaved"),object:nil)
        return details(stored)
    }

    private static func route(_ request: Request) async -> [String: Any] {
        let session = SessionController.shared
        if (request.method, request.path) == ("GET", "/look") { return await session.look() }
        switch (request.method, request.path) {
        case ("GET", "/model-challenge"):
            let nonce = UUID().uuidString
            challenge = nonce
            return ["nonce":nonce]
        case ("POST", "/model-config"):
            return configure(request.body)
        case ("POST", "/retry-last"):
            guard let last = session.recent.first, request.body == Data(last.text.utf8),
                  session.interrupted == nil, session.design == nil else { return ["accepted":false] }
            return ["accepted":session.resend(last)]
        case ("POST", "/long-task"):
            guard !session.isRunning, !session.isStarting else { return ["accepted":false] }
            session.longTask = request.body == Data("1".utf8)
            return ["accepted":true]
        case ("POST", "/ui-only"):
            guard !session.isRunning, !session.isStarting else { return ["accepted":false] }
            session.uiOnly = request.body == Data("1".utf8)
            return ["accepted":true]
        case ("POST", "/verify-after"):
            guard !session.isRunning, !session.isStarting, session.design != nil || session.uiOnly else { return ["accepted": false] }
            session.verifyAfter = String(decoding: request.body, as: UTF8.self)
            return ["accepted":true]
        case ("POST", "/design"):
            return ["accepted": session.setDesign(request.body.isEmpty ? nil : request.body)]
        case ("POST", "/start"):
            await session.start()
        case ("POST", "/start-without-speech"):
            await session.start(listening: false)
        case ("POST", "/stop"):
            await session.stop()
        case ("POST", "/secrets"):
            let values = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: String] ?? [:]
            for (key, value) in values {
                guard let name = SecretStore.Name(rawValue: key), name != .customModel, !value.isEmpty else { continue }
                SecretStore.set(value, for: name)
            }
        case ("POST", "/utterance"):
            await session.inject(utterance: String(decoding: request.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        case ("POST", "/partial"):
            await session.inject(partial: String(decoding: request.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        case ("POST", "/cancel"):
            await session.cancelConfirmation()
        default:
            break
        }
        return session.status()
    }

    /// A parsed HTTP request; nil until the whole body has arrived.
    private struct Request {
        let method: String
        let path: String
        let body: Data

        init?(_ data: Data) {
            guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let head = String(decoding: data[..<split.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ").map(String.init) ?? []
            guard parts.count >= 2 else { return nil }
            let length = lines.dropFirst()
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            let received = data[split.upperBound...]
            guard length >= 0, received.count >= length else { return nil }
            method = parts[0]
            path = parts[1]
            body = Data(received.prefix(length))
        }
    }
}
#else
enum AppState {
    @MainActor static var current: String { "" }
}
#endif
