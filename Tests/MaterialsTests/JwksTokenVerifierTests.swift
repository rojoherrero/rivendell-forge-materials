import Crypto
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import MaterialsCore

private final class StubJWKSBox: @unchecked Sendable {
    private let lock = NSLock()
    private var payload: Data
    private var error: (any Error & Sendable)?
    private var count: Int = 0

    init(payload: Data) {
        self.payload = payload
    }

    func setPayload(_ data: Data) {
        lock.withLock {
            self.payload = data
            self.error = nil
        }
    }

    func setError(_ err: (any Error & Sendable)?) {
        lock.withLock { self.error = err }
    }

    func fetchCount() -> Int {
        lock.withLock { count }
    }

    func fetch(_: String) async throws -> Data {
        try lock.withLock {
            count += 1
            if let error {
                throw error
            }
            return payload
        }
    }
}

@Suite("JWKS Token Verifier")
struct JwksTokenVerifierTests {
    @Test func staticVerifierValidatesClaimsAndRejectsMalformedOrInvalidTokens() async throws {
        let clock = FakeClock(Date(timeIntervalSince1970: 1_797_180_000))
        let privKey = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let pubB64 = JwksTokenVerifier.base64URLEncode(privKey.publicKey.rawRepresentation)

        // Invalid static base64 key throws
        #expect(throws: DomainError.self) {
            _ = try JwksTokenVerifier(
                expectedIssuer: "iss",
                expectedAudience: "aud",
                staticKeys: [(kid: "k1", publicKeyBase64URL: "!!!not-base64!!!")]
            )
        }

        let verifier = try JwksTokenVerifier(
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge",
            staticKeys: [(kid: "k1", publicKeyBase64URL: pubB64)],
            clock: clock
        )
        let futureExp = Int64(clock.now().timeIntervalSince1970) + 600

        // Valid token with array audience
        let validToken = try TestJWT.sign(privateKey: privKey, exp: futureExp)
        let verified = try await verifier.verify(token: validToken)
        #expect(verified.email == "elrond@rivendell.elf")
        #expect(verified.hasRole(.steward))

        // Valid token with single-string audience & nil email
        let singleAudToken = try TestJWT.sign(
            privateKey: privKey,
            audJSON: #""rivendell-forge""#,
            email: nil,
            roles: ["smith", "unknown_role"],
            exp: futureExp
        )
        let singleAudClaims = try await verifier.verify(token: singleAudToken)
        #expect(singleAudClaims.email == "")
        #expect(singleAudClaims.roles == [.smith])

        // Valid signature over non-JSON claims payload -> invalid JWT claims payload
        let validHeader = JwksTokenVerifier.base64URLEncode(Data(#"{"alg":"EdDSA","typ":"JWT","kid":"k1"}"#.utf8))
        let badPayload = JwksTokenVerifier.base64URLEncode(Data("not-json-payload".utf8))
        let badPayloadSig = try privKey.signature(for: Data("\(validHeader).\(badPayload)".utf8))
        let badPayloadToken = "\(validHeader).\(badPayload).\(JwksTokenVerifier.base64URLEncode(badPayloadSig))"

        // Reject malformed, invalid base64, invalid header JSON, unsupported alg, unknown kid, bad sig,
        // non-JSON claims payload, wrong issuer, wrong audience, expired, invalid sub UUID
        let badTokens: [String] = [
            "only.two",
            "!!!.!!!.!!!",
            "\(JwksTokenVerifier.base64URLEncode(Data("not-json".utf8))).\(JwksTokenVerifier.base64URLEncode(Data("{}".utf8))).\(JwksTokenVerifier.base64URLEncode(Data([1, 2])))",
            badPayloadToken,
            try TestJWT.sign(privateKey: privKey, alg: "RS256", exp: futureExp),
            try TestJWT.sign(privateKey: privKey, kid: "", exp: futureExp),
            try TestJWT.sign(privateKey: privKey, kid: "missing-kid", exp: futureExp),
            try TestJWT.sign(privateKey: otherKey, kid: "k1", exp: futureExp),
            try TestJWT.sign(privateKey: privKey, iss: "other-issuer", exp: futureExp),
            try TestJWT.sign(privateKey: privKey, audJSON: #"["other-aud"]"#, exp: futureExp),
            try TestJWT.sign(privateKey: privKey, audJSON: "123", exp: futureExp),
            try TestJWT.sign(privateKey: privKey, sub: "not-a-uuid", exp: futureExp),
            try TestJWT.sign(privateKey: privKey, exp: Int64(clock.now().timeIntervalSince1970) - 10),
        ]
        for token in badTokens {
            await #expect(throws: DomainError.self) {
                _ = try await verifier.verify(token: token)
            }
        }
    }

    @Test func dynamicVerifierRefreshesOnTTLUnknownKidAndRateLimitedSignatureMismatch() async throws {
        let clock = FakeClock(Date(timeIntervalSince1970: 1_797_180_000))
        let key1 = Curve25519.Signing.PrivateKey()
        let key1Rotated = Curve25519.Signing.PrivateKey()
        let key2 = Curve25519.Signing.PrivateKey()

        let box = StubJWKSBox(payload: TestJWT.jwksJSON(keys: [(kid: "k1", publicKey: key1.publicKey)]))
        let verifier = JwksTokenVerifier(
            jwksURL: "http://identity.local/.well-known/jwks.json",
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge",
            cacheTTL: 300,
            minRefreshInterval: 10,
            clock: clock,
            fetchJWKS: { url in try await box.fetch(url) }
        )

        let exp = Int64(clock.now().timeIntervalSince1970) + 3600

        // 1. Initial verify fetches JWKS because cache is empty
        let tok1 = try TestJWT.sign(privateKey: key1, kid: "k1", exp: exp)
        _ = try await verifier.verify(token: tok1)
        #expect(box.fetchCount() == 1)

        // 2. Signature mismatch (same kid rotated) within minRefreshInterval is rate-limited (no refetch)
        box.setPayload(TestJWT.jwksJSON(keys: [(kid: "k1", publicKey: key1Rotated.publicKey)]))
        let tokRotated = try TestJWT.sign(privateKey: key1Rotated, kid: "k1", exp: exp)
        await #expect(throws: DomainError.unauthorized("invalid JWT signature")) {
            _ = try await verifier.verify(token: tokRotated)
        }
        #expect(box.fetchCount() == 1)

        // 3. Advance past minRefreshInterval -> signature mismatch triggers refresh and succeeds!
        clock.advance(seconds: 11)
        let verifiedRotated = try await verifier.verify(token: tokRotated)
        #expect(verifiedRotated.hasRole(.steward))
        #expect(box.fetchCount() == 2)

        // 4. Advance past minRefreshInterval + unknown kid k2 -> refreshes and succeeds!
        box.setPayload(TestJWT.jwksJSON(keys: [
            (kid: "k1", publicKey: key1Rotated.publicKey),
            (kid: "k2", publicKey: key2.publicKey),
        ]))
        clock.advance(seconds: 15)
        let tok2 = try TestJWT.sign(privateKey: key2, kid: "k2", exp: exp)
        _ = try await verifier.verify(token: tok2)
        #expect(box.fetchCount() == 3)

        // 5. Advance past cacheTTL -> stale cache triggers refresh automatically
        clock.advance(seconds: 305)
        _ = try await verifier.verify(token: tok2)
        #expect(box.fetchCount() == 4)

        // 6. Empty/non-Ed25519 JWKS fails with DomainError.unavailable
        box.setPayload(Data(#"{"keys":[{"kty":"RSA","crv":"P-256","kid":"bad","x":"abc"}]}"#.utf8))
        await #expect(throws: DomainError.unavailable("jwks contained no valid Ed25519 keys")) {
            try await verifier.refresh(force: true)
        }
    }

    @Test func defaultHTTPClientFetchesLiveLoopbackJWKSAndHandlesNon200() async throws {
        let privKey = Curve25519.Signing.PrivateKey()
        let jwksBody = TestJWT.jwksJSON(keys: [(kid: "http-k1", publicKey: privKey.publicKey)])

        let server = try await FakeNatsServer.start { inbound, outbound in
            var rawReq = ""
            for try await var buf in inbound {
                if let chunk = buf.readString(length: buf.readableBytes) {
                    rawReq += chunk
                }
                if rawReq.contains("\r\n\r\n") { break }
            }
            if rawReq.contains("GET /error ") {
                let resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                try await outbound.write(ByteBuffer(string: resp))
            } else {
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(jwksBody.count)\r\nConnection: close\r\n\r\n"
                var out = ByteBuffer(string: header)
                out.writeBytes(jwksBody)
                try await outbound.write(out)
            }
        }
        defer { Task { await server.stop() } }

        let verifier = JwksTokenVerifier(
            jwksURL: "http://127.0.0.1:\(server.port)/jwks.json",
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge"
        )
        try await verifier.refresh(force: true)
        let token = try TestJWT.sign(privateKey: privKey, kid: "http-k1")
        let claims = try await verifier.verify(token: token)
        #expect(claims.hasRole(.steward))

        let failingVerifier = JwksTokenVerifier(
            jwksURL: "http://127.0.0.1:\(server.port)/error",
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge"
        )
        await #expect(throws: DomainError.self) {
            try await failingVerifier.refresh(force: true)
        }
    }

    @Test func jwtLeewayAcceptsRecentlyExpiredTokenWithinWindow() async throws {
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = JwksTokenVerifier.base64URLEncode(priv.publicKey.rawRepresentation)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = FakeClock(now)

        let strictVerifier = try JwksTokenVerifier(
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge",
            staticKeys: [(kid: "k1", publicKeyBase64URL: pubB64)],
            jwtLeeway: 1,
            clock: clock
        )
        let lenientVerifier = try JwksTokenVerifier(
            expectedIssuer: "rivendell-forge-identity",
            expectedAudience: "rivendell-forge",
            staticKeys: [(kid: "k1", publicKeyBase64URL: pubB64)],
            jwtLeeway: 30,
            clock: clock
        )

        let expired15sAgo = try TestJWT.sign(
            privateKey: priv,
            kid: "k1",
            exp: Int64(now.timeIntervalSince1970) - 15
        )
        await #expect(throws: DomainError.self) {
            _ = try await strictVerifier.verify(token: expired15sAgo)
        }
        let claims = try await lenientVerifier.verify(token: expired15sAgo)
        #expect(claims.hasRole(.steward))
    }
}
