import Foundation
import Metal
import Darwin

public struct Hardware: Sendable {
    public let chip: String
    public let architecture: String
    public let memoryGB: Int
    public let gpu: String?
    public let os: String

    public init(chip: String, architecture: String, memoryGB: Int, gpu: String?, os: String) {
        self.chip = chip
        self.architecture = architecture
        self.memoryGB = memoryGB
        self.gpu = gpu
        self.os = os
    }

    public static func detect() -> Hardware {
        var size = 0
        let key = "machdep.cpu.brand_string"
        var chip = "Unknown processor"
        if sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 {
            var bytes = [CChar](repeating: 0, count: size)
            if sysctlbyname(key, &bytes, &size, nil, 0) == 0 {
                chip = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        // hw.optional.arm64 also identifies Apple silicon under Rosetta.
        var arm: Int32 = 0
        size = MemoryLayout<Int32>.size
        let hasARM = sysctlbyname("hw.optional.arm64", &arm, &size, nil, 0) == 0 && arm == 1
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return Hardware(
            chip: chip,
            architecture: hasARM ? "arm64" : "x86_64",
            memoryGB: Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824),
            gpu: MTLCreateSystemDefaultDevice()?.name,
            os: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        )
    }
}
