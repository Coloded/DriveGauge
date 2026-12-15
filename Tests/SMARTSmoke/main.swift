import DriveSMART
import Foundation

// Synthetic records only. Never invoke diskutil or access a real device.
@main
struct SMARTSmoke {
    static func main() {
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition {
                failures += 1
                print("FAIL: \(message)")
            }
        }

        func nvme(_ status: String, _ details: [String: Any]) -> SMARTInfo {
            SMARTReader.parse(["SMARTStatus": status, "SMARTDeviceSpecificKeysMayVaryNotGuaranteed": details])
        }
        let clean = nvme("Verified", ["PERCENTAGE_USED": 4, "TEMPERATURE": 317, "MEDIA_ERRORS_0": 0])
        check(clean.health == .healthy && clean.remainingLife == 96 && clean.temperatureCelsius == 44, "valid NVMe")
        check(nvme("Verified", [:]).health == .limited, "generic status only")
        check(nvme("Not Verified", ["TEMPERATURE": 317]).health != .healthy, "negated status")
        check(nvme("Failing", ["PERCENTAGE_USED": 4]).health == .failing, "SMART status precedence")
        check(nvme("Verified", ["MEDIA_ERRORS_0": 1]).health != .healthy, "NVMe media errors")
        check(nvme("Verified", ["PERCENTAGE_USED": 93]).health != .healthy, "NVMe wear")
        check(nvme("Verified", ["TEMPERATURE": 345]).health != .healthy, "NVMe temperature")
        check(nvme("Verified", ["NUM_ERROR_INFO_LOG_ENTRIES_0": 1]).health != .healthy, "NVMe error log")
        check(nvme("Verified", ["POWER_ON_HOURS": 9]).health == .limited, "hours alone do not describe health")
        check(nvme("Verified", ["AVAILABLE_SPARE": 0]).health != .healthy, "NVMe spare exhausted")
        check(nvme("Verified", ["AVAILABLE_SPARE": 6, "AVAILABLE_SPARE_THRESHOLD": 10]).health == .warning, "spare threshold")
        check(nvme("Verified", ["CRITICAL_WARNING": 4, "TEMPERATURE": 310]).health == .warning, "NVMe critical warning")
        let invalid = nvme("Verified", ["TEMPERATURE": UInt64.max, "AVAILABLE_SPARE": -1, "PERCENTAGE_USED": true])
        check(invalid.health == .limited && invalid.temperatureCelsius == nil && invalid.percentageUsed == nil, "invalid numbers")

        func ata(_ attributes: [DGSMARTAttribute], checksum: Int32 = 1, status: Int32 = 0, model: String = "") -> SMARTInfo {
            var snapshot = DGSMARTSnapshot()
            snapshot.attributeCount = Int32(attributes.count)
            snapshot.checksumValid = checksum
            snapshot.thresholdExceeded = status
            snapshot.solidState = -1
            withUnsafeMutableBytes(of: &snapshot.model) { $0.copyBytes(from: model.utf8) }
            withUnsafeMutableBytes(of: &snapshot.attributes) { buffer in
                for (index, attr) in attributes.enumerated() {
                    buffer.storeBytes(of: attr, toByteOffset: index * MemoryLayout<DGSMARTAttribute>.stride, as: DGSMARTAttribute.self)
                }
            }
            return SMARTReader.parseATA(snapshot, deviceSource: "/dev/example")
        }
        let normal = DGSMARTAttribute(identifier: 194, current: 95, worst: 95, threshold: 1, rawValue: 36)
        let hot = DGSMARTAttribute(identifier: 194, current: 95, worst: 95, threshold: 1, rawValue: 76)
        let failed = DGSMARTAttribute(identifier: 5, current: 1, worst: 1, threshold: 2, rawValue: 5)
        check(ata([normal]).health == .healthy, "valid ATA")
        check(ata([]).health == .limited, "zero-filled SMART block")
        check(ata([normal], status: -1).health == .limited, "unavailable ATA status")
        check(ata([normal], status: 1).health == .failing, "ATA hardware failure")
        check(ata([hot]).health != .healthy, "ATA temperature")
        check(ata([failed]).health == .failing, "ATA threshold failure")
        let corrupt = ata([hot, failed], checksum: 0)
        check(corrupt.temperatureCelsius == nil && corrupt.mediaErrors == nil && corrupt.health == .warning, "corrupt ATA payload")
        check(ata([normal], checksum: 0, status: 1).health == .failing, "independent failure status")
        let ambiguous = DGSMARTAttribute(identifier: 202, current: 99, worst: 99, threshold: 1, rawValue: 1)
        check(ata([ambiguous]).percentageUsed == nil, "unknown model with attribute 202")
        check(ata([ambiguous], model: "CT1000MX500SSD1").percentageUsed == 1, "Crucial wear")
        let wear = DGSMARTAttribute(identifier: 177, current: 99, worst: 99, threshold: 1, rawValue: 1)
        let writes = DGSMARTAttribute(identifier: 241, current: 99, worst: 99, threshold: 1, rawValue: 32)
        let samsung = ata([wear, writes], model: "PSSD T5 EVO")
        check(samsung.percentageUsed == 1 && samsung.dataWrittenBytes == 16384, "Samsung T5 wear and bytes")
        guard failures == 0 else { exit(1) }
        print("SMART smoke: PASS")
    }
}
