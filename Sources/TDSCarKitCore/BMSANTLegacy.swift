import Foundation

/// Fixed-length, big-endian ANT Bluetooth status frames. Field reference and captures:
/// https://github.com/syssi/esphome-ant-bms/tree/e073e50cf098070ca6f83ddb8a36d088d6361d91
struct LegacyANTStatus {
    static let request = Data([0xdb, 0xdb, 0, 0, 0, 0])
    private static let header: [UInt8] = [0xaa, 0x55, 0xaa, 0xff]
    private static let frameLength = 140

    private var buffer: [UInt8] = []
    var hasPartialFrame: Bool { !buffer.isEmpty }

    mutating func append(_ data: Data) -> [ANTBMSReading] {
        var readings: [ANTBMSReading] = []
        for byte in data {
            buffer.append(byte)
            while !buffer.isEmpty {
                let count = min(buffer.count, Self.header.count)
                if !buffer.starts(with: Self.header.prefix(count)) {
                    buffer.removeFirst()
                    continue
                }
                guard buffer.count == Self.frameLength else { break }
                if let reading = Self.decode(buffer) {
                    readings.append(reading)
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.removeFirst()
                }
            }
        }
        return readings
    }

    private static func decode(_ frame: [UInt8]) -> ANTBMSReading? {
        let data = BMSBytes(frame)
        let checksum = frame[4..<138].reduce(0) { $0 + Int($1) }
        guard checksum == data.be16(138) else { return nil }
        let cells = data.u8(123)
        let voltage = Double(data.be16(4)) / 10
        let charge = data.u8(74)
        guard (1...32).contains(cells), voltage > 0, voltage <= 650, charge <= 100 else { return nil }

        var values = BMSValues()
        values.voltage = voltage
        values.soc = charge
        values.current = Double(data.bi32(70)) / 10
        values.power = data.bi32(111)
        let capacity = data.be32(75), remaining = data.be32(79)
        if capacity != .max { values.capacity = Double(capacity) / 1_000_000 }
        if remaining != .max { values.remaining = Double(remaining) / 1_000_000 }
        values.cells = (0..<cells).map { slot in
            let millivolts = data.be16(6 + 2 * slot)
            return (500...6000).contains(millivolts) ? Double(millivolts) / 1000 : nil
        }
        values.temperatures = (0..<6).map { slot in
            let celsius = data.bi16(91 + 2 * slot)
            return celsius != -40 && (-50...200).contains(celsius) ? Double(celsius) : nil
        }
        return values.reading(.ant)
    }
}
