import CryptoKit
import XCTest
@testable import SnipGo

final class UpdateSignatureTests: XCTestCase {
    func testOnlyAuthenticArchiveIsAccepted() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let data = Data("release".utf8)
        let signature = try key.signature(for: data).base64EncodedString() + "\n"
        try UpdateSignature.verify(data, signature: signature, publicKey: publicKey)
        XCTAssertThrowsError(try UpdateSignature.verify(data + [0], signature: signature, publicKey: publicKey))
        XCTAssertThrowsError(try UpdateSignature.verify(data, signature: "", publicKey: publicKey))
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertThrowsError(try UpdateSignature.verify(data, signature: signature, publicKey: other))
    }
}
