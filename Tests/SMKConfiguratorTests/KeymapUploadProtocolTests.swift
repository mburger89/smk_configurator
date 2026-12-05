import Testing
@testable import SMKConfigurator

@Suite("KeymapUploadProtocol frames BEGIN/CHUNK/COMMIT/ERASE packets correctly")
struct KeymapUploadProtocolTests {
    @Test("begin() encodes opcode 0x01 and total length as u16 LE")
    func beginEncoding() {
        let packet = KeymapUploadProtocol.begin(totalLen: 0x0102)
        #expect(packet.count == 32)
        #expect(packet[0] == 0x01)
        #expect(packet[1] == 0x02)
        #expect(packet[2] == 0x01)
    }

    @Test("chunk() encodes opcode 0x02, offset, length, and data")
    func chunkEncoding() {
        let data: [UInt8] = [0xAA, 0xBB, 0xCC]
        let packet = KeymapUploadProtocol.chunk(offset: 0x0010, data: data[...])
        #expect(packet[0] == 0x02)
        #expect(packet[1] == 0x10)
        #expect(packet[2] == 0x00)
        #expect(packet[3] == 3)
        #expect(Array(packet[4..<7]) == data)
    }

    @Test("commit() encodes opcode 0x03 and crc32 as u32 LE")
    func commitEncoding() {
        let packet = KeymapUploadProtocol.commit(crc32: 0x04030201)
        #expect(packet[0] == 0x03)
        #expect(Array(packet[1...4]) == [0x01, 0x02, 0x03, 0x04])
    }

    @Test("erase() encodes opcode 0x04 with no payload")
    func eraseEncoding() {
        let packet = KeymapUploadProtocol.erase()
        #expect(packet[0] == 0x04)
        #expect(packet[1...].allSatisfy { $0 == 0 })
    }

    @Test("crc32 matches the known IEEE 802.3 test vector for \"123456789\"")
    func crc32KnownVector() {
        let bytes = Array("123456789".utf8)
        #expect(KeymapUploadProtocol.crc32(bytes) == 0xCBF43926)
    }

    @Test("isAck reads the status byte")
    func ackDetection() {
        #expect(KeymapUploadProtocol.isAck([0x00, 0x01]))
        #expect(!KeymapUploadProtocol.isAck([0x01, 0x01]))
    }
}

@Suite("Response timeout and opcode-echo checks")
struct ResponseCheckTests {
    @Test("COMMIT and ERASE get 5 s, everything else 1 s")
    func timeouts() {
        #expect(KeymapUploadProtocol.responseTimeoutMs(forRequest: KeymapUploadProtocol.commit(crc32: 1)) == 5000)
        #expect(KeymapUploadProtocol.responseTimeoutMs(forRequest: KeymapUploadProtocol.erase()) == 5000)
        #expect(KeymapUploadProtocol.responseTimeoutMs(forRequest: KeymapUploadProtocol.begin(totalLen: 1)) == 1000)
        #expect(KeymapUploadProtocol.responseTimeoutMs(forRequest: KeymapUploadProtocol.chunk(offset: 0, data: [1][...])) == 1000)
        #expect(KeymapUploadProtocol.responseTimeoutMs(forRequest: [0x05] + [UInt8](repeating: 0, count: 31)) == 1000)
        #expect(KeymapUploadProtocol.responseTimeoutMs(forRequest: []) == 1000)
    }

    @Test("validate accepts an OK response echoing the opcode")
    func echoOk() throws {
        try KeymapUploadProtocol.validate(response: [0x00, 0x03], forRequest: KeymapUploadProtocol.commit(crc32: 0))
    }

    @Test("validate throws responseMismatch on a wrong echo")
    func echoMismatch() {
        #expect(throws: DeviceTransportError.responseMismatch(expected: 0x03, got: 0x02)) {
            try KeymapUploadProtocol.validate(response: [0x00, 0x02], forRequest: KeymapUploadProtocol.commit(crc32: 0))
        }
    }

    @Test("validate throws nak on error status or short response")
    func nak() {
        #expect(throws: DeviceTransportError.nak) {
            try KeymapUploadProtocol.validate(response: [0x01, 0x03], forRequest: KeymapUploadProtocol.commit(crc32: 0))
        }
        #expect(throws: DeviceTransportError.nak) {
            try KeymapUploadProtocol.validate(response: [0x00], forRequest: KeymapUploadProtocol.erase())
        }
    }
}

@Suite("KeymapUploader drives BEGIN/CHUNK.../COMMIT over a transport")
struct KeymapUploaderTests {
    final class MockTransport: DeviceTransport {
        var sent: [[UInt8]] = []
        var responses: [[UInt8]]
        init(responses: [[UInt8]]) { self.responses = responses }
        func send(_ packet: [UInt8]) async throws -> [UInt8] {
            sent.append(packet)
            return responses.isEmpty ? [0x00, packet[0]] : responses.removeFirst()
        }
    }

    @Test("uploads a small binary payload as BEGIN, one CHUNK, then COMMIT")
    func fullUpload() async throws {
        let payload: [UInt8] = [0x06, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00]
        let transport = MockTransport(responses: [])
        try await KeymapUploader.upload(payload: payload, using: transport)

        #expect(transport.sent.count == 3)
        #expect(transport.sent[0][0] == 0x01) // BEGIN
        #expect(transport.sent[1][0] == 0x02) // CHUNK
        #expect(transport.sent[2][0] == 0x03) // COMMIT

        let expectedCrc = KeymapUploadProtocol.crc32(payload)
        let sentCrcBytes = Array(transport.sent[2][1...4])
        let sentCrc = UInt32(sentCrcBytes[0]) | (UInt32(sentCrcBytes[1]) << 8) |
                      (UInt32(sentCrcBytes[2]) << 16) | (UInt32(sentCrcBytes[3]) << 24)
        #expect(sentCrc == expectedCrc)
    }

    @Test("throws .nak when the device NAKs any packet")
    func nakPropagates() async {
        let transport = MockTransport(responses: [[0x01, 0x01]]) // NAK on BEGIN
        await #expect(throws: DeviceTransportError.nak) {
            try await KeymapUploader.upload(payload: [0x06, 0x01, 0x01, 0x01, 0x00, 0x00], using: transport)
        }
    }

    @Test("throws .payloadTooLarge for a binary payload exceeding the store's capacity")
    func payloadTooLarge() async {
        let payload = [UInt8](repeating: 0xAA, count: 4086)
        let transport = MockTransport(responses: [])
        await #expect(throws: DeviceTransportError.payloadTooLarge) {
            try await KeymapUploader.upload(payload: payload, using: transport)
        }
    }

    @Test("reports begin, one chunk per packet, then commit")
    @MainActor
    func progressSequence() async throws {
        // 60 bytes of payload -> 3 chunks at 28 bytes each.
        let payload = [UInt8](repeating: 0x41, count: 60)
        let transport = MockTransport(responses: [])
        var phases: [KeymapUploader.UploadPhase] = []

        try await KeymapUploader.upload(payload: payload, using: transport) { phases.append($0) }

        let chunkCount = transport.sent.filter { $0[0] == 0x02 }.count
        #expect(phases.first == .begin)
        #expect(phases.last == .commit)
        #expect(phases.count == chunkCount + 2)
        for (i, phase) in phases.dropFirst().dropLast().enumerated() {
            #expect(phase == .chunk(index: i, of: chunkCount))
        }
    }
}
