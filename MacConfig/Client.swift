import Foundation
import CryptoKit
struct Problem: LocalizedError {
    var errorDescription: String?
    init(_ message:String){errorDescription=message}
}
struct Client {
    static func request(_ path:String, body:Data = Data()) throws -> [String:Any] {
        let id = Bundle.main.object(forInfoDictionaryKey:"TargetPhone") as? String ?? ProcessInfo.processInfo.environment["PHONE_ID"] ?? ""
        guard !id.isEmpty else { throw Problem("未指定目标 iPhone。") }
        let fd = usb_open(id)
        guard fd >= 0 else {throw Problem(fd == -1 ? "请用 USB 连接已配对的 iPhone。" : "请解锁 iPhone 并打开 Stardive，然后重新读取。")}
        defer { _ = usbmuxd_disconnect(fd) }
        let method = body.isEmpty ? "GET" : "POST"
        var wire = Data("\(method) /\(path) HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        wire.append(body)
        let lost = Problem("手机连接中断，请打开 Stardive 并重新读取。")
        try wire.withUnsafeBytes { (ptr:UnsafeRawBufferPointer) in
            var offset=0
            while offset < ptr.count {
                let sent=Darwin.write(fd, ptr.baseAddress!.advanced(by:offset),ptr.count-offset)
                guard sent>0 else {throw lost}
                offset+=sent
            }
        }
        var bytes=[UInt8](repeating:0,count:8192), response=Data()
        while response.count<262144 {
            let count=Darwin.read(fd,&bytes,8192)
            guard count>=0 else {throw lost}
            if count==0 {break}
            response.append(contentsOf:bytes.prefix(count))
        }
        guard let pos=response.range(of:Data("\r\n\r\n".utf8)),
              let json=try? JSONSerialization.jsonObject(with: response[pos.upperBound...]) as? [String:Any] else {throw lost}
        if let msg=json["error"] as? String {throw Problem(msg)}
        return json
    }
    static func send(_ args:[String:String]) throws -> [String:String] {
        guard let nonce=try request("model-challenge")["nonce"] as? String else {throw Problem("请更新 iPhone 上的 Stardive。")}
        let url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/StardiveConfig/signing")
        let signer=try Curve25519.Signing.PrivateKey(rawRepresentation:Data(contentsOf:url))
        var input=args
        input["nonce"]=nonce
        let payload=try JSONEncoder().encode(input)
        let data=try JSONEncoder().encode(["payload":payload,"signature":signer.signature(for:payload)])
        let result=try request("model-config",body:data)
        guard let address=result["address"] as? String, let model=result["model"] as? String, result["key"]==nil else {throw Problem("未收到有效的手机确认。")}
        return ["address":address, "model":model]
    }
}
