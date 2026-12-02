import XCTest
@testable import TDSCarKitCore

// Recorded 20S ANT frame published by maibms; see its MIT notice.
final class ANTBMSProtocolTests: XCTestCase {
    private var recorded: Data {
        Data("""
        7E A1 11 00 00 A8 01 03 04 14 00 00 00 00 00 00 00 00 01 00 80 05 00 00 00 00 00 00 00 00 00 00 00 00
        AB 10 AF 10 AB 10 AB 10 AB 10 B0 10 AD 10 AF 10 AC 10 AB 10 AB 10 AB 10 AE 10 AB 10 AA 10 AB 10 AB 10 AB 10 AB 10
        AD 10 17 00 17 00 17 00 16 00 17 00 17 00
        58 21 01 00 64 00 64 00 01 01 00 00 40 3E BC 06 79 33 BC 06 A8 CE 46 00 08 00 00 00 FB EF 1D 02 00 00 00 00
        B0 10 06 00 AA 10 0F 00 06 00 AC 10 00 00 7C 00 78 00 A8 02 F1 FA EF 7D 42 00 61 1F 4B 00 9F 86 0B 00 03 8B 0F 00
        00 00 00 00 AD 13 00 00 00 00 58 29 01 00 1A 6A AA 55
        """.split(whereSeparator: { $0.isWhitespace }).map { UInt8($0, radix: 16)! })
    }

    private func response(_ payload: Data, address: UInt8 = 0xa1, function: UInt8 = 0x11, register: UInt8 = 0) -> Data {
        var bytes = Data([0x7e, address, function, register, 0, UInt8(payload.count)])
        bytes.append(payload)
        let crc = ANTBMSProtocol.crc16(bytes.dropFirst())
        bytes.append(contentsOf: [UInt8(truncatingIfNeeded: crc), UInt8(crc >> 8), 0xaa, 0x55])
        return bytes
    }

    func testQueryMatchesRecordedReadOnlyCommand() {
        XCTAssertEqual(ANTBMSProtocol.realtimeRequest, Data([0x7e, 0xa1, 1, 0, 0, 0xf5, 0x58, 0x62, 0xaa, 0x55]))
        XCTAssertEqual(ANTBMSProtocol.crc16(ANTBMSProtocol.realtimeRequest[1..<6]), 0x6258)
    }

    func testANTFallsBackToDocumentedStatusReadAndKeepsWorkingLength() throws {
        // First 14S capture in syssi/esphome-ant-bms, docs/pdus/model2021-req-7ea1010000be1855aa55.txt.
        let frame = Data("""
        7E A1 11 00 00 8E 05 01 04 0E 02 00 00 00 00 00 00 00 00 00 00 01 00 00 00 00 00 00 00 00 00 00 00 00
        11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10 11 10
        1C 00 1C 00 D8 FF 1C 00 1C 00 1C 00 7E 16 00 00 60 00 64 00 01 02 00 00 80 C3 C9 01 4F 55 B3 01
        08 53 00 00 00 00 00 00 6B 28 12 00 00 00 00 00 11 10 01 00 11 10 01 00 00 00 11 10 02 00 70 00
        03 00 AC 02 F1 FA 7D 2E 00 00 94 77 00 00 DE 07 00 00 77 76 00 00 35 E2 AA 55
        """.split(whereSeparator: { $0.isWhitespace }).map { UInt8($0, radix: 16)! })
        let session = BMSReadOnlyProtocol(family: .ant)
        let original = ANTBMSProtocol.realtimeRequest
        XCTAssertEqual(session.nextRequest(now: 0), original)
        XCTAssertEqual(session.nextRequest(now: 3), original)
        let alternate = try XCTUnwrap(session.nextRequest(now: 6))
        XCTAssertEqual(alternate, Data([0x7e, 0xa1, 1, 0, 0, 0xbe, 0x18, 0x55, 0xaa, 0x55]))
        XCTAssertTrue(session.permitsRequest(alternate))
        var invalid = alternate
        invalid[2] = 2
        XCTAssertFalse(session.permitsRequest(invalid))
        XCTAssertTrue(session.append(frame.prefix(18), now: 6.1).isEmpty)
        let reading = try XCTUnwrap(session.append(frame.dropFirst(18), now: 6.2).first)
        XCTAssertEqual(reading.cells, Array(repeating: 4.113, count: 14))
        XCTAssertEqual(reading.temperatures, [28, 28, nil, 28])
        XCTAssertTrue(reading.probeTemperatureRows.contains("T03  —"))
        XCTAssertTrue(reading.probeTemperatureRows.contains("T04  28.0 °C"))
        XCTAssertNil(session.nextRequest(now: 6.9))
        XCTAssertEqual(session.nextRequest(now: 7), alternate)
        XCTAssertEqual(session.nextRequest(now: 10), alternate)
        XCTAssertEqual(session.nextRequest(now: 13), LegacyANTStatus.request)
        XCTAssertEqual(session.nextRequest(now: 16), LegacyANTStatus.request)
        XCTAssertEqual(session.nextRequest(now: 19), original)
    }

    // First 16S response in esphome-ant-bms/docs/pdus/model2021-req-5a5a00000101.txt.
    private var legacyCapture: Data {
        Data("""
        aa 55 aa ff 02 7d 0f 8f 0f 8f 0f 8e 0f 8d 0f 8d 0f 8f 0f 90
        0f 90 0f 8e 0f 90 0f 8f 0f 8c 0f 8c 0f 8e 0f 8d 0f 8f 00 00
        00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        00 00 00 00 00 00 00 00 00 00 00 00 00 00 54 0d f2 8e 80 0b
        a4 f0 4e 00 04 34 e2 00 17 b7 66 00 17 00 19 00 15 00 16 ff
        d8 ff d8 01 01 00 00 00 00 00 ff 00 00 00 00 07 0f 90 10 0f
        8c 0f 8e 10 00 02 00 7f 00 7b 02 af 00 00 00 00 00 00 19 a4
        """.split(whereSeparator: { $0.isWhitespace }).map { UInt8($0, radix: 16)! })
    }

    func testLegacyStatusNegotiationAndMeasurements() throws {
        let session = BMSReadOnlyProtocol(family: .ant)
        for time in [0, 3, 6, 9] { _ = session.nextRequest(now: Double(time)) }
        XCTAssertEqual(session.nextRequest(now: 12), Data([0xdb, 0xdb, 0, 0, 0, 0]))
        let readings = legacyCapture.flatMap { session.append(Data([$0]), now: 12.2) }
        XCTAssertEqual(readings.count, 1)
        let reading = try XCTUnwrap(readings.first)
        XCTAssertEqual(reading.voltage, 63.7, accuracy: 0.001)
        XCTAssertEqual(reading.stateOfCharge, 84)
        XCTAssertEqual(reading.capacityAh, 234)
        XCTAssertEqual(reading.remainingAh, 195.358798, accuracy: 0.000001)
        XCTAssertEqual(reading.cells.count, 16)
        XCTAssertEqual(reading.cells[15], 3.983)
        XCTAssertEqual(reading.temperatures, [23, 25, 21, 22, nil, nil])
        XCTAssertFalse(reading.available.contains("protection"))
        XCTAssertEqual(session.nextRequest(now: 13.2), LegacyANTStatus.request)
        XCTAssertFalse(session.permitsRequest(Data([0xdb, 0xdb, 1, 0, 0, 1])))
    }

    func testLegacyRejectsBadChecksumAndInvalidSlotCountThenResynchronizes() {
        let frame = legacyCapture
        var damaged = frame
        damaged[70] ^= 1
        var invalidCount = frame
        invalidCount[123] = 33
        let checksum = invalidCount[4..<138].reduce(0) { $0 + Int($1) }
        invalidCount[138] = UInt8(checksum >> 8)
        invalidCount[139] = UInt8(truncatingIfNeeded: checksum)
        var parser = LegacyANTStatus()
        XCTAssertTrue(parser.append(Data([0xaa, 0xaa]) + damaged + invalidCount).isEmpty)
        for split in 0...frame.count {
            var stream = LegacyANTStatus()
            let readings = stream.append(frame.prefix(split)) + stream.append(frame.dropFirst(split) + frame)
            XCTAssertEqual(readings.count, 2, "split at \(split)")
        }
        XCTAssertEqual(parser.append(frame).count, 1)
    }

    func testLegacy32CellLayoutKeepsSlotsAndSignedValues() throws {
        var frame = legacyCapture
        frame[123] = 32
        frame.replaceSubrange(66..<70, with: [0xff, 0xff, 0x0f, 0xa0]) // C31 missing, C32 at 4 V
        frame.replaceSubrange(70..<74, with: [0xff, 0xff, 0xff, 0x85]) // -12.3 A
        frame.replaceSubrange(91..<95, with: [0xff, 0xfb, 0, 0])
        let checksum = frame[4..<138].reduce(0) { $0 + Int($1) }
        frame[138] = UInt8(checksum >> 8)
        frame[139] = UInt8(truncatingIfNeeded: checksum)
        var parser = LegacyANTStatus()
        let reading = try XCTUnwrap(parser.append(frame).first)
        XCTAssertEqual(reading.cells.count, 32)
        XCTAssertNil(reading.cells[30])
        XCTAssertEqual(reading.cells[31], 4)
        XCTAssertEqual(reading.current, -12.3, accuracy: 0.001)
        XCTAssertEqual(reading.temperatures.prefix(2), [-5, 0])
    }

    func testRecordedFrameMatchesUpstreamDeviceReadings() throws {
        var parser = ANTBMSProtocol()
        XCTAssertEqual(recorded.count, 178)
        let reading = try XCTUnwrap(parser.append(recorded).first)
        XCTAssertEqual(reading.voltage, 85.36, accuracy: 0.001)
        XCTAssertEqual(reading.current, 0.1, accuracy: 0.001)
        XCTAssertEqual(reading.power, 8)
        XCTAssertEqual(reading.stateOfCharge, 100)
        XCTAssertEqual(reading.stateOfHealth, 100)
        XCTAssertEqual(reading.capacityAh, 113, accuracy: 0.000001)
        XCTAssertEqual(reading.remainingAh, 112.997241, accuracy: 0.000001)
        XCTAssertEqual(reading.stateCode, 3)
        XCTAssertEqual(reading.cells.count, 20)
        let rows = reading.cellVoltageRows.components(separatedBy: "\n")
        XCTAssertEqual(rows.count, 10)
        XCTAssertTrue(rows.first?.hasPrefix("C01  4.267 V") == true)
        XCTAssertTrue(rows.last?.hasSuffix("C20  4.269 V") == true)
        XCTAssertEqual(try XCTUnwrap(reading.cellDelta), 0.006, accuracy: 0.000001)
        XCTAssertEqual(reading.temperatures, [23, 23, 23, 22])
        XCTAssertEqual(reading.mosTemperature, 23)
        XCTAssertEqual(reading.protectionBits, 0)
        XCTAssertEqual(reading.alarmBits, 1, "MOS/standby state bits must not become alarms")
    }

    func testEveryPossibleBLEFragmentBoundary() {
        for split in 0...recorded.count {
            var parser = ANTBMSProtocol()
            let readings = parser.append(recorded.prefix(split)) + parser.append(recorded.dropFirst(split))
            XCTAssertEqual(readings.count, 1, "split at \(split)")
        }
        var parser = ANTBMSProtocol()
        let readings = recorded.flatMap { parser.append(Data([$0])) }
        XCTAssertEqual(readings.count, 1)
    }

    func testSlowANTNotificationFinishesAcrossPollingTimeout() {
        let session = BMSReadOnlyProtocol(family: .ant)
        XCTAssertEqual(session.nextRequest(now: 0), ANTBMSProtocol.realtimeRequest)
        XCTAssertTrue(session.append(recorded.prefix(90), now: 2.9).isEmpty)
        XCTAssertNil(session.nextRequest(now: 3.1))
        XCTAssertEqual(session.append(recorded.dropFirst(90), now: 3.2).count, 1)
        XCTAssertEqual(session.nextRequest(now: 3.3), ANTBMSProtocol.realtimeRequest)
    }

    func test24SeriesLayoutKeepsProbeSlotsAfterLastCell() throws {
        // Extend the recorded 20S layout to exercise a 24S configuration.
        var payload = recorded.subdata(in: 6..<174)
        payload[3] = 24
        payload.insert(contentsOf: [0x68, 0x10, 0xff, 0xff, 0x65, 0x10, 0x67, 0x10], at: 28 + 2 * 20)
        let firstProbe = 28 + 2 * 24
        payload.replaceSubrange(firstProbe..<(firstProbe + 4), with: [0, 0, 0xd8, 0xff])
        let session = BMSReadOnlyProtocol(family: .ant)
        XCTAssertEqual(session.nextRequest(now: 0), ANTBMSProtocol.realtimeRequest)
        let reading = try XCTUnwrap(session.append(response(payload), now: 0.1).first)
        XCTAssertEqual(reading.cells.count, 24)
        XCTAssertTrue(reading.cellVoltageRows.contains("C22  —"))
        XCTAssertTrue(reading.cellVoltageRows.hasSuffix("C24  4.199 V"))
        XCTAssertEqual(reading.temperatures, [0, nil, 23, 22])
        XCTAssertTrue(reading.probeTemperatureRows.hasPrefix("T01  0.0 °C"))
        XCTAssertEqual(session.nextRequest(now: 1), ANTBMSProtocol.realtimeRequest)
    }

    func testCorruptCRCNoiseAndConcatenatedFramesResynchronize() {
        var damaged = recorded
        damaged[40] ^= 1
        var parser = ANTBMSProtocol()
        XCTAssertTrue(parser.append(damaged).isEmpty)
        let readings = parser.append(Data([0, 0x7e, 0xff, 0]) + recorded + recorded)
        XCTAssertEqual(readings.count, 2)
    }

    func testWrongFunctionAddressRegisterAndTruncatedLayoutAreRejected() {
        let payload = recorded.subdata(in: 6..<174)
        for frame in [response(payload, function: 0x12), response(payload, address: 0xb1), response(payload, register: 1)] {
            var parser = ANTBMSProtocol()
            XCTAssertTrue(parser.append(frame).isEmpty)
        }
        var parser = ANTBMSProtocol()
        XCTAssertEqual(parser.append(response(payload, address: 0xc1)).count, 1)
        var truncated = payload
        truncated[3] = 64
        XCTAssertNil(ANTBMSReading.decode(truncated))
        truncated = payload
        truncated[2] = 255
        XCTAssertNil(ANTBMSReading.decode(truncated))
        XCTAssertNil(ANTBMSReading.decode(payload.prefix(27)))
        XCTAssertNil(ANTBMSReading.decode(payload.prefix(100)))
    }

    func testSignedFieldsMissingSensorsAndCellFlags() throws {
        var payload = recorded.subdata(in: 6..<174)
        let core = 76
        payload[core + 6] = 0x85; payload[core + 7] = 0xff // -123 / 10 A
        payload.replaceSubrange((core + 28)..<(core + 32), with: [0xe6, 0xfb, 0xff, 0xff]) // -1050 W
        payload[68] = 0xd8; payload[69] = 0xff // missing probe (-40)
        payload[29] |= 0xe0 // high three cell flags
        payload[30] = 0xff; payload[31] = 0xff // absent cell
        let reading = try XCTUnwrap(ANTBMSReading.decode(payload))
        XCTAssertEqual(reading.current, -12.3, accuracy: 0.001)
        XCTAssertEqual(reading.power, -1050)
        XCTAssertNil(reading.temperatures[0])
        XCTAssertTrue(reading.cellVoltageRows.contains("C02  —"))
        XCTAssertEqual(reading.maximumTemperature, 23)
        XCTAssertEqual(try XCTUnwrap(reading.cells[0]), 4.267, accuracy: 0.000001)
        XCTAssertNil(reading.cells[1])
    }

    func testInvalidSOCAndShortLayoutDoNotPublishReadings() {
        var payload = recorded.subdata(in: 6..<174)
        payload[84] = 101
        var parser = ANTBMSProtocol()
        XCTAssertTrue(parser.append(response(payload)).isEmpty)
        parser = ANTBMSProtocol()
        XCTAssertTrue(parser.append(recorded.prefix(150)).isEmpty)
    }

    func testOperatingStateBitsDoNotBecomeBatteryAlarms() throws {
        var payload = recorded.subdata(in: 6..<174)
        let states = [17, 23, 24, 26, 35, 50, 52].reduce(UInt64(0)) { $0 | UInt64(1) << $1 }
        for index in 0..<8 { payload[12 + index] = UInt8(truncatingIfNeeded: states >> (index * 8)) }
        let reading = try XCTUnwrap(ANTBMSReading.decode(payload))
        XCTAssertEqual(reading.alarmBits, 0)
        XCTAssertFalse(reading.hasAlarm)
        payload[4] = 1
        XCTAssertTrue(try XCTUnwrap(ANTBMSReading.decode(payload)).hasAlarm)
    }

    func testSampleFreshnessUsesMonotonicAgeAndRejectsClockReversal() throws {
        var parser = ANTBMSProtocol()
        let sample = ANTBMSSample(reading: try XCTUnwrap(parser.append(recorded).first), uptime: 100)
        XCTAssertTrue(sample.isFresh(at: 105))
        XCTAssertFalse(sample.isFresh(at: 105.001))
        XCTAssertFalse(sample.isFresh(at: 99))
    }

    func testNoiseBufferIsBounded() {
        var parser = ANTBMSProtocol()
        XCTAssertTrue(parser.append(Data(repeating: 0x7e, count: 50_000)).isEmpty)
        XCTAssertLessThanOrEqual(parser.bufferedByteCount, ANTBMSProtocol.maximumBufferedBytes)
        XCTAssertEqual(parser.append(recorded).count, 1)
    }
}
