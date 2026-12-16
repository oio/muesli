// Checks Sparkle EdDSA signatures the way an installed muesli does.
//
//   swift scripts/verify-update-signature.swift <file> <signature base64> <public key base64>
//       Exit 0 when the signature of <file> verifies with the public key (SUPublicEDKey), else 1.
//
//   swift scripts/verify-update-signature.swift --feed <appcast.xml> <public key base64> [<dmg>]
//       Exit 0 when the feed is signed and its signature verifies with the public key, else 1.
//       A signed feed ends in the block that Sparkle's sign_update appends (Sparkle 2.9 and later):
//
//           <!-- sparkle-signatures:
//           edSignature: <base64>
//           length: <bytes of everything before the block>
//           -->
//
//       and the signature covers exactly the bytes before the block (Sparkle's
//       SPUExtractAppcastContent; the block is found the same way here). With <dmg>, the feed's
//       one enclosure must also name that file, give its length, and carry a signature of it that
//       verifies with the same key. This is what a copy with SURequireSignedFeed does before it
//       offers and installs an update, so a release that passes here can be installed.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("verify-update-signature: \(message)\n".utf8))
    exit(1)
}

func publicKey(_ base64: String) -> Curve25519.Signing.PublicKey {
    guard let data = Data(base64Encoded: base64), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data)
    else { fail("unreadable public key") }
    return key
}

func contents(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return data
}

/// The feed without its signature block, and what the block says.
func signedFeed(_ feed: Data) -> (content: Data, signature: Data, length: Int) {
    let prefix = Data("<!-- sparkle-signatures:\n".utf8), suffix = Data("-->".utf8)
    guard let start = feed.range(of: prefix, options: .backwards),
          let end = feed.range(of: suffix, in: start.upperBound..<feed.endIndex),
          let block = String(data: feed.subdata(in: start.upperBound..<end.lowerBound), encoding: .utf8)
    else { fail("the feed has no signature block: it is not signed") }
    // Sparkle ignores what follows the block; nothing but the final newline belongs there.
    guard feed.subdata(in: end.upperBound..<feed.endIndex) == Data("\n".utf8)
    else { fail("the feed does not end with its signature block") }
    var signature: Data?, length: Int?
    for line in block.split(separator: "\n") {
        if line.hasPrefix("edSignature:") {
            signature = Data(base64Encoded: line.dropFirst("edSignature:".count).trimmingCharacters(in: .whitespaces))
        } else if line.hasPrefix("length:") {
            length = Int(line.dropFirst("length:".count).trimmingCharacters(in: .whitespaces))
        }
    }
    guard let signature, signature.count == 64, let length else { fail("the feed's signature block is malformed") }
    return (feed.subdata(in: feed.startIndex..<start.lowerBound), signature, length)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--feed" {
    guard args.count == 3 || args.count == 4 else { fail("usage: --feed <appcast.xml> <public key base64> [<dmg>]") }
    let key = publicKey(args[2])
    let feed = signedFeed(contents(args[1]))
    guard feed.length == feed.content.count
    else { fail("the feed's signature block says \(feed.length) bytes, the feed has \(feed.content.count)") }
    guard key.isValidSignature(feed.signature, for: feed.content)
    else { fail("the feed's signature does not verify with the public key") }
    if args.count == 4 {
        let dmg = contents(args[3])
        guard let document = try? XMLDocument(data: feed.content, options: [.nodeLoadExternalEntitiesNever]),
              let enclosures = try? document.nodes(forXPath: "/rss/channel/item/enclosure"),
              enclosures.count == 1, let enclosure = enclosures[0] as? XMLElement
        else { fail("the feed does not have exactly one enclosure") }
        let name = URL(fileURLWithPath: args[3]).lastPathComponent
        guard let url = enclosure.attribute(forName: "url")?.stringValue, url.hasSuffix("/" + name)
        else { fail("the feed's enclosure does not name \(name)") }
        guard enclosure.attribute(forName: "length")?.stringValue == String(dmg.count)
        else { fail("the feed's enclosure does not give the length of \(name) (\(dmg.count))") }
        guard let text = enclosure.attribute(forName: "sparkle:edSignature")?.stringValue,
              let signature = Data(base64Encoded: text), key.isValidSignature(signature, for: dmg)
        else { fail("the enclosure's signature of \(name) does not verify with the public key") }
    }
    exit(0)
}

guard args.count == 3, let signature = Data(base64Encoded: args[1]) else {
    fail("usage: <file> <signature base64> <public key base64> | --feed <appcast.xml> <public key base64> [<dmg>]")
}
exit(publicKey(args[2]).isValidSignature(signature, for: contents(args[0])) ? 0 : 1)
