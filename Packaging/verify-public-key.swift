import Foundation
import CryptoKit

guard CommandLine.arguments.count==2,
      let bytes=Data(base64Encoded:CommandLine.arguments[1]),bytes.count==32,
      bytes.base64EncodedString()==CommandLine.arguments[1],
      (try? Curve25519.Signing.PublicKey(rawRepresentation:bytes)) != nil else {
    FileHandle.standardError.write(Data("Invalid independent Sparkle public key.\n".utf8))
    exit(1)
}
