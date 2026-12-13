import Foundation
import Darwin
import CPrivateAPIs

final class MemorySampler {
    private let hostPort: mach_port_t = mach_host_self()
    let totalBytes: Double = Double(ProcessInfo.processInfo.physicalMemory)
    private let totalGB: Double
    private let pageSize: Double = Double(vm_kernel_page_size)
    private var swapMIB: [Int32] = []

    init() {
        self.totalGB = totalBytes / 1_073_741_824.0
        var mib = [Int32](repeating: 0, count: 4)
        var len = mib.count
        if sysctlnametomib("vm.swapusage", &mib, &len) == 0 && len > 0 {
            self.swapMIB = Array(mib.prefix(len))
        }
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
    }

    struct Sample {
        let usedGB: Double
        let totalGB: Double
        let appGB: Double
        let wiredGB: Double
        let compressedGB: Double
        let cachedGB: Double
        let activeFrac: Double
        let wiredFrac: Double
        let compressedFrac: Double
        let swapUsedGB: Double
        let swapTotalGB: Double
    }

    func sample() -> Sample {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }

        var activeBytes = 0.0
        var wiredBytes = 0.0
        var compressedBytes = 0.0
        var cachedBytes = 0.0
        var usedBytes = 0.0

        if kr == KERN_SUCCESS {
            let internalPages = Double(vmStats.internal_page_count)
            let purgeablePages = Double(vmStats.purgeable_count)
            let externalPages = Double(vmStats.external_page_count)
            let wiredPages = Double(vmStats.wire_count)
            let compressedPages = Double(vmStats.compressor_page_count)

            // Activity Monitor formula: App Memory (internal - purgeable) + Wired + Compressed
            let appPages = max(0, internalPages - purgeablePages)
            activeBytes = appPages * pageSize
            wiredBytes = wiredPages * pageSize
            compressedBytes = compressedPages * pageSize
            cachedBytes = (externalPages + purgeablePages) * pageSize
            usedBytes = activeBytes + wiredBytes + compressedBytes
        }

        var swapUsage = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        var swapUsedGB = 0.0
        var swapTotalGB = 0.0
        let swapOK: Bool
        if !swapMIB.isEmpty {
            swapOK = swapMIB.withUnsafeMutableBufferPointer { buf in
                sysctl(buf.baseAddress, u_int(buf.count), &swapUsage, &swapSize, nil, 0) == 0
            }
        } else {
            swapOK = sysctlbyname("vm.swapusage", &swapUsage, &swapSize, nil, 0) == 0
        }
        if swapOK {
            swapUsedGB = Double(swapUsage.xsu_used) / 1_073_741_824.0
            swapTotalGB = Double(swapUsage.xsu_total) / 1_073_741_824.0
        }

        return Sample(
            usedGB: usedBytes / 1_073_741_824.0,
            totalGB: totalGB,
            appGB: activeBytes / 1_073_741_824.0,
            wiredGB: wiredBytes / 1_073_741_824.0,
            compressedGB: compressedBytes / 1_073_741_824.0,
            cachedGB: cachedBytes / 1_073_741_824.0,
            activeFrac: min(1.0, activeBytes / totalBytes),
            wiredFrac: min(1.0, wiredBytes / totalBytes),
            compressedFrac: min(1.0, compressedBytes / totalBytes),
            swapUsedGB: swapUsedGB,
            swapTotalGB: swapTotalGB
        )
    }

    /// Zero-fork, zero-ObjC-churn native top-RAM process sampler using libproc (`TBReadProcessSnapshotsRaw`).
    static func fetchTopRAMProcesses(limit: Int = 3) -> [(name: String, mb: Double)] {
        let maxProcs: Int32 = 2048
        var buffer = [TBProcessSnapshot](repeating: TBProcessSnapshot(), count: Int(maxProcs))
        let count = Int(TBReadProcessSnapshotsRaw(&buffer, maxProcs))

        var topIdxRSS: [(idx: Int, rss: UInt64)] = []
        topIdxRSS.reserveCapacity(limit + 1)
        for i in 0..<count {
            let rss = buffer[i].rssBytes
            guard rss > 0 else { continue }
            if topIdxRSS.count < limit || rss > topIdxRSS[topIdxRSS.count - 1].rss {
                topIdxRSS.append((i, rss))
                topIdxRSS.sort { $0.rss > $1.rss }
                if topIdxRSS.count > limit {
                    topIdxRSS.removeLast()
                }
            }
        }
        return topIdxRSS.map { item in
            let name = withUnsafeBytes(of: buffer[item.idx].name) { raw -> String in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                return String(cString: ptr)
            }
            return (name, Double(item.rss) / (1024.0 * 1024.0))
        }
    }
}
