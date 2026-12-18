import AppKit
import CryptoKit
import Providers
import Security

extension Data {
    fileprivate var url64: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    fileprivate init(url64 s: String) throws {
        let raw = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: raw + String(repeating: "=", count: (4 - raw.count % 4) % 4))
        else { throw PlanError.invalid }
        self = data
    }

    fileprivate func der(_ type: UInt8) -> Data {
        let size: [UInt8] = count < 128 ? [UInt8(count)] : [0x82, UInt8(count >> 8), UInt8(count & 255)]
        return Data([type] + size) + self
    }
}

enum PlanError: LocalizedError {
    case invalid, timeout, denied, storage, catalog
    var errorDescription: String? {
        switch self {
        case .invalid: return "Couldn’t verify the ChatGPT session. Sign in again."
        case .timeout: return "Browser sign-in timed out. Try again."
        case .denied: return "ChatGPT plan access wasn’t granted. Check your account and consent."
        case .storage: return "Couldn’t save your session in Keychain."
        case .catalog: return "Couldn’t load ChatGPT models. Reconnect to try again."
        }
    }
}

struct PlanModel: Decodable {
    let slug, display_name, visibility: String
}

enum PlanAuth {
    struct Session: Codable {
        let client, subject, access, refresh, identity: String
        let expiry: Date
    }
    private static let issuer = "https://auth.openai.com"
    private static let resource = "https://api.openai.com/v1"
    private static let network = URLSession(configuration: .ephemeral, delegate: RedirectBlocker(), delegateQueue: nil)
    private static func random() -> String { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).url64 } }
    static func form(_ values: [String: String]) -> String {
        values.map { key, value in key + "=" + value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }
            .joined(separator: "&")
    }

    // Bind before opening the browser. Accept only the exact loopback callback with the pending state.
    static func callback(_ target: String, state: String, client: String?) throws -> (String, String) {
        guard let parts = URLComponents(string: target), parts.path == "/auth/callback",
            parts.scheme == nil, parts.host == nil, let items = parts.queryItems
        else { throw PlanError.invalid }
        func one(_ key: String) -> String? {
            let matches = items.filter { $0.name == key }
            return matches.count == 1 ? matches.first?.value : nil
        }
        guard one("state") == state else { throw PlanError.invalid }
        if one("error") != nil { throw PlanError.denied }
        guard let code = one("code"), !code.isEmpty, let id = one("client_id") ?? client,
            !id.isEmpty, id != "dynamic_agent_client", client == nil || id == client
        else { throw PlanError.invalid }
        return (code, id)
    }

    static func login(host: String, client: String?, subject: String?) async throws -> Session {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PlanError.invalid }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(addr.sin_len)
        let bound = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard bound, listen(fd, 4) == 0 else { throw PlanError.invalid }
        let redirect = "http://127.0.0.1:\(addr.sin_port.bigEndian)/auth/callback"
        let verifier = random()
        let state = random()
        let nonce = random()
        var params = [
            "client_id": client ?? "dynamic_agent_client", "response_type": "code",
            "redirect_uri": redirect, "resource": resource, "ext_agent_host_id": host,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).url64,
        ]
        if client == nil { params["agent_name_hint"] = "Open Voice Cursor" }
        let url = URL(string: issuer + "/api/accounts/authorize?" + form(params))!
        guard await MainActor.run(body: { NSWorkspace.shared.open(url) }) else { throw PlanError.invalid }
        let (code, id) = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(String, String), Error>) in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try waitForBrowser(fd, state, client) })
            }
        }
        return try await exchange(
            id,
            [
                "grant_type": "authorization_code", "code": code, "code_verifier": verifier,
                "redirect_uri": redirect,
            ], nonce: nonce, subject: subject)
    }

    private static func waitForBrowser(_ fd: Int32, _ state: String, _ client: String?) throws -> (String, String) {
        let end = Date().addingTimeInterval(300)
        while Date() < end {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 1000) > 0 else { continue }
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { continue }
            defer { close(peer) }
            var on: Int32 = 1
            setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            var bytes = [UInt8](repeating: 0, count: 16384)
            var used = 0
            while used < bytes.count {
                let n = bytes.withUnsafeMutableBytes {
                    recv(peer, $0.baseAddress!.advanced(by: used), $0.count - used, 0)
                }
                if n <= 0 { break }
                used += n
                if bytes.prefix(used).contains(10) { break }
            }
            let request = String(decoding: bytes.prefix(used), as: UTF8.self).split(separator: " ")
            guard request.count >= 3, request[0] == "GET" else { continue }
            let response: (String, String)
            do { response = try callback(String(request[1]), state: state, client: client) } catch PlanError.invalid {
                continue
            }
            let message =
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nReturn to Open Voice Cursor to finish setup."
            _ = message.withCString { send(peer, $0, message.utf8.count, 0) }
            return response
        }
        throw PlanError.timeout
    }

    static func refresh(_ old: Session) async throws -> Session {
        try await exchange(old.client, ["grant_type": "refresh_token", "refresh_token": old.refresh], old: old)
    }

    private static func exchange(
        _ id: String, _ fields: [String: String], nonce: String? = nil,
        subject: String? = nil, old: Session? = nil
    ) async throws -> Session {
        var request = URLRequest(url: URL(string: issuer + "/api/accounts/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(fields.merging(["client_id": id, "resource": resource]) { _, v in v }).utf8)
        let (data, response) = try await network.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = json["access_token"] as? String, !token.isEmpty,
            let refresh = json["refresh_token"] as? String ?? old?.refresh,
            let lifetime = json["expires_in"] as? Double, lifetime > 0
        else { throw PlanError.invalid }
        if old == nil || json["scope"] != nil {
            guard let scopes = json["scope"] as? String,
                scopes.split(separator: " ").contains("chatgpt.tokens.use.direct")
            else { throw PlanError.denied }
        }
        if let old {
            return Session(
                client: id, subject: old.subject, access: token, refresh: refresh, identity: old.identity,
                expiry: Date().addingTimeInterval(lifetime))
        }
        guard let jwt = json["id_token"] as? String, let nonce else { throw PlanError.invalid }
        let sub = try await validate(jwt, id, nonce)
        guard subject == nil || subject == sub else { throw PlanError.invalid }
        return Session(
            client: id, subject: sub, access: token, refresh: refresh, identity: jwt,
            expiry: Date().addingTimeInterval(lifetime))
    }

    private static func validate(_ jwt: String, _ id: String, _ nonce: String) async throws -> String {
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3,
            let header = try JSONSerialization.jsonObject(with: Data(url64: parts[0])) as? [String: Any],
            header["alg"] as? String == "RS256", let kid = header["kid"] as? String
        else { throw PlanError.invalid }
        let (data, _) = try await network.data(from: URL(string: issuer + "/.well-known/jwks.json")!)
        guard let jwks = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let keys = jwks["keys"] as? [[String: Any]],
            let key = keys.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" }),
            let n = key["n"] as? String, let e = key["e"] as? String
        else { throw PlanError.invalid }
        let der = try ((Data([0]) + Data(url64: n)).der(2) + Data(url64: e).der(2)).der(48)
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let pub = SecKeyCreateWithData(der as CFData, attrs, nil),
            SecKeyVerifySignature(
                pub, .rsaSignatureMessagePKCS1v15SHA256, Data(parts.prefix(2).joined(separator: ".").utf8) as CFData,
                try Data(url64: parts[2]) as CFData, nil),
            let claims = try JSONSerialization.jsonObject(with: Data(url64: parts[1])) as? [String: Any],
            claims["iss"] as? String == issuer, claims["nonce"] as? String == nonce,
            claims["aud"] as? String == id || (claims["aud"] as? [String])?.contains(id) == true,
            let exp = claims["exp"] as? Double, exp > Date().timeIntervalSince1970,
            let sub = claims["sub"] as? String, !sub.isEmpty
        else { throw PlanError.invalid }
        return sub
    }

    static func models(_ session: Session) async throws -> [PlanModel] {
        var request = URLRequest(url: URL(string: resource + "/models")!)
        request.setValue("Bearer " + session.access, forHTTPHeaderField: "Authorization")
        let (data, _) = try await network.data(for: request)
        struct Catalog: Decodable { let models: [PlanModel] }
        guard
            let models = try? JSONDecoder().decode(Catalog.self, from: data).models.filter({ $0.visibility == "list" }),
            !models.isEmpty
        else { throw PlanError.catalog }
        return models
    }
}
