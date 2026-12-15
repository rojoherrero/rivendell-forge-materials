import Crypto
import Foundation
@testable import MaterialsCore

enum TestJWT {
    static func sign(
        privateKey: Curve25519.Signing.PrivateKey,
        kid: String = "k1",
        alg: String = "EdDSA",
        iss: String = "rivendell-forge-identity",
        audJSON: String = #"["rivendell-forge"]"#,
        sub: String = UUID().uuidString.lowercased(),
        email: String? = "elrond@rivendell.elf",
        roles: [String] = ["steward"],
        exp: Int64 = Int64(Date().timeIntervalSince1970) + 600
    ) throws -> String {
        let headerJSON = #"{"alg":"\#(alg)","typ":"JWT","kid":"\#(kid)"}"#
        let header = JwksTokenVerifier.base64URLEncode(Data(headerJSON.utf8))
        let rolesJSON = roles.map { "\"\($0)\"" }.joined(separator: ",")
        let emailPart = email.map { #""email":"\#($0)","# } ?? ""
        let payloadJSON = """
            {"iss":"\(iss)","aud":\(audJSON),"sub":"\(sub)",\(emailPart)"roles":[\(rolesJSON)],"exp":\(exp)}
            """
        let payload = JwksTokenVerifier.base64URLEncode(Data(payloadJSON.utf8))
        let sig = try privateKey.signature(for: Data("\(header).\(payload)".utf8))
        return "\(header).\(payload).\(JwksTokenVerifier.base64URLEncode(sig))"
    }

    static func jwksJSON(keys: [(kid: String, publicKey: Curve25519.Signing.PublicKey)]) -> Data {
        let entries = keys.map { entry in
            let x = JwksTokenVerifier.base64URLEncode(entry.publicKey.rawRepresentation)
            return #"{"kty":"OKP","crv":"Ed25519","use":"sig","kid":"\#(entry.kid)","x":"\#(x)"}"#
        }.joined(separator: ",")
        return Data(#"{"keys":[\#(entries)]}"#.utf8)
    }
}
