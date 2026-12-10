import Foundation
import Darwin
import CPrivateAPIs

final class CPUSampler {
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

    struct Sample {
        let total: Double
        let user: Double
        let system: Double
        let loadAvg1m: Double
        let perCore: [Double]
    }

    private static func readLoadAvg1m() -> Double {
        var avg: [Double] = [0]
        return getloadavg(&avg, 1) > 0 ? avg[0] : 0
    }

    func sample() -> Sample {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            mach_host_self(),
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
        var current: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []
        current.reserveCapacity(count)

        for i in 0..<count {
            let base = Int(CPU_STATE_MAX) * i
            let u = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_USER)]))
            let s = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_SYSTEM)]))
            let id = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_IDLE)]))
            let n = UInt64(bitPattern: Int64(info[base + Int(CPU_STATE_NICE)]))
            current.append((u, s, id, n))
        }

        guard prevTicks.count == count else {
            prevTicks = current
            return Sample(total: 0, user: 0, system: 0, loadAvg1m: load1m, perCore: Array(repeating: 0, count: count))
        }

        var totalUser: UInt64 = 0
        var totalSys: UInt64 = 0
        var totalAll: UInt64 = 0
        var perCore: [Double] = []
        perCore.reserveCapacity(count)

        for i in 0..<count {
            let du = current[i].user &- prevTicks[i].user
            let ds = current[i].system &- prevTicks[i].system
            let di = current[i].idle &- prevTicks[i].idle
            let dn = current[i].nice &- prevTicks[i].nice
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

        prevTicks = current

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

    /// Zero-fork native top-CPU process sampler using libproc (`TBReadProcessSnapshots`).
    static func fetchTopProcesses(limit: Int = 3) -> [(name: String, pct: Double)] {
        topProcLock.lock()
        var prevMap = prevProcCPUNs
        var prevT = prevProcSampleTime
        topProcLock.unlock()

        var now = CFAbsoluteTimeGetCurrent()
        // If first open (or stale > 10s), take a brief 180ms baseline delta on this background thread
        if prevMap.isEmpty || (now - prevT) > 10.0 {
            let base = TBReadProcessSnapshots()
            prevMap.removeAll(keepingCapacity: true)
            for row in base {
                if let pid = (row["pid"] as? NSNumber)?.int32Value,
                   let ns = (row["cpuNs"] as? NSNumber)?.uint64Value {
                    prevMap[pid] = ns
                }
            }
            prevT = now
            Thread.sleep(forTimeInterval: 0.18)
            now = CFAbsoluteTimeGetCurrent()
        }

        let dtNs = max(1_000_000.0, (now - prevT) * 1_000_000_000.0)
        let current = TBReadProcessSnapshots()
        var nextMap: [Int32: UInt64] = [:]
        nextMap.reserveCapacity(current.count)

        var scored: [(name: String, pct: Double)] = []
        for row in current {
            guard let pid = (row["pid"] as? NSNumber)?.int32Value,
                  let name = row["name"] as? String,
                  let ns = (row["cpuNs"] as? NSNumber)?.uint64Value else { continue }
            nextMap[pid] = ns
            if let oldNs = prevMap[pid], ns >= oldNs {
                let dNs = Double(ns - oldNs)
                let pct = (dNs / dtNs) * 100.0
                if pct >= 0.2 {
                    scored.append((name, pct))
                }
            }
        }

        topProcLock.lock()
        prevProcCPUNs = nextMap
        prevProcSampleTime = now
        topProcLock.unlock()

        scored.sort { $0.pct > $1.pct }
        return Array(scored.prefix(limit))
    }
}
