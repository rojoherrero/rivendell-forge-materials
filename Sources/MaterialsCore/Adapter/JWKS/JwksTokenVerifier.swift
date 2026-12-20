import AsyncHTTPClient
import Crypto
import Foundation
import Logging
import NIOCore
import Tracing

/// Stateless Ed25519 (EdDSA / OKP) JWT verifier backed by cached JWKS from `identity`.
public actor JwksTokenVerifier: TokenVerifier {
    public typealias JWKSFetcher = @Sendable (String) async throws -> Data

    private let jwksURL: String?
    private let expectedIssuer: String
    private let expectedAudience: String
    private let cacheTTL: TimeInterval
    private let minRefreshInterval: TimeInterval
    private let jwtLeeway: TimeInterval
    private let fetchJWKS: JWKSFetcher?
    private let clock: any Clock
    private let logger: Logger

    private var keysByKID: [String: Curve25519.Signing.PublicKey] = [:]
    private var lastRefreshedAt: Date?

    public init(
        jwksURL: String,
        expectedIssuer: String,
        expectedAudience: String,
        cacheTTL: TimeInterval = 300,
        minRefreshInterval: TimeInterval = 10,
        httpTimeout: TimeInterval = 5,
        jwtLeeway: TimeInterval = 30,
        httpClient: HTTPClient = .shared,
        clock: any Clock = SystemClock(),
        fetchJWKS: JWKSFetcher? = nil,
        logger: Logger = Logger(label: "materials.jwks")
    ) {
        self.jwksURL = jwksURL
        self.expectedIssuer = expectedIssuer
        self.expectedAudience = expectedAudience
        self.cacheTTL = cacheTTL
        self.minRefreshInterval = minRefreshInterval
        self.jwtLeeway = max(0, jwtLeeway)
        self.clock = clock
        let timeoutMs = max(1, Int64((httpTimeout * 1_000.0).rounded()))
        self.fetchJWKS = fetchJWKS ?? { url in
            try await withSpan("HTTP GET", ofKind: .client) { span in
                span.attributes["http.request.method"] = "GET"
                span.attributes["url.full"] = url
                var request = HTTPClientRequest(url: url)
                request.method = .GET
                TracePropagation.injectCurrentContext(into: &request)
                let response = try await httpClient.execute(request, timeout: .milliseconds(timeoutMs))
                span.attributes["http.response.status_code"] = Int(response.status.code)
                guard response.status == .ok else {
                    let err = DomainError.unavailable("jwks endpoint returned HTTP \(response.status.code)")
                    span.setStatus(SpanStatus(code: .error, message: err.description))
                    throw err
                }
                let body = try await response.body.collect(upTo: 1024 * 1024)
                return Data(buffer: body)
            }
        }
        self.logger = logger
    }

    /// Static key initializer for fast unit & integration tests without a live HTTP JWKS server.
    public init(
        expectedIssuer: String,
        expectedAudience: String,
        staticKeys: [(kid: String, publicKeyBase64URL: String)],
        jwtLeeway: TimeInterval = 0,
        clock: any Clock = SystemClock()
    ) throws {
        self.jwksURL = nil
        self.expectedIssuer = expectedIssuer
        self.expectedAudience = expectedAudience
        self.cacheTTL = 3600
        self.minRefreshInterval = 0
        self.jwtLeeway = max(0, jwtLeeway)
        self.fetchJWKS = nil
        self.clock = clock
        self.logger = Logger(label: "materials.jwks.static")

        var parsed: [String: Curve25519.Signing.PublicKey] = [:]
        for entry in staticKeys {
            guard let raw = Self.base64URLDecode(entry.publicKeyBase64URL) else {
                throw DomainError.internalError("invalid base64url public key for kid \(entry.kid)")
            }
            parsed[entry.kid] = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        }
        self.keysByKID = parsed
        self.lastRefreshedAt = clock.now()
    }

    public func refresh(force: Bool = false) async throws {
        guard let jwksURL, let fetchJWKS else { return }

        let now = clock.now()
        if !force, let last = lastRefreshedAt, now.timeIntervalSince(last) < minRefreshInterval {
            return
        }

        let data = try await fetchJWKS(jwksURL)
        let jwks = try JSONDecoder().decode(JWKSResponse.self, from: data)

        var nextKeys: [String: Curve25519.Signing.PublicKey] = [:]
        for key in jwks.keys {
            guard key.kty == "OKP", key.crv == "Ed25519",
                  let raw = Self.base64URLDecode(key.x),
                  let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
            else {
                continue
            }
            nextKeys[key.kid] = pub
        }

        guard !nextKeys.isEmpty else {
            throw DomainError.unavailable("jwks contained no valid Ed25519 keys")
        }

        self.keysByKID = nextKeys
        self.lastRefreshedAt = clock.now()
        logger.debug("refreshed JWKS keys", metadata: ["count": "\(nextKeys.count)"])
    }

    public func verify(token: String) async throws -> Claims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw DomainError.unauthorized("malformed JWT")
        }

        guard let headerData = Self.base64URLDecode(String(parts[0])),
              let payloadData = Self.base64URLDecode(String(parts[1])),
              let signatureData = Self.base64URLDecode(String(parts[2]))
        else {
            throw DomainError.unauthorized("invalid JWT base64url encoding")
        }

        let header: JWTHeader
        do {
            header = try JSONDecoder().decode(JWTHeader.self, from: headerData)
        } catch {
            throw DomainError.unauthorized("invalid JWT header")
        }
        guard header.alg == "EdDSA", let kid = header.kid, !kid.isEmpty else {
            throw DomainError.unauthorized("unsupported JWT algorithm or missing kid")
        }

        let now = clock.now()
        if keysByKID.isEmpty || (lastRefreshedAt.map { now.timeIntervalSince($0) > cacheTTL } ?? true) {
            try? await refresh(force: false)
        }

        var pubKey = keysByKID[kid]
        if pubKey == nil {
            try? await refresh(force: false)
            pubKey = keysByKID[kid]
        }

        guard let initialKey = pubKey else {
            throw DomainError.unauthorized("unknown JWT signing key")
        }

        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        var validSig = initialKey.isValidSignature(signatureData, for: signingInput)

        // If signature fails (e.g., dev identity container restarted with an ephemeral key
        // under the same kid), attempt one rate-limited JWKS refresh and re-verify.
        if !validSig, jwksURL != nil {
            try? await refresh(force: false)
            if let refreshedKey = keysByKID[kid] {
                validSig = refreshedKey.isValidSignature(signatureData, for: signingInput)
            }
        }

        guard validSig else {
            throw DomainError.unauthorized("invalid JWT signature")
        }

        let payload: JWTPayload
        do {
            payload = try JSONDecoder().decode(JWTPayload.self, from: payloadData)
        } catch {
            throw DomainError.unauthorized("invalid JWT claims payload")
        }

        guard payload.iss == expectedIssuer else {
            throw DomainError.unauthorized("invalid JWT issuer")
        }
        guard payload.audiences.contains(expectedAudience) else {
            throw DomainError.unauthorized("invalid JWT audience")
        }
        let nowEpoch = clock.now().timeIntervalSince1970
        guard Double(payload.exp) + jwtLeeway > nowEpoch else {
            throw DomainError.unauthorized("JWT expired")
        }
        guard let identityID = UUID(uuidString: payload.sub) else {
            throw DomainError.unauthorized("invalid JWT subject UUID")
        }

        let parsedRoles = payload.roles.compactMap { Role(rawValue: $0) }
        return Claims(identityID: identityID, email: payload.email ?? "", roles: parsedRoles)
    }

    public static func base64URLDecode(_ input: String) -> Data? {
        var s = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 {
            s.append(String(repeating: "=", count: 4 - rem))
        }
        return Data(base64Encoded: s)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private struct JWKSResponse: Decodable {
    let keys: [JWKEntry]
}

private struct JWKEntry: Decodable {
    let kty: String
    let crv: String
    let kid: String
    let x: String
}

private struct JWTHeader: Decodable {
    let alg: String
    let kid: String?
}

private struct JWTPayload: Decodable {
    let iss: String
    let sub: String
    let email: String?
    let roles: [String]
    let exp: Int64
    let audiences: [String]

    enum CodingKeys: String, CodingKey {
        case iss, sub, email, roles, exp, aud
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.iss = try c.decode(String.self, forKey: .iss)
        self.sub = try c.decode(String.self, forKey: .sub)
        self.email = try c.decodeIfPresent(String.self, forKey: .email)
        self.roles = try c.decodeIfPresent([String].self, forKey: .roles) ?? []
        self.exp = try c.decode(Int64.self, forKey: .exp)
        if let arr = try? c.decode([String].self, forKey: .aud) {
            self.audiences = arr
        } else if let single = try? c.decode(String.self, forKey: .aud) {
            self.audiences = [single]
        } else {
            self.audiences = []
        }
    }
}
