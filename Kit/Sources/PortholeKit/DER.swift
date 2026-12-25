import Foundation

/// Just enough DER to write one self-signed certificate and read a signature back out of one.
enum DER {
    static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        if body.count < 0x80 {
            out.append(UInt8(body.count))
        } else {
            let length = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0.drop { $0 == 0 }) }
            out.append(0x80 | UInt8(length.count))
            out.append(length)
        }
        return out + body
    }

    static func sequence(_ parts: Data...) -> Data { tlv(0x30, parts.reduce(Data(), +)) }
    static func bitString(_ body: Data) -> Data { tlv(0x03, Data([0]) + body) }

    /// Expects big-endian bytes and adds the zero that keeps a high first bit positive.
    static func integer(_ bytes: Data) -> Data {
        let trimmed = bytes.drop { $0 == 0 }
        let body = trimmed.isEmpty ? Data([0]) : Data(trimmed)
        return tlv(0x02, body[body.startIndex] & 0x80 != 0 ? Data([0]) + body : body)
    }

    static func time(_ date: Date) -> Data {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Data(format.string(from: date).utf8))
    }

    /// Splits the first element off `data`.
    static func next(_ data: inout Data) -> (tag: UInt8, body: Data)? {
        let bytes = Data(data)
        guard bytes.count >= 2 else { return nil }
        var offset = 2
        var length = Int(bytes[1])
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard (1...4).contains(count), bytes.count >= 2 + count else { return nil }
            length = bytes[2..<(2 + count)].reduce(0) { $0 << 8 | Int($1) }
            offset += count
        }
        guard bytes.count - offset >= length else { return nil }
        data = Data(bytes[(offset + length)...])
        return (bytes[0], Data(bytes[offset..<(offset + length)]))
    }

    /// The signature at the end of an X.509 certificate.
    static func signature(ofCertificate der: Data) -> Data? {
        var rest = der
        guard let certificate = next(&rest), certificate.tag == 0x30 else { return nil }
        var body = certificate.body
        guard next(&body) != nil, next(&body) != nil,
              let signature = next(&body), signature.tag == 0x03, signature.body.count > 1 else { return nil }
        return Data(signature.body.dropFirst())
    }
}

enum PEM {
    static func encode(_ der: Data) -> String {
        "-----BEGIN CERTIFICATE-----\n\(der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]))\n-----END CERTIFICATE-----\n"
    }

    static func decode(_ pem: String) -> Data? {
        guard let start = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem.range(of: "-----END CERTIFICATE-----", range: start.upperBound..<pem.endIndex) else { return nil }
        return Data(base64Encoded: String(pem[start.upperBound..<end.lowerBound]), options: .ignoreUnknownCharacters)
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        guard hex.utf8.count.isMultiple(of: 2) else { return nil }
        self.init(capacity: hex.utf8.count / 2)
        var digits = hex.utf8.makeIterator()
        func nibble(_ c: UInt8) -> UInt8? { Character(UnicodeScalar(c)).hexDigitValue.map(UInt8.init) }
        while let high = digits.next(), let low = digits.next() {
            guard let high = nibble(high), let low = nibble(low) else { return nil }
            append(high << 4 | low)
        }
    }
}
