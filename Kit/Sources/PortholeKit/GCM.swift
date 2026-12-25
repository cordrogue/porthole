import CMoonlight
import CryptoKit
import Foundation

/// Lends CryptoKit's AES-GCM to the C core. See AppleCrypto.h.
enum GCM {
    static func install() {
        PHSetGCM({ key, iv, ivLength, input, length, output, tag, tagLength in
            guard let key, let iv, let output, let tag, tagLength == 16 else { return false }
            let secret = SymmetricKey(data: UnsafeRawBufferPointer(start: key, count: 16))
            guard let nonce = try? AES.GCM.Nonce(data: UnsafeRawBufferPointer(start: iv, count: Int(ivLength))),
                  let box = try? AES.GCM.seal(UnsafeRawBufferPointer(start: input, count: Int(length)), using: secret, nonce: nonce)
            else { return false }
            box.ciphertext.copyBytes(to: output, count: box.ciphertext.count)
            box.tag.copyBytes(to: tag, count: 16)
            return true
        }, { key, iv, ivLength, tag, tagLength, input, length, output in
            guard let key, let iv, let output, let tag, tagLength == 16 else { return false }
            let secret = SymmetricKey(data: UnsafeRawBufferPointer(start: key, count: 16))
            guard let nonce = try? AES.GCM.Nonce(data: UnsafeRawBufferPointer(start: iv, count: Int(ivLength))),
                  let box = try? AES.GCM.SealedBox(
                    nonce: nonce,
                    ciphertext: UnsafeRawBufferPointer(start: input, count: Int(length)),
                    tag: UnsafeRawBufferPointer(start: tag, count: 16)),
                  let plain = try? AES.GCM.open(box, using: secret) else { return false }
            plain.copyBytes(to: output, count: plain.count)
            return true
        })
    }
}
