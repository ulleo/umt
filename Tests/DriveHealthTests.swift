import Foundation
import IOKit

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

/// Synthetic identify and SMART pages only. No IOKit service is opened.
@main
struct DriveHealthTests {
    static func main() {
        ataIdentify()
        ataAttributes()
        nvme()
        deadline()
    }

    private static func checksummed(_ bytes: [UInt8]) -> [UInt8] {
        Array(bytes.prefix(511)) + [0 &- bytes.prefix(511).reduce(0, &+)]
    }

    private static func ataIdentify() {
        var bytes = [UInt8](repeating: 0, count: 512)
        // ATA words in host byte order, including an odd-length model and padding.
        bytes.replaceSubrange(46..<54, with: "1R02    ".utf8)
        bytes.replaceSubrange(54..<64, with: "EDOMD-00 1".utf8)
        bytes[434] = 0x20
        bytes[435] = 0x1c
        bytes[510] = 0xa5
        bytes = checksummed(bytes)
        var drive = DriveHealth()
        drive.applyATAIdentify(bytes)
        expect(drive == DriveHealth(model: "DEMO-D001", firmware: "R120", rpm: 7200),
               "ATA model, firmware and rotation rate must come from the physical device")
        bytes[434] = 1
        bytes[435] = 0
        var ssd = DriveHealth()
        ssd.applyATAIdentify(bytes)
        expect(ssd == DriveHealth(), "reject IDENTIFY with a failed optional checksum")
        ssd.applyATAIdentify(checksummed(bytes))
        expect(ssd.rpm == nil && ssd.model == drive.model, "a non-rotating ATA drive has no RPM")
        print("PASS: ATA device identity and rotating media")
    }

    private static func ataAttributes() {
        var data = [UInt8](repeating: 0, count: 512)
        data[0] = 1
        func attribute(_ index: Int, _ id: UInt8, _ raw: [UInt8]) {
            let start = 2 + 12 * index
            data[start] = id
            data[start + 3] = 99
            data.replaceSubrange((start + 5)..<(start + 5 + raw.count), with: raw)
        }
        attribute(0, 9, [0x34, 0x12, 1, 17, 20])
        attribute(2, 12, [0x12, 1])
        attribute(3, 194, [42, 0, 10, 0, 55])
        attribute(4, 190, [40])
        attribute(5, 5, [1, 1])
        attribute(6, 198, [0])
        attribute(7, 199, [3, 0, 1])
        attribute(8, 241, [42])
        attribute(9, 242, [84])
        attribute(29, 197, [2, 1])
        var drive = DriveHealth(status: .warning, rpm: 5400)
        drive.applyATAAttributes(checksummed(data))
        expect(drive == DriveHealth(status: .warning, temperature: 42, hours: 0x11234,
                                    powerCycles: 0x112, reallocatedSectors: 257, pendingSectors: 258,
                                    offlineUncorrectableSectors: 0, interfaceCRCErrors: 0x10003, rpm: 5400),
               "read raw ATA counters independently from status, without guessing units for 241 and 242")
        var unknown = DriveHealth()
        unknown.applyATAAttributes(checksummed(data))
        expect(unknown == DriveHealth(temperature: 42, hours: 0x11234, powerCycles: 0x112),
               "only identified rotating disks can supply mechanical ATA counters")
        var corrupted = checksummed(data)
        corrupted[10] ^= 1
        var partial = DriveHealth(status: .warning)
        partial.applyATAAttributes(corrupted)
        partial.applyATAAttributes(Array(data.prefix(100)))
        partial.applyATAIdentify([])
        expect(partial == DriveHealth(status: .warning), "corrupt data must preserve the separate device warning")
        attribute(3, 194, [255])
        attribute(5, 5, [1, 0, 2])
        attribute(6, 198, Array(repeating: 255, count: 6))
        attribute(7, 199, Array(repeating: 255, count: 6))
        attribute(29, 197, [0, 0])
        var cool = DriveHealth(rpm: 7200)
        cool.applyATAAttributes(checksummed(data))
        expect(cool.temperature == 40 && cool.pendingSectors == 0, "fallback to airflow and distinguish zero from unavailable")
        expect(cool.reallocatedSectors == nil && cool.offlineUncorrectableSectors == nil && cool.interfaceCRCErrors == nil,
               "omit packed or unavailable ATA counters")
        print("PASS: ATA SMART counters, temperatures, warnings and bad data")
    }

    private static func nvme() {
        var page = NVMeSMARTData()
        expect(DriveHealth.nvme(page) == DriveHealth(), "an empty NVMe log is not a healthy device")
        page.TEMPERATURE = 308
        page.POWER_CYCLES = (1024, 0)
        page.POWER_ON_HOURS = (20_000, 0)
        page.MEDIA_ERRORS = (7, 0)
        expect(DriveHealth.nvme(page) == DriveHealth(status: .normal, temperature: 35, hours: 20_000, powerCycles: 1024),
               "NVMe zero data units are unreported and media errors are not ATA pending sectors")
        page.DATA_UNITS_READ = (1, 0)
        page.DATA_UNITS_WRITTEN = (2_000_000, 0)
        let health = DriveHealth.nvme(page)
        expect(health.bytesRead == 512_000 && health.bytesWritten == 1_024_000_000_000,
               "each NVMe data unit represents a thousand 512-byte blocks")
        page.CRITICAL_WARNING = 4
        page.TEMPERATURE = 0
        page.POWER_CYCLES = (0, 1)
        page.POWER_ON_HOURS = (UInt64.max, 0)
        page.DATA_UNITS_READ = (UInt64(Int64.max / 512_000) + 1, 0)
        page.DATA_UNITS_WRITTEN = (1, 1)
        expect(DriveHealth.nvme(page) == DriveHealth(status: .warning), "overflow or missing metrics cannot mask a warning")
        print("PASS: NVMe SMART critical warnings, temperatures and large counters")
    }

    private static func deadline() {
        var calls = 0
        func command() -> IOReturn {
            calls += 1
            return kIOReturnSuccess
        }
        expect(DriveHealth.read(before: .distantFuture, command()) == kIOReturnSuccess && calls == 1,
               "a supported read should run once")
        expect(DriveHealth.read(before: .now(), command()) == kIOReturnTimeout && calls == 1,
               "no device command may start after the shared deadline")
        print("PASS: SMART commands honor a shared deadline")
    }
}
