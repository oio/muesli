// Makes the Sparkle update-signing key pair without the Keychain (Sparkle's own `generate_keys`
// keeps the private key in the login keychain, which asks for a click nobody can give on a headless Mac).
//
//   swift scripts/sparkle-keygen.swift <private-key-file>
//
// Writes the private key (base64 of the 32-byte ed25519 seed, the format of `generate_keys -x` and
// of the SPARKLE_ED_PRIVATE_KEY secret) to <private-key-file> with mode 600, and prints the public
// key, which goes into SUPublicEDKey in Config/muesli-Info.plist. Refuses to overwrite a file.
// See docs/releasing.md.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sparkle-keygen: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("usage: swift scripts/sparkle-keygen.swift <private-key-file>") }
let path = CommandLine.arguments[1]
let key = Curve25519.Signing.PrivateKey()
let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
guard fd >= 0 else { fail("cannot create \(path) (it must not exist yet): \(String(cString: strerror(errno)))") }
let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
handle.write(Data(key.rawRepresentation.base64EncodedString().utf8))
try? handle.close()
print(key.publicKey.rawRepresentation.base64EncodedString())
