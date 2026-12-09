// Prints the public half of the update-signing key, for `update_public_key` in scripts/config.sh.
// Run: swift scripts/update-public-key.swift [path to the private key file]
import CryptoKit
import Foundation

let fallback = NSHomeDirectory() + "/Library/Application Support/ErgoRDP/Signing/sparkle-ed25519-private-key"
let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : fallback
guard let text = try? String(contentsOfFile: path, encoding: .utf8),
      let seed = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
    FileHandle.standardError.write(Data("No usable update-signing key at \(path). Run scripts/setup-signing.sh first.\n".utf8))
    exit(1)
}
print(key.publicKey.rawRepresentation.base64EncodedString())
