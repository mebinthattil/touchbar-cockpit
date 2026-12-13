import Foundation
import Darwin
import CPrivateAPIs

final class CPUSampler {
    private let hostPort: mach_port_t = mach_host_self()
    private var prevTicks: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []
    let eCoreCount: Int

    init() {
        var eCores: Int32 = 4
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel1.logicalcpu", &eCores, &size, nil, 0) == 0 && eCores > 0 {
            self.eCoreCount = Int(eCores)
        } else {
            self.eCoreCount = 4
        }
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
    }

    struct Sample {
        let total: Double
        let user: Double
        let system: Double
        let loadAvg1m: Double
        let perCore: [Double]
    }

    private static func readLoadAvg1m() -> Double {
        var avg: Double = 0
        return getloadavg(&avg, 1) > 0 ? avg : 0
    }

    func sample() -> Sample {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )

        let load1m = Self.readLoadAvg1m()

        guard kr == KERN_SUCCESS, let info = cpuInfo else {
            return Sample(total: 0, user: 0, system: 0, loadAvg1m: load1m, perCore: [])
        }

        defer {
            let byteSize = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteSize)
        }

        let count = Int(numCPUs)
        if prevTicks.count != count {
            prevTicks.removeAll(keepingCapacity: true)
            prevTicks.reserveCapacity(count)
            for i in 0..<count {
                let base = Int(CPU_STATE_MAX) * i
                let u = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_USER)]))
                let s = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_SYSTEM)]))
                let id = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_IDLE)]))
                let n = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_NICE)]))
                prevTicks.append((u, s, id, n))
            }
            return Sample(total: 0, user: 0, system: 0, loadAvg1m: load1m, perCore: Array(repeating: 0, count: count))
        }

        var totalUser: UInt64 = 0
        var totalSys: UInt64 = 0
        var totalAll: UInt64 = 0
        var perCore: [Double] = []
        perCore.reserveCapacity(count)

        for i in 0..<count {
            let base = Int(CPU_STATE_MAX) * i
            let u = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_USER)]))
            let s = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_SYSTEM)]))
            let id = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_IDLE)]))
            let n = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_NICE)]))

            let du = u &- prevTicks[i].user
            let ds = s &- prevTicks[i].system
            let di = id &- prevTicks[i].idle
            let dn = n &- prevTicks[i].nice
            prevTicks[i] = (u, s, id, n)

            let dTotal = du + ds + di + dn
            totalUser += du + dn
            totalSys += ds
            totalAll += dTotal

            if dTotal > 0 {
                let busy = Double(du + ds + dn) / Double(dTotal) * 100.0
                perCore.append(min(100.0, max(0.0, busy)))
            } else {
                perCore.append(0)
            }
        }

        guard totalAll > 0 else {
            return Sample(total: 0, user: 0, system: 0, loadAvg1m: load1m, perCore: perCore)
        }

        let userPct = Double(totalUser) / Double(totalAll) * 100.0
        let sysPct = Double(totalSys) / Double(totalAll) * 100.0
        let totPct = min(100.0, max(0.0, userPct + sysPct))
        return Sample(total: totPct, user: userPct, system: sysPct, loadAvg1m: load1m, perCore: perCore)
    }

    private static let topProcLock = NSLock()
    private static var prevProcCPUNs: [Int32: UInt64] = [:]
    private static var prevProcSampleTime: CFAbsoluteTime = 0

    /// Zero-fork, zero-ObjC-churn native top-CPU process sampler using libproc (`TBReadProcessSnapshotsRaw`).
    static func fetchTopProcesses(limit: Int = 3) -> [(name: String, pct: Double)] {
        topProcLock.lock()
        var prevMap = prevProcCPUNs
        var prevT = prevProcSampleTime
        topProcLock.unlock()

        let maxProcs: Int32 = 2048
        var buffer = [TBProcessSnapshot](repeating: TBProcessSnapshot(), count: Int(maxProcs))

        var now = CFAbsoluteTimeGetCurrent()
        // If first open (or stale > 10s), take a brief 180ms baseline delta on this background thread
        if prevMap.isEmpty || (now - prevT) > 10.0 {
            let count = Int(TBReadProcessSnapshotsRaw(&buffer, maxProcs))
            prevMap.removeAll(keepingCapacity: true)
            for i in 0..<count {
                prevMap[buffer[i].pid] = buffer[i].cpuNs
            }
            prevT = now
            Thread.sleep(forTimeInterval: 0.18)
            now = CFAbsoluteTimeGetCurrent()
        }

        let dtNs = max(1_000_000.0, (now - prevT) * 1_000_000_000.0)
        let count = Int(TBReadProcessSnapshotsRaw(&buffer, maxProcs))
        var nextMap: [Int32: UInt64] = [:]
        nextMap.reserveCapacity(count)

        // Track only top-K indices before converting C strings to Swift String!
        var topIdxPct: [(idx: Int, pct: Double)] = []
        topIdxPct.reserveCapacity(limit + 1)

        for i in 0..<count {
            let pid = buffer[i].pid
            let ns = buffer[i].cpuNs
            nextMap[pid] = ns
            if let oldNs = prevMap[pid], ns >= oldNs {
                let dNs = Double(ns - oldNs)
                let pct = (dNs / dtNs) * 100.0
                if pct >= 0.2 {
                    if topIdxPct.count < limit || pct > topIdxPct[topIdxPct.count - 1].pct {
                        topIdxPct.append((i, pct))
                        topIdxPct.sort { $0.pct > $1.pct }
                        if topIdxPct.count > limit {
                            topIdxPct.removeLast()
                        }
                    }
                }
            }
        }

        topProcLock.lock()
        prevProcCPUNs = nextMap
        prevProcSampleTime = now
        topProcLock.unlock()

        return topIdxPct.map { item in
            let name = withUnsafeBytes(of: buffer[item.idx].name) { raw -> String in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                return String(cString: ptr)
            }
            return (name, item.pct)
        }
    }
}
