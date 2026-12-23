import CryptoKit
import Foundation

/// One certificate of an Intel PCK chain, parsed with the strict profile Intel
/// uses (the same grammar as malibu-core `verify/internal/tee/pckcert.go`)
/// instead of a general X.509 library, so every Malibu verifier accepts exactly
/// the same chains. Only basicConstraints and keyUsage may be critical, every
/// element must be minimally DER-encoded, and nothing may be left over.
struct PCKCertificate {
    let der: Bytes
    let signedPart: Bytes
    let signature: Bytes
    let issuer: Bytes
    let subject: Bytes
    let commonName: Bytes
    let publicKey: P256.Signing.PublicKey
    let notBefore: Int64
    let notAfter: Int64
    private(set) var isCA = false
    private(set) var hasKeyUsage = false
    private(set) var canSignCertificates = false
    private(set) var canSignData = false
    private(set) var hasSGXExtension = false

    init(der input: Bytes) throws {
        let certificate = try DER.single(input[...], tag: DER.sequence)
        let top = try DER.children(certificate.value)
        guard top.count == 3, top[0].tag == DER.sequence, top[1].raw.elementsEqual(DER.ecdsaWithSHA256) else {
            throw chainError("certificate is not ECDSA-SHA256 X.509")
        }
        let (unused, signatureDER) = try DER.bitString(top[2])
        guard unused == 0 else { throw chainError("malformed certificate signature") }
        der = input
        signedPart = Bytes(top[0].raw)
        signature = try DER.rawECDSASignature(signatureDER)

        let fields = try DER.children(top[0].value)
        guard fields.count == 8, fields[0].raw.elementsEqual(DER.version3) else {
            throw chainError("certificate is not v3 in the Intel profile")
        }
        _ = try DER.positiveInteger(fields[1], maxLength: 20)
        guard fields[2].raw.elementsEqual(DER.ecdsaWithSHA256) else {
            throw chainError("certificate signature algorithm mismatch")
        }
        _ = try DER.commonName(fields[3])
        issuer = Bytes(fields[3].raw)
        guard fields[4].tag == DER.sequence else { throw chainError("malformed validity") }
        let validity = try DER.children(fields[4].value)
        guard validity.count == 2 else { throw chainError("malformed validity") }
        notBefore = try DER.time(validity[0])
        notAfter = try DER.time(validity[1])
        commonName = try DER.commonName(fields[5])
        subject = Bytes(fields[5].raw)
        guard fields[6].raw.count == DER.p256KeyPrefix.count + 64, fields[6].raw.starts(with: DER.p256KeyPrefix),
              let key = try? P256.Signing.PublicKey(x963Representation: fields[6].raw.suffix(65)) else {
            throw chainError("certificate key is not a valid uncompressed P-256 key")
        }
        publicKey = key
        guard fields[7].tag == DER.context3 else { throw chainError("certificate extensions missing") }
        try parseExtensions(fields[7].value)
    }

    private mutating func parseExtensions(_ wrapper: ArraySlice<UInt8>) throws {
        let extensions = try DER.children(try DER.single(wrapper, tag: DER.sequence).value)
        guard !extensions.isEmpty else { throw chainError("malformed extensions") }
        var seen = Set<Bytes>()
        for ext in extensions {
            guard ext.tag == DER.sequence else { throw chainError("malformed extension") }
            let parts = try DER.children(ext.value)
            let critical = parts.count == 3
            guard parts.count == 2 || critical, parts[parts.count - 1].tag == DER.octetString,
                  !critical || (parts[1].tag == DER.boolean && parts[1].value.elementsEqual([0xff])) else {
                throw chainError("malformed extension")
            }
            let oid = try DER.oid(parts[0])
            guard seen.insert(oid).inserted else { throw chainError("duplicate certificate extension") }
            guard !critical || oid == DER.oidBasicConstraints || oid == DER.oidKeyUsage else {
                throw chainError("unknown critical certificate extension")
            }
            let value = parts[parts.count - 1].value
            switch oid {
            case DER.oidBasicConstraints:
                var items = try DER.children(try DER.single(value, tag: DER.sequence).value)[...]
                if let first = items.first, first.tag == DER.boolean {
                    guard first.value.elementsEqual([0xff]) else { throw chainError("malformed basicConstraints") }
                    isCA = true
                    items.removeFirst()
                }
                if let pathLength = items.first {
                    if !pathLength.raw.elementsEqual([DER.integer, 1, 0]) {
                        _ = try DER.positiveInteger(pathLength, maxLength: 4)
                    }
                    items.removeFirst()
                }
                guard items.isEmpty else { throw chainError("malformed basicConstraints") }
            case DER.oidKeyUsage:
                let (_, bits) = try DER.bitString(try DER.single(value, tag: DER.bitStringTag))
                guard let first = bits.first else { throw chainError("malformed keyUsage") }
                hasKeyUsage = true
                canSignData = first & 0x80 != 0
                canSignCertificates = first & 0x04 != 0
            case DER.oidSGXExtension:
                hasSGXExtension = true
            default:
                break
            }
        }
    }

    func isSigned(by parent: PCKCertificate) -> Bool {
        issuer == parent.subject && verifyP256(parent.publicKey, signature: signature, over: signedPart)
    }

    func isValid(at date: Date) -> Bool {
        let now = date.timeIntervalSince1970
        return now >= Double(notBefore) && now <= Double(notAfter)
    }

    /// Splits a PEM chain into DER certificates. Lines end in LF or CRLF, only
    /// CERTIFICATE blocks and blank lines are allowed, and the base64 must be
    /// canonical. Trailing NUL padding is ignored.
    static func pemChain(_ pem: Bytes) throws -> [Bytes] {
        var text = pem[...]
        while text.last == 0 { text.removeLast() }
        let begin = Bytes("-----BEGIN CERTIFICATE-----".utf8)
        let end = Bytes("-----END CERTIFICATE-----".utf8)
        var certificates = [Bytes]()
        var body: Bytes?
        for var line in text.split(separator: 0x0a, omittingEmptySubsequences: false) {
            if line.last == 0x0d { line.removeLast() }
            if let base64 = body {
                if line.elementsEqual(end) {
                    let encoded = Data(base64)
                    guard let decoded = Data(base64Encoded: encoded), !decoded.isEmpty,
                          decoded.base64EncodedData() == encoded else {
                        throw chainError("PCK chain has non-canonical base64")
                    }
                    certificates.append(Bytes(decoded))
                    body = nil
                } else {
                    guard !line.isEmpty, line.allSatisfy(isBase64) else {
                        throw chainError("PCK chain has malformed PEM data")
                    }
                    body = base64 + line
                }
            } else if line.elementsEqual(begin) {
                body = []
            } else if !line.isEmpty {
                throw chainError("PCK chain has malformed PEM data")
            }
        }
        guard body == nil else { throw chainError("PCK chain has an unterminated PEM block") }
        return certificates
    }

    private static func isBase64(_ c: UInt8) -> Bool {
        switch c {
        case 0x30...0x39, 0x41...0x5a, 0x61...0x7a, 0x2b, 0x2f, 0x3d: return true
        default: return false
        }
    }
}

func verifyP256(_ key: P256.Signing.PublicKey, signature: Bytes, over message: Bytes) -> Bool {
    guard let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return key.isValidSignature(parsed, for: Data(message))
}

private func chainError(_ detail: String) -> QuoteError { QuoteError(.chain, detail) }

/// The small DER subset PCK certificates need.
private enum DER {
    static let boolean: UInt8 = 0x01, integer: UInt8 = 0x02, bitStringTag: UInt8 = 0x03, octetString: UInt8 = 0x04
    static let objectID: UInt8 = 0x06, utf8String: UInt8 = 0x0c, printableString: UInt8 = 0x13
    static let utcTime: UInt8 = 0x17, generalizedTime: UInt8 = 0x18
    static let sequence: UInt8 = 0x30, set: UInt8 = 0x31, context3: UInt8 = 0xa3

    static let oidCommonName: Bytes = [0x55, 0x04, 0x03]
    static let oidBasicConstraints: Bytes = [0x55, 0x1d, 0x13]
    static let oidKeyUsage: Bytes = [0x55, 0x1d, 0x0f]
    /// 1.2.840.113741.1.13.1
    static let oidSGXExtension: Bytes = [0x2a, 0x86, 0x48, 0x86, 0xf8, 0x4d, 0x01, 0x0d, 0x01]
    static let ecdsaWithSHA256: Bytes = [0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]
    /// SubjectPublicKeyInfo header of an uncompressed P-256 key, through 0x04.
    static let p256KeyPrefix: Bytes = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
        0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
    ]
    static let version3: Bytes = [0xa0, 0x03, 0x02, 0x01, 0x02]

    struct Element {
        let tag: UInt8
        let raw: ArraySlice<UInt8>
        let value: ArraySlice<UInt8>
    }

    static func next(_ input: ArraySlice<UInt8>) throws -> (Element, rest: ArraySlice<UInt8>) {
        let start = input.startIndex
        guard input.count >= 2 else { throw chainError("DER truncated") }
        let tag = input[start]
        guard tag & 0x1f != 0x1f else { throw chainError("DER high tag number") }
        var length = Int(input[start + 1])
        var header = 2
        if length & 0x80 != 0 {
            let count = length & 0x7f
            guard (1...3).contains(count), input.count >= 2 + count, input[start + 2] != 0 else {
                throw chainError("invalid DER length")
            }
            length = input[(start + 2)..<(start + 2 + count)].reduce(0) { $0 << 8 | Int($1) }
            guard length >= 0x80 else { throw chainError("DER length is not minimal") }
            header += count
        }
        guard input.count - header >= length else { throw chainError("DER element overruns its buffer") }
        let end = start + header + length
        return (Element(tag: tag, raw: input[start..<end], value: input[(start + header)..<end]), input[end...])
    }

    /// The only element in `input`, which must have `tag`.
    static func single(_ input: ArraySlice<UInt8>, tag: UInt8) throws -> Element {
        let (element, rest) = try next(input)
        guard element.tag == tag, rest.isEmpty else { throw chainError("unexpected DER element") }
        return element
    }

    static func children(_ value: ArraySlice<UInt8>) throws -> [Element] {
        var out = [Element]()
        var remaining = value
        while !remaining.isEmpty {
            let (element, rest) = try next(remaining)
            out.append(element)
            remaining = rest
        }
        return out
    }

    /// The encoded OID bytes, after checking that they are minimally encoded.
    static func oid(_ element: Element) throws -> Bytes {
        guard element.tag == objectID, let last = element.value.last, last & 0x80 == 0 else {
            throw chainError("malformed OID")
        }
        var length = 0
        for byte in element.value {
            guard length > 0 || byte != 0x80, length < 9 else { throw chainError("malformed OID") }
            length = byte & 0x80 == 0 ? 0 : length + 1
        }
        return Bytes(element.value)
    }

    static func positiveInteger(_ element: Element, maxLength: Int) throws -> Bytes {
        var value = Bytes(element.value)
        guard element.tag == integer, let first = value.first, first & 0x80 == 0 else {
            throw chainError("malformed INTEGER")
        }
        if first == 0 {
            guard value.count > 1, value[1] & 0x80 != 0 else { throw chainError("INTEGER out of range") }
            value.removeFirst()
        }
        guard value.count <= maxLength else { throw chainError("INTEGER out of range") }
        return value
    }

    static func bitString(_ element: Element) throws -> (unused: Int, bits: ArraySlice<UInt8>) {
        guard element.tag == bitStringTag, let unused = element.value.first, unused <= 7 else {
            throw chainError("malformed BIT STRING")
        }
        let bits = element.value.dropFirst()
        if unused > 0 {
            guard let last = bits.last, last & (1 << unused - 1) == 0 else { throw chainError("malformed BIT STRING") }
        }
        return (Int(unused), bits)
    }

    /// Validates a Name and returns its single common name (empty if none).
    static func commonName(_ element: Element) throws -> Bytes {
        guard element.tag == sequence else { throw chainError("malformed Name") }
        var names = [Bytes]()
        for rdn in try children(element.value) {
            let attributes = try children(rdn.value)
            guard rdn.tag == set, !attributes.isEmpty else { throw chainError("malformed Name") }
            for attribute in attributes {
                let pair = try children(attribute.value)
                guard attribute.tag == sequence, pair.count == 2,
                      pair[1].tag == printableString || pair[1].tag == utf8String else {
                    throw chainError("unsupported Name attribute")
                }
                if try oid(pair[0]) == oidCommonName { names.append(Bytes(pair[1].value)) }
            }
        }
        guard names.count <= 1 else { throw chainError("Name has more than one common name") }
        return names.first ?? []
    }

    /// Seconds since 1970 of a UTCTime or GeneralizedTime ending in Z.
    static func time(_ element: Element) throws -> Int64 {
        var digits = Bytes(element.value)
        guard digits.popLast() == 0x5a, digits.allSatisfy({ (0x30...0x39).contains($0) }),
              (element.tag == utcTime && digits.count == 12) || (element.tag == generalizedTime && digits.count == 14)
        else { throw chainError("unsupported certificate time") }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + Int($1 - 0x30) } }
        let yearDigits = digits.count - 10
        var year = number(0..<yearDigits)
        if yearDigits == 2 { year += year >= 50 ? 1900 : 2000 }
        let part = (0..<5).map { number((yearDigits + 2 * $0)..<(yearDigits + 2 * $0 + 2)) }
        let (month, day, hour, minute, second) = (part[0], part[1], part[2], part[3], part[4])
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let monthLengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...12).contains(month), (1...monthLengths[month - 1]).contains(day),
              hour <= 23, minute <= 59, second <= 59 else {
            throw chainError("certificate time out of range")
        }
        // Days from civil date (proleptic Gregorian calendar).
        let y = (month <= 2 ? year - 1 : year) + 400
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let days = (era - 1) * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
        return Int64(days * 86_400 + hour * 3_600 + minute * 60 + second)
    }

    /// Converts a DER ECDSA-Sig-Value to raw r || s.
    static func rawECDSASignature(_ der: ArraySlice<UInt8>) throws -> Bytes {
        let integers = try children(try single(der, tag: sequence).value)
        guard integers.count == 2 else { throw chainError("malformed ECDSA signature") }
        return try integers.flatMap { element -> Bytes in
            let value = try positiveInteger(element, maxLength: 32)
            return Bytes(repeating: 0, count: 32 - value.count) + value
        }
    }
}
