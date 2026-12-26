#!/usr/bin/swift
// Read only the usage summary from an Easydict diagnostic ZIP. Never extract the archive.
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func readSettings(_ archive: URL) throws -> Data {
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.arguments = ["-p", archive.path, "*/settings.json"]
    unzip.environment = [:]
    unzip.standardInput = FileHandle.nullDevice
    unzip.standardError = FileHandle.nullDevice
    let pipe = Pipe()
    unzip.standardOutput = pipe
    try unzip.run()

    // Bound decompression of untrusted issue attachments.
    let reader = pipe.fileHandleForReading
    var data = Data()
    while let chunk = try reader.read(upToCount: 65536), !chunk.isEmpty {
        data.append(chunk)
        if data.count > 2 * 1024 * 1024 {
            reader.closeFile()
            unzip.terminate()
            fail("settings.json 超过 2 MiB。")
        }
    }
    unzip.waitUntilExit()
    guard unzip.terminationStatus == 0 else { fail("无法读取 ZIP 中的 settings.json。") }
    return data
}

func decrypt(_ ciphertext: Data) -> Data {
    let query: [CFString: Any] = [
        kSecClass: kSecClassKey,
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        kSecAttrApplicationTag: Data("com.izual.Easydict.diagnostics.usage.v1".utf8),
        kSecReturnRef: true,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, let item else {
        fail("无法访问钥匙串中的 Easydict Usage Diagnostics v1（OSStatus \(status)）。")
    }
    guard let plaintext = SecKeyCreateDecryptedData(
        item as! SecKey, .eciesEncryptionStandardVariableIVX963SHA256AESGCM, ciphertext as CFData, nil
    ) else { fail("解密失败，请检查私钥和日志完整性。") }
    return plaintext as Data
}

guard CommandLine.arguments.count == 2 else { fail("用法：decrypt-usage.swift <日志.zip>") }
do {
    let data = try readSettings(URL(fileURLWithPath: CommandLine.arguments[1]))
    let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let usage = settings?["usage"] as? [String: Any],
          let encoded = usage["encrypted"] as? String,
          let ciphertext = Data(base64Encoded: encoded) else { fail("日志中没有有效的加密使用统计。") }
    guard usage["version"] as? Int == 1 else { fail("不支持该使用统计版本。") }
    let summary = try JSONSerialization.jsonObject(with: decrypt(ciphertext))
    let output = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: output, as: UTF8.self))
} catch {
    fail("无法读取日志或解析使用统计。")
}
