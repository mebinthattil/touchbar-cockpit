import Foundation
import Darwin
import SystemConfiguration

final class NetworkSampler {
    private var prevInBytes: UInt64 = 0
    private var prevOutBytes: UInt64 = 0
    private var sessionInBytes: UInt64 = 0
    private var sessionOutBytes: UInt64 = 0
    private var prevTime: CFAbsoluteTime = 0
    private var lastProxyPoll: CFAbsoluteTime = 0
    private var cachedProxyActive: Bool = false
    private var cachedIPv4Raw: UInt32 = 0
    private var cachedIPv4String: String = ""
    private let dynamicStore: SCDynamicStore? = SCDynamicStoreCreate(nil, "TouchBarCockpit.NetworkSampler" as CFString, nil, nil)

    struct Sample {
        let downBps: Double
        let upBps: Double
        let primaryInterface: String
        let localIPv4: String
        let sessionDownBytes: UInt64
        let sessionUpBytes: UInt64
        let tailscaleActive: Bool
        let vpnActive: Bool
        let proxyActive: Bool
    }

    func sample() -> Sample {
        var inBytes: UInt64 = 0
        var outBytes: UInt64 = 0
        var tailscale = false
        var vpn = false
        var primaryIf = ""
        var localIP = ""

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(ifaddrPtr) }

            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                let ifa = cur.pointee
                let flags = Int32(ifa.ifa_flags)
                let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0

                if isUp, let addr = ifa.ifa_addr, let rawName = ifa.ifa_name {
                    let family = Int32(addr.pointee.sa_family)
                    if family == AF_LINK || family == AF_INET {
                        // Fast zero-allocation C prefix check before ever constructing a Swift String!
                        let c0 = rawName[0]
                        let c1 = c0 != 0 ? rawName[1] : 0
                        let isEn = (c0 == 0x65 && c1 == 0x6E) // "en"
                        let isUtun = (c0 == 0x75 && c1 == 0x74 && rawName[2] == 0x75 && rawName[3] == 0x6E) // "utun"

                        if isEn && family == AF_LINK, let data = ifa.ifa_data {
                            let ifData = data.assumingMemoryBound(to: if_data.self).pointee
                            inBytes &+= UInt64(ifData.ifi_ibytes)
                            outBytes &+= UInt64(ifData.ifi_obytes)
                        } else if isEn && family == AF_INET {
                            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                            let rawIP = sin.sin_addr.s_addr
                            let ipHost = UInt32(bigEndian: rawIP)
                            let isLinkLocal = ((ipHost >> 16) == 0xA9FE) // 169.254.x.x
                            let isEn0 = (rawName[2] == 0x30 && rawName[3] == 0)
                            if !isLinkLocal && (primaryIf.isEmpty || isEn0) {
                                primaryIf = isEn0 ? "en0" : String(cString: rawName)
                                if rawIP == cachedIPv4Raw && !cachedIPv4String.isEmpty {
                                    localIP = cachedIPv4String
                                } else {
                                    var addrCopy = sin.sin_addr
                                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                                    if inet_ntop(AF_INET, &addrCopy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                                        let ipStr = String(cString: buf)
                                        cachedIPv4Raw = rawIP
                                        cachedIPv4String = ipStr
                                        localIP = ipStr
                                    }
                                }
                            }
                        } else if isUtun && family == AF_INET {
                            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
                            let octet1 = (ip >> 24) & 0xFF
                            let octet2 = (ip >> 16) & 0xFF
                            if octet1 == 100 && (octet2 >= 64 && octet2 <= 127) {
                                tailscale = true
                            } else if octet1 != 127 && octet1 != 169 {
                                vpn = true
                            }
                        }
                    }
                }

                ptr = ifa.ifa_next
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        var downBps = 0.0
        var upBps = 0.0

        if prevTime > 0 {
            let dt = now - prevTime
            if dt > 0.1 {
                if inBytes >= prevInBytes {
                    let deltaIn = inBytes - prevInBytes
                    downBps = Double(deltaIn) / dt
                    sessionInBytes &+= deltaIn
                }
                if outBytes >= prevOutBytes {
                    let deltaOut = outBytes - prevOutBytes
                    upBps = Double(deltaOut) / dt
                    sessionOutBytes &+= deltaOut
                }
            }
        }

        prevInBytes = inBytes
        prevOutBytes = outBytes
        prevTime = now

        if (now - lastProxyPoll) >= 5.0 || lastProxyPoll == 0 {
            cachedProxyActive = isSystemProxyEnabled()
            lastProxyPoll = now
        }

        return Sample(
            downBps: downBps,
            upBps: upBps,
            primaryInterface: primaryIf,
            localIPv4: localIP,
            sessionDownBytes: sessionInBytes,
            sessionUpBytes: sessionOutBytes,
            tailscaleActive: tailscale,
            vpnActive: vpn,
            proxyActive: cachedProxyActive
        )
    }

    private func isSystemProxyEnabled() -> Bool {
        guard let cfDict = SCDynamicStoreCopyProxies(dynamicStore) else {
            return false
        }
        let dict = cfDict as NSDictionary
        let http = (dict[kSCPropNetProxiesHTTPEnable as String] as? NSNumber)?.intValue == 1
        let https = (dict[kSCPropNetProxiesHTTPSEnable as String] as? NSNumber)?.intValue == 1
        let socks = (dict[kSCPropNetProxiesSOCKSEnable as String] as? NSNumber)?.intValue == 1
        return http || https || socks
    }
}
