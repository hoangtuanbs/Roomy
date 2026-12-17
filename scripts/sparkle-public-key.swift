// Prints the public half of a Sparkle update key that was exported with generate_keys -x.
// Usage: swift scripts/sparkle-public-key.swift <private-key-file>
//
// The file is base64 of 32 bytes (the private seed) or, for keys made by older versions of Sparkle, of 96 bytes
// (a 64-byte private key, then the public key).
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else {
    fail("Usage: swift scripts/sparkle-public-key.swift <private-key-file>")
}
guard let text = try? String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8),
      let secret = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
    fail("Could not read the update key: the file is missing or is not base64.")
}

switch secret.count {
case 32:
    guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret) else {
        fail("Could not read the update key: its 32 bytes are not a valid seed.")
    }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case 96:
    print(secret.suffix(32).base64EncodedString())
default:
    fail("Could not read the update key: it is \(secret.count) bytes once decoded, not 32 or 96.")
}
