import AuthenticationServices
import CryptoKit
import Foundation
import Network
import Security
import UIKit

/// Sign in with ChatGPT, so the driver's own ChatGPT plan powers Yard Link's
/// AI features. Everything runs on the phone: the sign-in, the tokens (kept
/// in the Keychain, never sent to the Yard Link server) and the requests to
/// OpenAI's Responses API. Follows OpenAI's open-source "ChatGPT plan usage"
/// flow: a dynamically registered client, PKCE, and a loopback callback on
/// 127.0.0.1 served by the app itself while the sign-in sheet is open.
@MainActor
final class ChatGPTLink: ObservableObject {
    static let shared = ChatGPTLink()

    /// What is saved for the connected ChatGPT account.
    struct Account: Codable, Equatable {
        let email: String
        let subject: String
        /// The client ID OpenAI issued at registration (`oaiapp_…`), reused to sign in again.
        let clientId: String
        var idToken: String?
        var accessToken: String?
        var refreshToken: String?
        var expiresAt: Date?
        var scopes: [String]

        /// The driver allowed their plan to be used, and the tokens still work.
        var canUsePlan: Bool { accessToken != nil && scopes.contains(ChatGPTLink.planScope) }
    }

    struct Model: Decodable, Hashable, Identifiable {
        let slug: String
        let displayName: String?
        let visibility: String?

        var id: String { slug }
        var title: String { displayName ?? slug }

        enum CodingKeys: String, CodingKey {
            case slug, visibility
            case displayName = "display_name"
        }
    }

    @Published private(set) var account: Account?
    @Published private(set) var signingIn = false
    @Published private(set) var models: [Model] = []
    @Published var modelSlug: String? {
        didSet { UserDefaults.standard.set(modelSlug, forKey: Self.modelKey) }
    }

    static let manageUsageURL = URL(string: "https://chatgpt.com/settings/usage")!
    nonisolated static let planScope = "chatgpt.tokens.use.direct"

    private static let issuer = "https://auth.openai.com"
    private static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    private static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    private static let jwksURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    private static let configurationURL = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
    private static let resource = "https://api.openai.com/v1"
    private static let scope = "openid profile email offline_access resource.invoke \(planScope)"
    private static let appName = "Yard Link"
    private static let hostKey = "chatgpt.hostId"
    private static let modelKey = "chatgpt.model"
    private static let keychainService = "com.zodyking.yardlink.chatgpt"
    private static let keychainAccount = "account"

    private var refreshing: Task<String, Error>?
    private var authSession: ASWebAuthenticationSession?

    private init() {
        account = Self.loadAccount()
        modelSlug = UserDefaults.standard.string(forKey: Self.modelKey)
    }

    /// This phone's lasting host ID, made once and kept across accounts.
    private var hostId: String {
        if let saved = UserDefaults.standard.string(forKey: Self.hostKey) { return saved }
        let made = "urn:uuid:\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(made, forKey: Self.hostKey)
        return made
    }

    // MARK: Sign in

    /// Opens ChatGPT's sign-in. A driver signing in again keeps the client
    /// already issued to this phone; `reconsent` asks again for plan usage
    /// after it was declined.
    func signIn(reconsent: Bool = false) async throws {
        guard !signingIn else { return }
        signingIn = true
        defer { signingIn = false; authSession = nil }

        let callback = LoopbackCallback()
        let port = try await callback.start()
        defer { callback.stop() }
        let redirect = "http://127.0.0.1:\(port)/auth/callback"

        let verifier = Self.randomToken()
        let state = Self.randomToken()
        let nonce = Self.randomToken()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let returning = account?.clientId

        var query = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: returning ?? "dynamic_agent_client"),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "resource", value: Self.resource),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "ext_agent_host_id", value: hostId),
        ]
        if let account, returning != nil {
            query.append(URLQueryItem(name: "login_hint", value: account.email))
        } else {
            query.append(URLQueryItem(name: "agent_name_hint", value: Self.appName))
        }
        if reconsent { query.append(URLQueryItem(name: "prompt", value: "consent")) }
        var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = query
        guard let url = components.url else { throw ChatGPTError.message("Couldn't open ChatGPT sign-in.") }

        let reply = try await present(url, waitingOn: callback)
        guard reply["state"] == state else { throw ChatGPTError.message("The sign-in reply didn't match. Try again.") }
        if let error = reply["error"] {
            if error == "access_denied" { throw ChatGPTError.cancelled }
            throw ChatGPTError.message(reply["error_description"] ?? "ChatGPT sign-in failed (\(error)).")
        }
        guard let code = reply["code"] else { throw ChatGPTError.message("ChatGPT didn't send a sign-in code.") }
        // A new registration names the issued client; signing in again keeps the one we have.
        let clientId: String
        if let returning {
            if let sent = reply["client_id"], sent != returning {
                throw ChatGPTError.message("The sign-in reply named a different app. Try again.")
            }
            clientId = returning
        } else {
            guard let issued = reply["client_id"], issued != "dynamic_agent_client" else {
                throw ChatGPTError.message("ChatGPT didn't finish registering Yard Link. Try again.")
            }
            clientId = issued
        }

        let tokens = try await tokenRequest([
            "grant_type": "authorization_code",
            "client_id": clientId,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirect,
            "resource": Self.resource,
        ])
        guard let idToken = tokens.idToken else { throw ChatGPTError.message("ChatGPT didn't confirm who signed in.") }
        let identity = try await Self.verify(idToken: idToken, clientId: clientId, nonce: nonce)
        if let account, returning != nil, account.subject != identity.subject {
            throw ChatGPTError.message("That's a different ChatGPT account. Disconnect first to switch accounts.")
        }
        let granted = (tokens.scope ?? reply["scope"] ?? "").split(separator: " ").map(String.init)
        save(Account(
            email: identity.email ?? account?.email ?? "ChatGPT account",
            subject: identity.subject,
            clientId: clientId,
            idToken: idToken,
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            expiresAt: tokens.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) },
            scopes: granted
        ))
        if account?.canUsePlan == true { await loadModels() }
    }

    /// Shows the sign-in in the system browser until the loopback callback
    /// arrives (then closes it) or the driver cancels.
    private func present(_ url: URL, waitingOn callback: LoopbackCallback) async throws -> [String: String] {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.windows.first(where: \.isKeyWindow) }).first
        else { throw ChatGPTError.message("Couldn't open ChatGPT sign-in.") }
        let anchor = PresentationAnchor(window: window)

        return try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            callback.onCallback = { [weak self] items in
                Task { @MainActor in
                    once.resume(.success(items))
                    self?.authSession?.cancel()
                }
            }
            // The browser never reaches this scheme: the reply comes back on the loopback.
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "yardlink-chatgpt") { _, _ in
                Task { @MainActor in once.resume(.failure(ChatGPTError.cancelled)) }
            }
            session.presentationContextProvider = anchor
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            if !session.start() { once.resume(.failure(ChatGPTError.message("Couldn't open ChatGPT sign-in."))) }
        }
    }

    /// Signs out of ChatGPT on this phone and ends the session at OpenAI.
    /// Returns false when OpenAI couldn't confirm it; the driver can then
    /// disconnect Yard Link in ChatGPT's settings.
    @discardableResult
    func disconnect() async -> Bool {
        var confirmed = true
        if let account, let refresh = account.refreshToken {
            confirmed = await revoke(refresh, clientId: account.clientId)
        }
        Self.deleteAccount()
        self.account = nil
        models = []
        return confirmed
    }

    private func revoke(_ token: String, clientId: String) async -> Bool {
        struct Configuration: Decodable { let revocation_endpoint: String? }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) }
            do {
                let (data, _) = try await URLSession.shared.data(from: Self.configurationURL)
                guard let endpoint = try JSONDecoder().decode(Configuration.self, from: data).revocation_endpoint,
                      let url = URL(string: endpoint) else { return false }
                let (_, response) = try await URLSession.shared.data(for: Self.form(url, [
                    "token": token,
                    "token_type_hint": "refresh_token",
                    "client_id": clientId,
                ]))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return true }
                if status < 500 { return false }
            } catch {
                continue
            }
        }
        return false
    }

    // MARK: Tokens

    private struct TokenReply: Decodable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiresIn: Int?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case scope
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case idToken = "id_token"
            case expiresIn = "expires_in"
        }
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenReply {
        let (data, response) = try await URLSession.shared.data(for: Self.form(Self.tokenURL, fields))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw ChatGPTError.token(code ?? "http_\(status)")
        }
        return try JSONDecoder().decode(TokenReply.self, from: data)
    }

    /// A working access token, refreshed when it is about to run out. One
    /// refresh at a time: the refresh token rotates.
    private func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard let account, account.canUsePlan, let token = account.accessToken else { throw ChatGPTError.signInNeeded }
        let fresh = account.expiresAt.map { $0.timeIntervalSinceNow > 120 } ?? true
        if fresh && !forceRefresh { return token }
        if let refreshing { return try await refreshing.value }
        let task = Task { try await self.refresh() }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func refresh() async throws -> String {
        guard var account, let refresh = account.refreshToken else { throw ChatGPTError.signInNeeded }
        do {
            let tokens = try await tokenRequest([
                "grant_type": "refresh_token",
                "client_id": account.clientId,
                "refresh_token": refresh,
                "resource": Self.resource,
            ])
            account.accessToken = tokens.accessToken
            account.refreshToken = tokens.refreshToken ?? refresh
            account.expiresAt = tokens.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) }
            if let scope = tokens.scope { account.scopes = scope.split(separator: " ").map(String.init) }
            if let idToken = tokens.idToken { account.idToken = idToken }
            save(account)
            return tokens.accessToken
        } catch ChatGPTError.token(let code) where Self.deadRefreshCodes.contains(code) {
            // The session ended (signed out, disconnected in ChatGPT, expired):
            // keep the account so signing in again reuses its client.
            account.accessToken = nil
            account.refreshToken = nil
            account.expiresAt = nil
            save(account)
            throw ChatGPTError.signInNeeded
        }
    }

    private static let deadRefreshCodes: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired",
        "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
    ]

    private func save(_ account: Account) {
        self.account = account
        Self.storeAccount(account)
    }

    // MARK: Models and responses

    /// The models this ChatGPT account may use, keeping the driver's choice
    /// when it is still offered.
    func loadModels() async {
        struct List: Decodable {
            struct Entry: Decodable { let id: String }
            let models: [Model]?
            let data: [Entry]?

            var all: [Model] { models ?? (data ?? []).map { Model(slug: $0.id, displayName: nil, visibility: nil) } }
        }
        guard let token = try? await accessToken() else { return }
        var request = URLRequest(url: URL(string: "\(Self.resource)/models")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode(List.self, from: data) else { return }
        models = list.all.filter { $0.visibility == nil || $0.visibility == "list" }
        if modelSlug == nil || !models.contains(where: { $0.slug == modelSlug }) {
            modelSlug = models.first?.slug
        }
    }

    /// Sends one request and streams the reply's text as it is written.
    /// The text only counts once OpenAI says the response completed.
    func respond(instructions: String, input: String, onText: @escaping (String) -> Void) async throws {
        if models.isEmpty { await loadModels() }
        guard let model = modelSlug else { throw ChatGPTError.message("No ChatGPT model is available on this account.") }
        do {
            try await stream(model: model, instructions: instructions, input: input, token: try await accessToken(), onText: onText)
        } catch ChatGPTError.unauthorized {
            // One retry with a fresh token before asking the driver to sign in again.
            try await stream(model: model, instructions: instructions, input: input, token: try await accessToken(forceRefresh: true), onText: onText)
        }
    }

    private func stream(model: String, instructions: String, input: String, token: String, onText: @escaping (String) -> Void) async throws {
        var request = URLRequest(url: URL(string: "\(Self.resource)/responses")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "input": [
                ["role": "developer", "content": instructions],
                ["role": "user", "content": input],
            ],
            "store": false,
            "stream": true,
        ])

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > 16_384 { break }
            }
            throw Self.failure(status: status, body: body)
        }

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload != "[DONE]",
                  let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "response.output_text.delta":
                if let delta = event["delta"] as? String { onText(delta) }
            case "response.completed":
                return
            case "response.failed":
                let error = (event["response"] as? [String: Any])?["error"] as? [String: Any]
                throw Self.failure(code: error?["code"] as? String, message: error?["message"] as? String)
            case "response.incomplete":
                throw ChatGPTError.message("ChatGPT stopped before finishing. Try again.")
            case "error":
                let error = event["error"] as? [String: Any] ?? event
                throw Self.failure(code: error["code"] as? String, message: error["message"] as? String)
            default:
                continue
            }
        }
        throw ChatGPTError.message("ChatGPT's reply was cut off. Try again.")
    }

    private static func failure(status: Int, body: Data) -> ChatGPTError {
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let error = json?["error"] as? [String: Any]
        let detail = json?["detail"] as? String
        if let code = error?["code"] as? String { return failure(code: code, message: error?["message"] as? String) }
        switch status {
        case 401: return .unauthorized
        case 403: return .message(detail ?? "ChatGPT refused the request here.")
        case 429: return .usageLimit
        case 503: return .message("ChatGPT plan usage is unavailable right now. Try again in a minute.")
        default: return .message(detail ?? (error?["message"] as? String) ?? "ChatGPT request failed (\(status)).")
        }
    }

    private static func failure(code: String?, message: String?) -> ChatGPTError {
        switch code {
        case "subscription_sharing_usage_limit_exceeded": return .usageLimit
        case "subscription_sharing_user_not_eligible":
            return .message("This ChatGPT plan can't be used in Yard Link. It needs an eligible Plus or Pro plan.")
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
            return .message("ChatGPT couldn't check your plan's usage right now. Try again in a minute.")
        case "subscription_sharing_invalid_user": return .unauthorized
        default: return .message(message ?? "ChatGPT request failed\(code.map { " (\($0))" } ?? "").")
        }
    }

    // MARK: ID token

    private struct Identity {
        let subject: String
        let email: String?
    }

    /// Checks the ID token's RS256 signature against OpenAI's published keys,
    /// then its issuer, audience, expiry and nonce.
    private static func verify(idToken: String, clientId: String, nonce: String) async throws -> Identity {
        let invalid = ChatGPTError.message("ChatGPT's sign-in couldn't be verified. Try again.")
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let headerData = base64URLDecode(parts[0]), let payloadData = base64URLDecode(parts[1]),
              let signature = base64URLDecode(parts[2]),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let claims = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              header["alg"] as? String == "RS256"
        else { throw invalid }

        struct KeySet: Decodable { struct Key: Decodable { let kid: String?; let kty: String; let n: String?; let e: String? }; let keys: [Key] }
        let (data, _) = try await URLSession.shared.data(from: jwksURL)
        let keys = try JSONDecoder().decode(KeySet.self, from: data).keys
        let kid = header["kid"] as? String
        guard let jwk = keys.first(where: { $0.kty == "RSA" && (kid == nil || $0.kid == kid) }),
              let modulus = jwk.n.flatMap(base64URLDecode), let exponent = jwk.e.flatMap(base64URLDecode),
              let key = rsaPublicKey(modulus: modulus, exponent: exponent)
        else { throw invalid }
        let signed = Data("\(parts[0]).\(parts[1])".utf8)
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, signature as CFData, nil) else {
            throw invalid
        }

        let audience = (claims["aud"] as? String).map { [$0] } ?? (claims["aud"] as? [String] ?? [])
        guard claims["iss"] as? String == issuer,
              audience.contains(clientId),
              let expiry = claims["exp"] as? Double, expiry > Date().timeIntervalSince1970 - 60,
              claims["nonce"] as? String == nonce,
              let subject = claims["sub"] as? String
        else { throw invalid }
        return Identity(subject: subject, email: claims["email"] as? String)
    }

    /// A public key from a JWK's modulus and exponent (PKCS#1 DER).
    private static func rsaPublicKey(modulus: Data, exponent: Data) -> SecKey? {
        func length(_ count: Int) -> [UInt8] {
            guard count >= 0x80 else { return [UInt8(count)] }
            var bytes: [UInt8] = []
            var value = count
            while value > 0 { bytes.insert(UInt8(value & 0xff), at: 0); value >>= 8 }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func integer(_ data: Data) -> [UInt8] {
            var bytes = Array(data.drop(while: { $0 == 0 }))
            if bytes.isEmpty { bytes = [0] }
            if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
            return [0x02] + length(bytes.count) + bytes
        }
        let body = integer(modulus) + integer(exponent)
        let der = Data([0x30] + length(body.count) + body)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    // MARK: Helpers

    private static func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&").utf8)
        return request
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecode(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        return Data(base64Encoded: base)
    }

    // MARK: Keychain

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
    }

    private static func loadAccount() -> Account? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }

    private static func storeAccount(_ account: Account) {
        guard let data = try? JSONEncoder().encode(account) else { return }
        let update: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(keychainQuery as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            var item = keychainQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    private static func deleteAccount() {
        SecItemDelete(keychainQuery as CFDictionary)
    }
}

enum ChatGPTError: LocalizedError, Equatable {
    case cancelled
    case signInNeeded
    case unauthorized
    case usageLimit
    case token(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return nil
        case .signInNeeded, .unauthorized: return "Sign in to ChatGPT again on the More page."
        case .usageLimit: return "Your ChatGPT plan's usage limit was reached."
        case .token(let code): return "ChatGPT sign-in failed (\(code)). Try again."
        case .message(let text): return text
        }
    }
}

/// Points the sign-in sheet at the app's window.
private final class PresentationAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    let window: UIWindow

    init(window: UIWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}

/// Resumes a continuation once, whichever event comes first.
private final class Once<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }

    func resume(_ result: Result<Value, Error>) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}

/// The tiny web server on 127.0.0.1 that receives ChatGPT's sign-in reply.
/// It listens only while the sign-in sheet is open.
private final class LoopbackCallback {
    var onCallback: (([String: String]) -> Void)?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "chatgpt.loopback")

    /// Starts listening, on port 1455 when it is free, and returns the port.
    func start() async throws -> UInt16 {
        do { return try await listen(on: 1455) } catch { return try await listen(on: 0) }
    }

    private func listen(on port: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(.success(listener.port?.rawValue ?? port))
                case .failed(let error):
                    listener.cancel()
                    once.resume(.failure(error))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let target = request.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let components = URLComponents(string: "http://127.0.0.1\(target)")
            let isCallback = components?.path == "/auth/callback"
            let page = isCallback
                ? "<!doctype html><meta name=viewport content='width=device-width'><body style='font:17px -apple-system;text-align:center;padding:40px'>Signed in. Returning to Yard Link…</body>"
                : "Not found"
            let response = "HTTP/1.1 \(isCallback ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            guard isCallback, let items = components?.queryItems else { return }
            var reply: [String: String] = [:]
            for item in items { reply[item.name] = item.value ?? "" }
            self?.onCallback?(reply)
        }
    }
}
