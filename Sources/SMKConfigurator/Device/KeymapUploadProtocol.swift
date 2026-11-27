import Foundation

/// 32-byte packet framing for the BEGIN/CHUNK/COMMIT/ERASE keymap-upload
/// protocol shared with the firmware (Sources/SMKCore/KeymapProtocol.swift
/// in the SMK firmware repo, ported from the former Sources/components/
/// smk_keymap_protocol.c). See
/// ~/esp/SMK/docs/superpowers/specs/2026-07-31-runtime-keymap-updates-design.md.
enum KeymapUploadProtocol {
    static let packetLength = 32
    static let maxChunkDataLength = 28 // packetLength - 4-byte CHUNK header

    private enum Opcode: UInt8 {
        case begin = 0x01
        case chunk = 0x02
        case commit = 0x03
        case erase = 0x04
    }

    static func begin(totalLen: UInt16) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: packetLength)
        p[0] = Opcode.begin.rawValue
        p[1] = UInt8(totalLen & 0xFF)
        p[2] = UInt8((totalLen >> 8) & 0xFF)
        return p
    }

    static func chunk(offset: UInt16, data: ArraySlice<UInt8>) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: packetLength)
        p[0] = Opcode.chunk.rawValue
        p[1] = UInt8(offset & 0xFF)
        p[2] = UInt8((offset >> 8) & 0xFF)
        p[3] = UInt8(data.count)
        for (i, byte) in data.enumerated() {
            p[4 + i] = byte
        }
        return p
    }

    static func commit(crc32: UInt32) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: packetLength)
        p[0] = Opcode.commit.rawValue
        p[1] = UInt8(crc32 & 0xFF)
        p[2] = UInt8((crc32 >> 8) & 0xFF)
        p[3] = UInt8((crc32 >> 16) & 0xFF)
        p[4] = UInt8((crc32 >> 24) & 0xFF)
        return p
    }

    static func erase() -> [UInt8] {
        var p = [UInt8](repeating: 0, count: packetLength)
        p[0] = Opcode.erase.rawValue
        return p
    }

    /// Standard bitwise IEEE 802.3 / zlib-compatible CRC32 (poly 0xEDB88320,
    /// init/final 0xFFFFFFFF) — implemented independently (no shared
    /// library) on both firmware platforms and here, matching by
    /// construction rather than by dependency.
    static func crc32(_ data: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(bitPattern: crc & 1))
                crc = (crc >> 1) ^ (0xEDB88320 & mask)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    /// Response timeout in ms for a request packet, chosen by its opcode
    /// (byte 0). COMMIT and ERASE make flash-backed firmware erase/program
    /// flash (hundreds of ms on STM32F4; radio-timeslot paced on nRF52840,
    /// up to ~1 s while BLE-connected), so they get 5 s; BEGIN, CHUNK, CAPS
    /// and anything unknown keep 1 s.
    static let defaultResponseTimeoutMs: Int32 = 1000
    static let flashResponseTimeoutMs: Int32 = 5000

    static func responseTimeoutMs(forRequest packet: [UInt8]) -> Int32 {
        switch packet.first {
        case Opcode.commit.rawValue, Opcode.erase.rawValue: flashResponseTimeoutMs
        default: defaultResponseTimeoutMs
        }
    }

    /// Checks that `response` is an ack for `request`: status byte 0 is OK
    /// and byte 1 echoes the request's opcode (firmware
    /// `smkKeymapDispatchPacket` sets `response[1] = opcode`). A mismatched
    /// echo means a stale or foreign response, which must not count as
    /// success. Throws `.nak` for a short or non-OK response and
    /// `.responseMismatch` for a wrong opcode echo.
    static func validate(response: [UInt8], forRequest request: [UInt8]) throws {
        guard response.count >= 2, isAck(response) else {
            throw DeviceTransportError.nak
        }
        guard let opcode = request.first, response[1] == opcode else {
            throw DeviceTransportError.responseMismatch(
                expected: request.first ?? 0, got: response[1])
        }
    }

    static func isAck(_ response: [UInt8]) -> Bool {
        response.first == 0x00
    }
}
