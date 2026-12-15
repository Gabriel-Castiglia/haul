//
//  FirmaYtDlp.swift
//  Haul: a graphical front end for yt-dlp.
//
//  Copyright (C) 2026 Gabriel Castiglia. Licensed under the GNU GPL, version 2 only.
//  Date: December 5, 2026
//  SPDX-License-Identifier: GPL-2.0-only
//
//  This program is free software: you can redistribute it and/or modify it under the terms of
//  the GNU General Public License, version 2, as published by the Free Software Foundation.
//  It is distributed WITHOUT ANY WARRANTY. See the LICENSE file for details.
//

import CryptoKit
import Foundation
import Security

// The yt-dlp project's signature of its checksum list (SHA2-256SUMS.sig, an OpenPGP signature made with gpg), checked
// against the project's public key that ships inside Haul (Resources/yt-dlp-public.key, the key the project publishes
// in its repository). Without it, the checksum list proves only that the download was not damaged; with it, that the
// list is the project's own. macOS has no gpg, so the little that is needed is read here, as Haul for Windows does: the
// key's RSA numbers, and a version 4 signature of binary data with SHA-256 or SHA-512 (what gpg makes for yt-dlp).
// Anything else is refused.
enum FirmaYtDlp {
    // The project's key, as published, from the app's resources.
    static let clave: [UInt8]? = {
        guard let url = Bundle.main.url(forResource: "yt-dlp-public", withExtension: "key"),
              let texto = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return desarmar(texto)
    }()

    // Whether "firma" is a valid signature of exactly "datos" by the yt-dlp project's key.
    static func valida(_ datos: Data, _ firma: Data) -> Bool {
        guard let clave else { return false }
        return valida(datos, firma, clave: clave)
    }

    // The same, for a given key (an OpenPGP public key, binary).
    static func valida(_ datos: Data, _ firma: Data, clave: [UInt8]) -> Bool {
        let firma = [UInt8](firma)
        guard let claves = try? claves(clave), let paquetes = try? paquetes(firma) else { return false }
        for (etiqueta, c) in paquetes where etiqueta == 2 {
            // v4, binary data, RSA
            guard c.count >= 6, c[0] == 4, c[1] == 0x00, c[2] == 1, c[3] == 8 || c[3] == 10 else { return false }
            let sha512 = c[3] == 10
            let conHash = Int(c[4]) << 8 | Int(c[5])
            let fin = 6 + conHash                                  // the part the signature covers ends here
            guard fin + 2 <= c.count else { return false }
            let sinHash = Int(c[fin]) << 8 | Int(c[fin + 1])
            guard fin + 2 + sinHash + 2 <= c.count else { return false }
            let emisor = emisor(Array(c[6..<fin])) ?? emisor(Array(c[(fin + 2)..<(fin + 2 + sinHash)]))
            var p = fin + 2 + sinHash + 2                          // after the 16 leftmost bits of the hash
            guard let s = try? mpi(c, &p) else { return false }
            // the hash covers the data, the signature's hashed part and a trailer with that part's length
            let cola: [UInt8] = [0x04, 0xFF, UInt8(truncatingIfNeeded: fin >> 24), UInt8(truncatingIfNeeded: fin >> 16),
                                 UInt8(truncatingIfNeeded: fin >> 8), UInt8(truncatingIfNeeded: fin)]
            let resumen: Data
            if sha512 {
                var h = SHA512(); h.update(data: datos); h.update(data: Data(c[0..<fin])); h.update(data: Data(cola))
                resumen = Data(h.finalize())
            } else {
                var h = SHA256(); h.update(data: datos); h.update(data: Data(c[0..<fin])); h.update(data: Data(cola))
                resumen = Data(h.finalize())
            }
            let algoritmo: SecKeyAlgorithm = sha512 ? .rsaSignatureDigestPKCS1v15SHA512 : .rsaSignatureDigestPKCS1v15SHA256
            for (id, n, e) in claves where emisor == nil || emisor == id {
                guard let k = claveRSA(n, e) else { continue }
                // The signature is an integer: put back the leading zeros it may have lost, up to the modulus length.
                let largo = n.drop(while: { $0 == 0 }).count
                guard s.count <= largo else { continue }
                let firmaRSA = Data(repeating: 0, count: largo - s.count) + Data(s)
                if SecKeyVerifySignature(k, algoritmo, resumen as CFData, firmaRSA as CFData, nil) { return true }
            }
            return false
        }
        return false
    }

    // The bytes of an ASCII-armored block: the base64 between the header and the checksum line.
    static func desarmar(_ armado: String) -> [UInt8]? {
        let lineas = armado.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        guard var i = lineas.firstIndex(where: { $0.hasPrefix("-----BEGIN") }) else { return nil }
        i += 1
        while i < lineas.count && !lineas[i].isEmpty { i += 1 }    // the header lines end at an empty one
        var b64 = ""
        i += 1
        while i < lineas.count && !lineas[i].hasPrefix("=") && !lineas[i].hasPrefix("-----") {
            b64 += lineas[i].trimmingCharacters(in: .whitespaces)
            i += 1
        }
        return Data(base64Encoded: b64).map { [UInt8]($0) }
    }

    private struct Mal: Error {}

    // The packets of an OpenPGP message: tag and body (new and old length formats).
    private static func paquetes(_ b: [UInt8]) throws -> [(Int, [UInt8])] {
        var lista: [(Int, [UInt8])] = []
        var p = 0
        func byte() throws -> Int { guard p < b.count else { throw Mal() }; defer { p += 1 }; return Int(b[p]) }
        while p < b.count {
            let cabeza = try byte()
            if cabeza & 0x80 == 0 { break }
            var etiqueta: Int, largo: Int
            if cabeza & 0x40 != 0 {
                etiqueta = cabeza & 0x3F
                let o = try byte()
                if o < 192 { largo = o }
                else if o < 224 { largo = ((o - 192) << 8) + (try byte()) + 192 }
                else if o == 255 { largo = (try byte()) << 24 | (try byte()) << 16 | (try byte()) << 8 | (try byte()) }
                else { break }                                       // partial lengths: never used for keys or signatures
            } else {
                etiqueta = (cabeza >> 2) & 0x0F
                switch cabeza & 3 {
                case 0: largo = try byte()
                case 1: largo = (try byte()) << 8 | (try byte())
                case 2: largo = (try byte()) << 24 | (try byte()) << 16 | (try byte()) << 8 | (try byte())
                default: largo = b.count - p
                }
            }
            guard largo >= 0, p + largo <= b.count else { throw Mal() }
            lista.append((etiqueta, Array(b[p..<(p + largo)])))
            p += largo
        }
        return lista
    }

    // Every RSA key (the primary and its subkeys) with its key ID, the last 8 bytes of its v4 fingerprint.
    private static func claves(_ clave: [UInt8]) throws -> [([UInt8], [UInt8], [UInt8])] {
        var lista: [([UInt8], [UInt8], [UInt8])] = []
        for (etiqueta, c) in try paquetes(clave) {
            guard etiqueta == 6 || etiqueta == 14, c.count >= 6, c[0] == 4, c[5] == 1 else { continue }
            var p = 6
            let n = try mpi(c, &p), e = try mpi(c, &p)
            let huella = Array(Insecure.SHA1.hash(data: Data([0x99, UInt8(truncatingIfNeeded: c.count >> 8), UInt8(truncatingIfNeeded: c.count)] + c)))
            lista.append((Array(huella.suffix(8)), n, e))
        }
        return lista
    }

    // The issuer of a signature, from its subpackets: the key ID, or the end of the issuer fingerprint.
    private static func emisor(_ sub: [UInt8]) -> [UInt8]? {
        var p = 0
        while p < sub.count {
            var largo = Int(sub[p]); p += 1
            if largo >= 192 && largo < 255 {
                guard p < sub.count else { return nil }
                largo = ((largo - 192) << 8) + Int(sub[p]) + 192; p += 1
            } else if largo == 255 {
                guard p + 4 <= sub.count else { return nil }
                largo = Int(sub[p]) << 24 | Int(sub[p + 1]) << 16 | Int(sub[p + 2]) << 8 | Int(sub[p + 3]); p += 4
            }
            guard largo > 0, p + largo <= sub.count else { return nil }
            let tipo = Int(sub[p]) & 0x7F
            if tipo == 16 && largo == 9 { return Array(sub[(p + 1)..<(p + 9)]) }
            if tipo == 33 && largo == 22 { return Array(sub[(p + 14)..<(p + 22)]) }
            p += largo
        }
        return nil
    }

    // A multiprecision integer: its length in bits, then its bytes.
    private static func mpi(_ b: [UInt8], _ p: inout Int) throws -> [UInt8] {
        guard p + 2 <= b.count else { throw Mal() }
        let bits = Int(b[p]) << 8 | Int(b[p + 1])
        let largo = (bits + 7) / 8
        guard p + 2 + largo <= b.count else { throw Mal() }
        defer { p += 2 + largo }
        return Array(b[(p + 2)..<(p + 2 + largo)])
    }

    // An RSA public key for the Security framework, from its modulus and exponent (PKCS #1 RSAPublicKey, DER).
    private static func claveRSA(_ n: [UInt8], _ e: [UInt8]) -> SecKey? {
        func largoDER(_ l: Int) -> [UInt8] {
            if l < 0x80 { return [UInt8(l)] }
            var bytes: [UInt8] = []
            var x = l
            while x > 0 { bytes.insert(UInt8(x & 0xFF), at: 0); x >>= 8 }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func entero(_ v: [UInt8]) -> [UInt8] {
            var v = Array(v.drop(while: { $0 == 0 }))
            if v.isEmpty { v = [0] }
            if v[0] & 0x80 != 0 { v.insert(0, at: 0) }               // DER integers are signed
            return [0x02] + largoDER(v.count) + v
        }
        let cuerpo = entero(n) + entero(e)
        let der = Data([0x30] + largoDER(cuerpo.count) + cuerpo)
        let atributos: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der as CFData, atributos as CFDictionary, nil)
    }
}
