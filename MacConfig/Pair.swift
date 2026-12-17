import Foundation
import CryptoKit
let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/StardiveConfig")
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
let url = dir.appendingPathComponent("signing")
if !FileManager.default.fileExists(atPath:url.path) {
    try Curve25519.Signing.PrivateKey().rawRepresentation.write(to:url,options:.withoutOverwriting)
}
try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
let key = try Curve25519.Signing.PrivateKey(rawRepresentation:Data(contentsOf:url))
print(key.publicKey.rawRepresentation.base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-"))
