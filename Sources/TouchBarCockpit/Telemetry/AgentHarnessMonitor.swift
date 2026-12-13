import AppKit
import Foundation
import CPrivateAPIs

enum AgentHarness: String, CaseIterable {
    case agy
    case claude
    case codex

    var displayName: String {
        switch self {
        case .agy: return "AGY"
        case .claude: return "CLAUDE"
        case .codex: return "CODEX"
        }
    }

    private static let agyAccent = NSColor(calibratedRed: 0.30, green: 0.72, blue: 1.00, alpha: 1.0)
    private static let claudeAccent = NSColor(calibratedRed: 0.90, green: 0.49, blue: 0.36, alpha: 1.0)
    private static let codexAccent = NSColor(calibratedRed: 0.48, green: 0.60, blue: 1.00, alpha: 1.0)

    var accentColor: NSColor {
        switch self {
        case .agy:    return Self.agyAccent
        case .claude: return Self.claudeAccent
        case .codex:  return Self.codexAccent
        }
    }

    static func fromNotificationName(_ raw: String) -> AgentHarness? {
        let lower = raw.lowercased()
        if lower.contains("agy") || lower.contains("antigravity") { return .agy }
        if lower.contains("claude") { return .claude }
        if lower.contains("codex") { return .codex }
        return nil
    }
}

enum AgentActivityState: String {
    case working
    case waiting
    case idle
}

struct AgentQuotaBar {
    let label: String
    let remainingPct: Int
    let resetText: String
}

struct AgentModelUsage {
    let model: String
    let tokens: Int
}

struct AgentSessionStats {
    var harness: AgentHarness
    var activityState: AgentActivityState = .idle
    var modelName: String = ""
    var planBadge: String = "LIVE"
    var contextUsedTokens: Int = 0
    var contextWindowSize: Int = 0
    var contextUsedPct: Int = 0
    var cacheHitPct: Int = 0
    var sessionInputTokens: Int = 0
    var sessionOutputTokens: Int = 0
    var sessionTurns: Int = 0
    var sessionCostUSD: Double? = nil
    var dayTotalTokens: Int = 0
    var quotas: [AgentQuotaBar] = []
    var topModels: [AgentModelUsage] = []
    var lastActivityTime: TimeInterval = 0
}

struct AgentHarnessState {
    /// Currently selected active harness (most recently used, or manually cycled in inspector)
    var activeHarness: AgentHarness? = nil
    /// All currently running harnesses sorted by most recent activity
    var runningHarnesses: [AgentHarness] = []
    /// Per-harness cached stats
    var statsByHarness: [AgentHarness: AgentSessionStats] = [:]

    var activeStats: AgentSessionStats? {
        guard let h = activeHarness else { return nil }
        return statsByHarness[h]
    }
}

/// Lightweight background monitor that detects active coding agent CLI sessions (agy, claude, codex),
/// selects the most recently active running harness, and reads local status caches & JSONL logs
/// (matching ghostty-customization's gw-status-hook & log schemas) with zero idle wakeups.
final class AgentHarnessMonitor {
    private let queue = DispatchQueue(label: "com.mebin.touchbarcockpit.agentmonitor", qos: .utility)
    private let homeDir = NSHomeDirectory()

    private var state = AgentHarnessState()
    private var lastProcessScan: CFAbsoluteTime = 0
    private var lastStatsRefresh: [AgentHarness: CFAbsoluteTime] = [:]
    private var lastCodexLiveFetch: CFAbsoluteTime = 0
    private var isFetchingCodexLimits: Bool = false
    private var cachedCodexLiveLimits: (plan: String, quotas: [AgentQuotaBar])? = nil
    private var cachedAgySettingsModel: (mtime: TimeInterval, model: String) = (0, "")
    private var cachedCodexConfigModel: (mtime: TimeInterval, model: String) = (0, "")
    private var hookActivityTimestamps: [AgentHarness: TimeInterval] = [:]
    private var waitingHarnesses: Set<AgentHarness> = []
    private var manualSelectedHarness: AgentHarness? = nil
    private var isScanning: Bool = false
    private let codexFetchQueue = DispatchQueue(label: "com.mebin.touchbarcockpit.codexlimits", qos: .utility)

    // Pre-encoded ASCII byte needles for zero-String-roundtrip JSONL scanning
    private static let needlePlannerResponse = Data("PLANNER_RESPONSE".utf8)
    private static let needleInputTokens = Data("input_tokens".utf8)
    private static let needleOutputTokensQuoted = Data("\"output_tokens\"".utf8)
    private static let needleTurnContext = Data("turn_context".utf8)
    private static let needleModelQuoted = Data("\"model\"".utf8)
    private static let needleTokenCount = Data("token_count".utf8)

    // Per-file parse caches keyed by path so unchanged JSONL logs cost 0 bytes & 0% CPU on subsequent polls
    private struct CachedDayUsage {
        let mtime: TimeInterval
        let size: UInt64
        let byModel: [String: Int]
        let total: Int
    }
    private struct CachedSessionParse {
        let mtime: TimeInterval
        let size: UInt64
        let modelName: String
        let lastCtx: Int
        let sessIn: Int
        let sessCache: Int
        let sessOut: Int
        let turns: Int
        let contextWindow: Int
        let planBadge: String
        let primaryUsed: Double?
        let primaryReset: Double?
        let secondaryUsed: Double?
        let secondaryReset: Double?
    }
    private var dayFileCache: [String: CachedDayUsage] = [:]
    private var dayFileCacheOrder: [String] = []
    private var sessionParseCache: [String: CachedSessionParse] = [:]
    private var sessionParseCacheOrder: [String] = []
    private let maxDayCacheEntries = 64
    private let maxSessionCacheEntries = 16

    /// Called on main thread whenever active harness or stats update
    var onUpdate: ((AgentHarnessState) -> Void)?

    func poll(forceStats: Bool = false, inspectorOpen: Bool = false) {
        queue.async { [weak self] in
            self?.performPoll(forceStats: forceStats, inspectorOpen: inspectorOpen)
        }
    }

    func markHookEvent(agentName: String, waiting: Bool) {
        guard let harness = AgentHarness.fromNotificationName(agentName) else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.hookActivityTimestamps[harness] = Date().timeIntervalSince1970
            if waiting {
                self.waitingHarnesses.insert(harness)
            } else {
                self.waitingHarnesses.remove(harness)
            }
            self.performPoll(forceStats: true, inspectorOpen: false)
        }
    }

    func clearWaiting() {
        queue.async { [weak self] in
            guard let self = self, !self.waitingHarnesses.isEmpty else { return }
            self.waitingHarnesses.removeAll()
            self.performPoll(forceStats: false, inspectorOpen: false)
        }
    }

    func cycleActiveHarness() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let list = self.state.runningHarnesses
            guard list.count > 1 else { return }
            let curIdx = self.state.activeHarness.flatMap { list.firstIndex(of: $0) } ?? 0
            let next = list[(curIdx + 1) % list.count]
            self.manualSelectedHarness = next
            self.state.activeHarness = next
            self.refreshStatsIfNeeded(for: next, force: true)
            let snap = self.state
            DispatchQueue.main.async { [weak self] in
                self?.onUpdate?(snap)
            }
        }
    }

    // MARK: - Core Poll Loop (runs on .utility background queue)
    private func performPoll(forceStats: Bool, inspectorOpen: Bool) {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let nowMono = CFAbsoluteTimeGetCurrent()
        let shouldScanProcs = forceStats || (nowMono - lastProcessScan) >= 4.0

        var runningSet: Set<AgentHarness>
        if shouldScanProcs {
            lastProcessScan = nowMono
            runningSet = detectRunningHarnesses()
        } else {
            runningSet = Set(state.runningHarnesses)
        }

        if runningSet.isEmpty {
            let hadActive = (state.activeHarness != nil)
            state.activeHarness = nil
            state.runningHarnesses = []
            manualSelectedHarness = nil
            if hadActive {
                let snap = state
                DispatchQueue.main.async { [weak self] in
                    self?.onUpdate?(snap)
                }
            }
            return
        }

        // Rank running harnesses by most recent activity timestamp (and reuse file lists for stats!)
        var activityByHarness: [AgentHarness: TimeInterval] = [:]
        var discoveredFiles: [AgentHarness: [TimedFile]] = [:]
        for h in runningSet {
            let (fileMtime, files) = latestActivityAndFiles(for: h)
            discoveredFiles[h] = files
            let hookTs = hookActivityTimestamps[h] ?? 0
            activityByHarness[h] = max(fileMtime, hookTs)
        }

        let sortedRunning = runningSet.sorted {
            (activityByHarness[$0] ?? 0) > (activityByHarness[$1] ?? 0)
        }
        state.runningHarnesses = sortedRunning

        // Honor manual switch only while inspector is open and that harness is still running
        let chosen: AgentHarness
        if inspectorOpen, let manual = manualSelectedHarness, runningSet.contains(manual) {
            chosen = manual
        } else {
            manualSelectedHarness = nil
            chosen = sortedRunning[0]
        }

        let harnessChanged = (state.activeHarness != chosen)
        let prevActivityState = state.statsByHarness[chosen]?.activityState
        state.activeHarness = chosen

        // Only run heavy JSONL/24h/quota stats collection when the Agent Inspector is actually open!
        // When closed, the home Touch Bar only needs `activeHarness` + lightweight `activityState` (from mtime).
        let needFullStats: Bool
        if inspectorOpen {
            let lastRef = lastStatsRefresh[chosen] ?? 0
            needFullStats = forceStats || harnessChanged || state.statsByHarness[chosen] == nil || (nowMono - lastRef) >= 4.0
        } else {
            needFullStats = false
        }

        var didChange = harnessChanged
        if needFullStats {
            refreshStatsIfNeeded(for: chosen, force: true, prelistedFiles: discoveredFiles[chosen])
            didChange = true
        } else {
            var existing = state.statsByHarness[chosen] ?? AgentSessionStats(harness: chosen)
            let freshTs = activityByHarness[chosen] ?? existing.lastActivityTime
            let nextAct = computeActivityState(harness: chosen, lastTs: freshTs, rawAgentState: nil)
            if existing.activityState != nextAct || prevActivityState == nil {
                didChange = true
            }
            existing.lastActivityTime = freshTs
            existing.activityState = nextAct
            state.statsByHarness[chosen] = existing
        }

        if didChange {
            let snap = state
            DispatchQueue.main.async { [weak self] in
                self?.onUpdate?(snap)
            }
        }
    }

    private func refreshStatsIfNeeded(for harness: AgentHarness, force: Bool, prelistedFiles: [TimedFile]? = nil) {
        let nowMono = CFAbsoluteTimeGetCurrent()
        if !force, let prev = lastStatsRefresh[harness], (nowMono - prev) < 3.0 {
            return
        }
        lastStatsRefresh[harness] = nowMono

        var stats: AgentSessionStats = autoreleasepool {
            switch harness {
            case .agy:    return collectAgyStats(prelisted: prelistedFiles)
            case .claude: return collectClaudeStats(prelisted: prelistedFiles)
            case .codex:  return collectCodexStats(prelisted: prelistedFiles)
            }
        }

        let hookTs = hookActivityTimestamps[harness] ?? 0
        stats.lastActivityTime = max(stats.lastActivityTime, hookTs)
        if waitingHarnesses.contains(harness) {
            stats.activityState = .waiting
        }
        state.statsByHarness[harness] = stats
    }

    // MARK: - Process Detection (zero-fork native libproc + KERN_PROCARGS2; ignores background daemons)
    private func detectRunningHarnesses() -> Set<AgentHarness> {
        var found: Set<AgentHarness> = []
        for args in TBListInteractiveTTYCommandLines() {
            if let h = matchHarnessArgs(args) {
                found.insert(h)
            }
        }
        return found
    }

    private func matchHarnessArgs(_ args: String) -> AgentHarness? {
        let lc = args.lowercased()
        // Ignore helper scripts, hooks, background daemons, and MCP/app servers
        if lc.contains("gw-panel") || lc.contains("gw-usage") || lc.contains("gw-status-hook")
            || lc.contains("notify-agent-ready") || lc.contains("codex-notify-wrapper")
            || lc.contains("touchbarcockpit")
            || lc.contains("app-server") || lc.contains("--managed-daemon") || lc.contains("pid-update-loop")
            || lc.contains("mcp-server") || lc.contains("mcp serve") || lc.contains("language_server")
            || lc.contains("cua_node") || lc.contains("computer-use") || lc.contains("browser-service") {
            return nil
        }

        let firstToken = lc.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let base = (firstToken as NSString).lastPathComponent

        if base == "agy" || base == "antigravity" || lc.contains("/antigravity/bin/agy") {
            return .agy
        }
        if base == "claude"
            || lc.contains("@anthropic-ai/claude-code")
            || lc.contains("/.local/share/claude/versions/")
            || lc.contains("/claude-code/") {
            return .claude
        }
        if base == "codex" || lc.contains("@openai/codex") || lc.contains("/codex-cli/") {
            return .codex
        }
        return nil
    }

    // MARK: - Activity Timestamps
    private func latestActivityAndFiles(for harness: AgentHarness) -> (mtime: TimeInterval, files: [TimedFile]) {
        var best: TimeInterval = 0
        switch harness {
        case .agy:
            best = max(best, fileModTime(path: "\(homeDir)/.cache/gw-panel/agy_status.json"))
            let files = listAgyTranscripts()
            if let newest = files.first {
                best = max(best, newest.mtime)
            }
            return (best, files)
        case .claude:
            best = max(best, fileModTime(path: "\(homeDir)/.cache/gw-panel/claude_status.json"))
            let files = listClaudeProjectLogs()
            if let newest = files.first {
                best = max(best, newest.mtime)
            }
            return (best, files)
        case .codex:
            let files = listCodexRollouts()
            if let newest = files.first {
                best = max(best, newest.mtime)
            }
            return (best, files)
        }
    }

    private func computeActivityState(harness: AgentHarness, lastTs: TimeInterval, rawAgentState: String?) -> AgentActivityState {
        if waitingHarnesses.contains(harness) { return .waiting }
        let age = Date().timeIntervalSince1970 - lastTs
        if let raw = rawAgentState?.lowercased() {
            if (raw == "working" || raw == "running" || raw == "thinking") && age < 45 {
                return .working
            }
            if (raw == "waiting" || raw == "input_required") && age < 120 {
                return .waiting
            }
        }
        return age < 18 ? .working : .idle
    }

    // MARK: - AGY (Antigravity) Collector
    private func collectAgyStats(prelisted: [TimedFile]? = nil) -> AgentSessionStats {
        var s = AgentSessionStats(harness: .agy)
        let base = "\(homeDir)/.gemini/antigravity-cli"
        let statusPath = "\(homeDir)/.cache/gw-panel/agy_status.json"
        let statusDict = readJSONObject(at: statusPath)
        let statusMtime = fileModTime(path: statusPath)

        // Baseline model from settings.json (cached by mtime -> 0 reads when unchanged)
        let settingsPath = "\(base)/settings.json"
        let settingsMtime = fileModTime(path: settingsPath)
        if settingsMtime > 0 {
            if settingsMtime != cachedAgySettingsModel.mtime {
                var found = ""
                if let cfg = readJSONObject(at: settingsPath), let m = cfg["model"] as? String {
                    found = m
                }
                cachedAgySettingsModel = (settingsMtime, found)
            }
            if !cachedAgySettingsModel.model.isEmpty {
                s.modelName = cachedAgySettingsModel.model
            }
        }

        var rawAgentState: String? = nil
        if let st = statusDict {
            if let pt = (st["plan_tier"] as? String) ?? (st["plan"] as? String), !pt.isEmpty {
                s.planBadge = String(pt.replacingOccurrences(of: "Google ", with: "").trimmingCharacters(in: .whitespaces).uppercased().prefix(8))
            }
            if let md = st["model"] as? [String: Any],
               let name = (md["display_name"] as? String) ?? (md["id"] as? String), !name.isEmpty {
                s.modelName = name
            }
            rawAgentState = st["agent_state"] as? String
            s.quotas = extractAgyQuotas(from: st)

            if let cw = st["context_window"] as? [String: Any] {
                if let win = intVal(cw["context_window_size"]), win > 0 {
                    s.contextWindowSize = win
                }
                if let usedPct = doubleVal(cw["used_percentage"]) {
                    s.contextUsedPct = min(100, max(0, Int(round(usedPct))))
                }
                if let cur = cw["current_usage"] as? [String: Any] {
                    let inp = intVal(cur["input_tokens"]) ?? 0
                    let cr = intVal(cur["cache_read_input_tokens"]) ?? 0
                    let cc = intVal(cur["cache_creation_input_tokens"]) ?? 0
                    if inp + cr + cc > 0 {
                        s.contextUsedTokens = inp + cr + cc
                        s.cacheHitPct = Int(round(Double(cr) * 100.0 / Double(inp + cr + cc)))
                    }
                }
                if let totIn = intVal(cw["total_input_tokens"]), totIn > 0 {
                    s.sessionInputTokens = totIn
                }
                if let totOut = intVal(cw["total_output_tokens"]), totOut > 0 {
                    s.sessionOutputTokens = totOut
                }
            }
        }

        // Parse latest transcript + 24h per-model usage (single-pass on active file, raw Data scan)
        let transcripts = prelisted ?? listAgyTranscripts()
        let nowEpoch = Date().timeIntervalSince1970
        let cutoff24h = nowEpoch - 86400
        var latestMtime = statusMtime

        if let latest = transcripts.first {
            latestMtime = max(latestMtime, latest.mtime)
            let parsed: CachedSessionParse
            if let hit = sessionParseCache[latest.path], hit.mtime == latest.mtime, hit.size == latest.size {
                parsed = hit
            } else {
                var lastCtx = 0
                var sessIn = 0
                var sessCache = 0
                var sessOut = 0
                var turns = 0
                var foundModel = ""
                var fileModels: [String: Int] = [:]
                var fileTot = 0
                if let rawData = readTailData(at: latest.path, maxBytes: 1_500_000) {
                    forEachJSONLLine(in: rawData) { lineData in
                        guard lineData.range(of: Self.needlePlannerResponse) != nil,
                              lineData.range(of: Self.needleInputTokens) != nil,
                              let j = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                              (j["type"] as? String) == "PLANNER_RESPONSE" else { return }
                        if let m = j["model"] as? String, !m.isEmpty, foundModel.isEmpty {
                            foundModel = m
                        }
                        let inp = intVal(j["input_tokens"]) ?? 0
                        let cache = intVal(j["cache_read_tokens"]) ?? 0
                        let out = intVal(j["output_tokens"]) ?? 0
                        let tot = inp + cache + out
                        if tot > 0 {
                            lastCtx = inp + cache
                            sessIn += inp
                            sessCache += cache
                            sessOut += out
                            turns += 1
                            let within24h: Bool = {
                                if let ts = j["created_at"] as? String, let epoch = parseISOEpoch(ts) {
                                    return epoch >= cutoff24h
                                }
                                return true
                            }()
                            if within24h {
                                let m = (j["model"] as? String) ?? (s.modelName.isEmpty ? "Gemini" : s.modelName)
                                fileModels[m, default: 0] += tot
                                fileTot += tot
                            }
                        }
                    }
                }
                parsed = CachedSessionParse(
                    mtime: latest.mtime, size: latest.size, modelName: foundModel,
                    lastCtx: lastCtx, sessIn: sessIn, sessCache: sessCache, sessOut: sessOut,
                    turns: turns, contextWindow: 0, planBadge: "",
                    primaryUsed: nil, primaryReset: nil, secondaryUsed: nil, secondaryReset: nil
                )
                cacheSessionParse(path: latest.path, value: parsed)
                // Seed 24h cache from the exact same pass so we don't re-read this active file below!
                if latest.mtime >= cutoff24h {
                    cacheDayUsage(path: latest.path, value: CachedDayUsage(mtime: latest.mtime, size: latest.size, byModel: fileModels, total: fileTot))
                }
            }
            if s.modelName.isEmpty && !parsed.modelName.isEmpty { s.modelName = parsed.modelName }
            if s.contextUsedTokens == 0 { s.contextUsedTokens = parsed.lastCtx }
            if parsed.sessIn + parsed.sessCache > 0 {
                s.sessionInputTokens = parsed.sessIn + parsed.sessCache
                s.sessionOutputTokens = parsed.sessOut
                s.cacheHitPct = Int(round(Double(parsed.sessCache) * 100.0 / Double(parsed.sessIn + parsed.sessCache)))
            }
            s.sessionTurns = parsed.turns
        }

        // 24h model breakdown across recent conversations (cached by mtime+size -> 0 reads for unchanged files!)
        var byModel: [String: Int] = [:]
        var dayTotal = 0
        for item in transcripts.prefix(16) {
            if item.mtime < cutoff24h { break }
            let cached: CachedDayUsage
            if let hit = dayFileCache[item.path], hit.mtime == item.mtime, hit.size == item.size {
                cached = hit
            } else {
                var fileModels: [String: Int] = [:]
                var fileTot = 0
                autoreleasepool {
                    if let rawData = readTailData(at: item.path, maxBytes: 750_000) {
                        forEachJSONLLine(in: rawData) { lineData in
                            guard lineData.range(of: Self.needlePlannerResponse) != nil,
                                  lineData.range(of: Self.needleInputTokens) != nil,
                                  let j = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                                  (j["type"] as? String) == "PLANNER_RESPONSE" else { return }
                            if let ts = j["created_at"] as? String, let epoch = parseISOEpoch(ts), epoch < cutoff24h {
                                return
                            }
                            let tot = (intVal(j["input_tokens"]) ?? 0) + (intVal(j["cache_read_tokens"]) ?? 0) + (intVal(j["output_tokens"]) ?? 0)
                            if tot > 0 {
                                let m = (j["model"] as? String) ?? (s.modelName.isEmpty ? "Gemini" : s.modelName)
                                fileModels[m, default: 0] += tot
                                fileTot += tot
                            }
                        }
                    }
                }
                cached = CachedDayUsage(mtime: item.mtime, size: item.size, byModel: fileModels, total: fileTot)
                cacheDayUsage(path: item.path, value: cached)
            }
            for (m, tok) in cached.byModel { byModel[m, default: 0] += tok }
            dayTotal += cached.total
        }

        if s.modelName.isEmpty { s.modelName = "Antigravity" }
        if s.contextWindowSize == 0 { s.contextWindowSize = inferContextWindow(model: s.modelName) }
        if s.contextUsedPct == 0 && s.contextUsedTokens > 0 && s.contextWindowSize > 0 {
            s.contextUsedPct = min(100, Int(round(Double(s.contextUsedTokens) * 100.0 / Double(s.contextWindowSize))))
        }
        s.dayTotalTokens = dayTotal
        s.topModels = byModel.sorted { $0.value > $1.value }.prefix(3).map { AgentModelUsage(model: Self.shortModelName($0.key), tokens: $0.value) }
        s.lastActivityTime = latestMtime
        s.activityState = computeActivityState(harness: .agy, lastTs: latestMtime, rawAgentState: rawAgentState)
        return s
    }

    private func extractAgyQuotas(from status: [String: Any]) -> [AgentQuotaBar] {
        guard let q = status["quota"] as? [String: Any] else { return [] }
        let ordered: [(String, String)] = [
            ("gemini-5h", "Gem5"),
            ("gemini-weekly", "GemW"),
            ("3p-5h", "3p5h"),
            ("3p-weekly", "3pWk"),
            ("gemini-argon-wtu-weekly", "ArgW")
        ]
        var bars: [AgentQuotaBar] = []
        for (key, lbl) in ordered {
            guard let obj = q[key] as? [String: Any], (obj["disabled"] as? Bool) != true,
                  let pctRaw = normPct(obj["remaining_fraction"]) else { continue }
            var pct = pctRaw
            var rst = ""
            if let iso = obj["reset_time"] as? String, !iso.isEmpty, !iso.hasPrefix("1970-") {
                rst = formatResetISO(iso)
            } else if let sec = doubleVal(obj["reset_in_seconds"]), sec > 0 {
                rst = formatDuration(sec)
            }
            if rst == "now" { pct = 100; rst = "" }
            bars.append(AgentQuotaBar(label: lbl, remainingPct: pct, resetText: rst))
        }
        // Prefer pools that actually have remaining < 100% or non-empty reset first so active pools show up!
        let activeFirst = bars.filter { $0.remainingPct < 100 || !$0.resetText.isEmpty }
        return activeFirst.isEmpty ? Array(bars.prefix(3)) : Array(activeFirst.prefix(3))
    }

    // MARK: - Claude Code Collector
    private func collectClaudeStats(prelisted: [TimedFile]? = nil) -> AgentSessionStats {
        var s = AgentSessionStats(harness: .claude)
        let statusPath = "\(homeDir)/.cache/gw-panel/claude_status.json"
        let statusDict = readJSONObject(at: statusPath)
        var latestMtime = fileModTime(path: statusPath)

        let logs = prelisted ?? listClaudeProjectLogs()
        let cutoff24h = Date().timeIntervalSince1970 - 86400

        var lastCtx = 0
        var sessIn = 0
        var sessCache = 0
        var sessOut = 0
        var turns = 0

        for item in logs.prefix(6) {
            latestMtime = max(latestMtime, item.mtime)
            if let hit = sessionParseCache[item.path], hit.mtime == item.mtime, hit.size == item.size {
                if hit.turns > 0 {
                    if !hit.modelName.isEmpty { s.modelName = hit.modelName }
                    lastCtx = hit.lastCtx
                    sessIn = hit.sessIn
                    sessCache = hit.sessCache
                    sessOut = hit.sessOut
                    turns = hit.turns
                    break
                }
                continue
            }
            guard let rawData = readTailData(at: item.path, maxBytes: 1_500_000) else { continue }
            var found = false
            var fModel = ""
            var fCtx = 0, fIn = 0, fCache = 0, fOut = 0, fTurns = 0
            var fileModels: [String: Int] = [:]
            var fileTot = 0
            forEachJSONLLine(in: rawData) { lineData in
                guard lineData.range(of: Self.needleOutputTokensQuoted) != nil,
                      let j = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let msg = j["message"] as? [String: Any],
                      let u = msg["usage"] as? [String: Any] else { return }
                found = true
                if let m = msg["model"] as? String, !m.isEmpty {
                    fModel = m
                }
                let inp = intVal(u["input_tokens"]) ?? 0
                let cc = intVal(u["cache_creation_input_tokens"]) ?? 0
                let cr = intVal(u["cache_read_input_tokens"]) ?? 0
                let out = intVal(u["output_tokens"]) ?? 0
                fCtx = inp + cc + cr
                fIn += inp + cc
                fCache += cr
                fOut += out
                fTurns += 1
                let tot = inp + cc + cr + out
                if tot > 0 {
                    let m = (msg["model"] as? String) ?? (fModel.isEmpty ? "claude" : fModel)
                    fileModels[m, default: 0] += tot
                    fileTot += tot
                }
            }
            cacheSessionParse(path: item.path, value: CachedSessionParse(
                mtime: item.mtime, size: item.size, modelName: fModel,
                lastCtx: fCtx, sessIn: fIn, sessCache: fCache, sessOut: fOut,
                turns: fTurns, contextWindow: 0, planBadge: "",
                primaryUsed: nil, primaryReset: nil, secondaryUsed: nil, secondaryReset: nil
            ))
            if item.mtime >= cutoff24h {
                cacheDayUsage(path: item.path, value: CachedDayUsage(mtime: item.mtime, size: item.size, byModel: fileModels, total: fileTot))
            }
            if found {
                if !fModel.isEmpty { s.modelName = fModel }
                lastCtx = fCtx; sessIn = fIn; sessCache = fCache; sessOut = fOut; turns = fTurns
                break
            }
        }

        // Overlay live statusLine hook fields (rate limits, exact model, context window, cost)
        if let st = statusDict {
            if let md = st["model"] as? [String: Any],
               let name = (md["display_name"] as? String) ?? (md["id"] as? String), !name.isEmpty {
                s.modelName = name
            }
            if let cw = st["context_window"] as? [String: Any] {
                if let win = intVal(cw["context_window_size"]), win > 0 { s.contextWindowSize = win }
                if let used = doubleVal(cw["used_percentage"]) {
                    s.contextUsedPct = min(100, max(0, Int(round(used))))
                }
            }
            if let costDict = st["cost"] as? [String: Any], let c = doubleVal(costDict["total_cost_usd"]), c > 0 {
                s.sessionCostUSD = c
            }
            if let rl = st["rate_limits"] as? [String: Any] {
                if let fh = rl["five_hour"] as? [String: Any], let used = doubleVal(fh["used_percentage"]) {
                    var rem = max(0, 100 - Int(round(used)))
                    var rst = formatResetEpoch(doubleVal(fh["resets_at"]))
                    if rst == "now" { rem = 100; rst = "" }
                    s.quotas.append(AgentQuotaBar(label: "5h", remainingPct: rem, resetText: rst))
                }
                if let sd = rl["seven_day"] as? [String: Any], let used = doubleVal(sd["used_percentage"]) {
                    var rem = max(0, 100 - Int(round(used)))
                    var rst = formatResetEpoch(doubleVal(sd["resets_at"]))
                    if rst == "now" { rem = 100; rst = "" }
                    s.quotas.append(AgentQuotaBar(label: "7d", remainingPct: rem, resetText: rst))
                }
            }
        }

        // 24h model breakdown (cached by mtime+size -> 0 reads for unchanged logs!)
        var byModel: [String: Int] = [:]
        var dayTotal = 0
        for item in logs.prefix(14) {
            if item.mtime < cutoff24h { break }
            let cached: CachedDayUsage
            if let hit = dayFileCache[item.path], hit.mtime == item.mtime, hit.size == item.size {
                cached = hit
            } else {
                var fileModels: [String: Int] = [:]
                var fileTot = 0
                autoreleasepool {
                    if let rawData = readTailData(at: item.path, maxBytes: 750_000) {
                        forEachJSONLLine(in: rawData) { lineData in
                            guard lineData.range(of: Self.needleOutputTokensQuoted) != nil,
                                  let j = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                                  let msg = j["message"] as? [String: Any],
                                  let u = msg["usage"] as? [String: Any] else { return }
                            let tot = (intVal(u["input_tokens"]) ?? 0) + (intVal(u["cache_creation_input_tokens"]) ?? 0) + (intVal(u["cache_read_input_tokens"]) ?? 0) + (intVal(u["output_tokens"]) ?? 0)
                            if tot > 0 {
                                let m = (msg["model"] as? String) ?? (s.modelName.isEmpty ? "claude" : s.modelName)
                                fileModels[m, default: 0] += tot
                                fileTot += tot
                            }
                        }
                    }
                }
                cached = CachedDayUsage(mtime: item.mtime, size: item.size, byModel: fileModels, total: fileTot)
                cacheDayUsage(path: item.path, value: cached)
            }
            for (m, tok) in cached.byModel { byModel[m, default: 0] += tok }
            dayTotal += cached.total
        }

        if byModel.isEmpty, let sc = readJSONObject(at: "\(homeDir)/.claude/stats-cache.json"),
           let mu = sc["modelUsage"] as? [String: [String: Any]] {
            for (m, u) in mu {
                let tot = (intVal(u["inputTokens"]) ?? 0) + (intVal(u["outputTokens"]) ?? 0) + (intVal(u["cacheReadInputTokens"]) ?? 0) + (intVal(u["cacheCreationInputTokens"]) ?? 0)
                if tot > 0 { byModel[m] = tot }
            }
        }

        if s.modelName.isEmpty { s.modelName = "Claude Code" }
        if s.contextWindowSize == 0 { s.contextWindowSize = inferContextWindow(model: s.modelName) }
        s.contextUsedTokens = lastCtx
        if s.contextUsedPct == 0 && lastCtx > 0 && s.contextWindowSize > 0 {
            s.contextUsedPct = min(100, Int(round(Double(lastCtx) * 100.0 / Double(s.contextWindowSize))))
        }
        let totIn = sessIn + sessCache
        s.sessionInputTokens = totIn
        s.sessionOutputTokens = sessOut
        s.sessionTurns = turns
        s.cacheHitPct = totIn > 0 ? Int(round(Double(sessCache) * 100.0 / Double(totIn))) : 0
        s.dayTotalTokens = dayTotal
        s.topModels = byModel.sorted { $0.value > $1.value }.prefix(3).map { AgentModelUsage(model: Self.shortModelName($0.key), tokens: $0.value) }
        s.lastActivityTime = latestMtime
        s.activityState = computeActivityState(harness: .claude, lastTs: latestMtime, rawAgentState: nil)
        return s
    }

    // MARK: - Codex Collector
    private func collectCodexStats(prelisted: [TimedFile]? = nil) -> AgentSessionStats {
        var s = AgentSessionStats(harness: .codex)
        s.contextWindowSize = 258_400

        // Default model from ~/.codex/config.toml (cached by mtime -> 0 reads when unchanged)
        let codexCfgPath = "\(homeDir)/.codex/config.toml"
        let codexCfgMtime = fileModTime(path: codexCfgPath)
        if codexCfgMtime > 0 {
            if codexCfgMtime != cachedCodexConfigModel.mtime {
                var found = ""
                if let cfgText = try? String(contentsOfFile: codexCfgPath, encoding: .utf8) {
                    for line in cfgText.split(separator: "\n") {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.hasPrefix("model =") {
                            let val = trimmed.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
                            found = val.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                            break
                        }
                    }
                }
                cachedCodexConfigModel = (codexCfgMtime, found)
            }
            if !cachedCodexConfigModel.model.isEmpty {
                s.modelName = cachedCodexConfigModel.model
            }
        }

        let rollouts = prelisted ?? listCodexRollouts()
        var latestMtime: TimeInterval = 0
        var primaryUsed: Double? = nil
        var primaryReset: Double? = nil
        var secondaryUsed: Double? = nil
        var secondaryReset: Double? = nil
        var inTok = 0
        var cachedTok = 0
        var outTok = 0
        var lastCtx = 0
        var turns = 0

        if let latest = rollouts.first {
            latestMtime = latest.mtime
            if let hit = sessionParseCache[latest.path], hit.mtime == latest.mtime, hit.size == latest.size {
                if !hit.modelName.isEmpty { s.modelName = hit.modelName }
                if hit.contextWindow > 0 { s.contextWindowSize = hit.contextWindow }
                if !hit.planBadge.isEmpty { s.planBadge = hit.planBadge }
                inTok = hit.sessIn; cachedTok = hit.sessCache; outTok = hit.sessOut
                lastCtx = hit.lastCtx; turns = hit.turns
                primaryUsed = hit.primaryUsed; primaryReset = hit.primaryReset
                secondaryUsed = hit.secondaryUsed; secondaryReset = hit.secondaryReset
            } else if let rawData = readTailData(at: latest.path, maxBytes: 1_500_000) {
                var fModel = ""
                var fWin = 0
                var fPlan = ""
                forEachJSONLLine(in: rawData) { lineData in
                    if lineData.range(of: Self.needleTurnContext) != nil,
                       lineData.range(of: Self.needleModelQuoted) != nil,
                       let j = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                       let p = j["payload"] as? [String: Any],
                       let m = p["model"] as? String, !m.isEmpty {
                        fModel = m
                    } else if lineData.range(of: Self.needleTokenCount) != nil,
                              let j = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                              let p = j["payload"] as? [String: Any] {
                        turns += 1
                        if let info = p["info"] as? [String: Any] {
                            if let win = intVal(info["model_context_window"]), win > 0 { fWin = win }
                            if let tot = info["total_token_usage"] as? [String: Any] {
                                inTok = intVal(tot["input_tokens"]) ?? inTok
                                cachedTok = intVal(tot["cached_input_tokens"]) ?? cachedTok
                                outTok = intVal(tot["output_tokens"]) ?? outTok
                            }
                            if let last = info["last_token_usage"] as? [String: Any] {
                                lastCtx = intVal(last["input_tokens"]) ?? intVal(last["total_tokens"]) ?? lastCtx
                            }
                        }
                        if let rl = p["rate_limits"] as? [String: Any] {
                            if let pt = rl["plan_type"] as? String, !pt.isEmpty { fPlan = pt.uppercased() }
                            if let pr = rl["primary"] as? [String: Any] {
                                primaryUsed = doubleVal(pr["used_percent"]) ?? primaryUsed
                                primaryReset = doubleVal(pr["resets_at"]) ?? primaryReset
                            }
                            if let sc = rl["secondary"] as? [String: Any] {
                                secondaryUsed = doubleVal(sc["used_percent"]) ?? secondaryUsed
                                secondaryReset = doubleVal(sc["resets_at"]) ?? secondaryReset
                            }
                        }
                    }
                }
                if !fModel.isEmpty { s.modelName = fModel }
                if fWin > 0 { s.contextWindowSize = fWin }
                if !fPlan.isEmpty { s.planBadge = fPlan }
                cacheSessionParse(path: latest.path, value: CachedSessionParse(
                    mtime: latest.mtime, size: latest.size, modelName: fModel,
                    lastCtx: lastCtx, sessIn: inTok, sessCache: cachedTok, sessOut: outTok,
                    turns: turns, contextWindow: fWin, planBadge: fPlan,
                    primaryUsed: primaryUsed, primaryReset: primaryReset,
                    secondaryUsed: secondaryUsed, secondaryReset: secondaryReset
                ))
            }
        }

        // Refresh live Codex rate limits asynchronously at most once per 60s (even on failure — never stalls monitor queue!)
        let nowMono = CFAbsoluteTimeGetCurrent()
        if !isFetchingCodexLimits && (lastCodexLiveFetch == 0 || (nowMono - lastCodexLiveFetch) >= 60.0) {
            isFetchingCodexLimits = true
            lastCodexLiveFetch = nowMono
            codexFetchQueue.async { [weak self] in
                guard let self = self else { return }
                let live = self.fetchCodexLiveLimits()
                self.queue.async { [weak self] in
                    guard let self = self else { return }
                    self.isFetchingCodexLimits = false
                    if let live = live {
                        self.cachedCodexLiveLimits = live
                        if self.state.activeHarness == .codex, var cur = self.state.statsByHarness[.codex] {
                            if !live.plan.isEmpty { cur.planBadge = live.plan }
                            if !live.quotas.isEmpty { cur.quotas = live.quotas }
                            self.state.statsByHarness[.codex] = cur
                            let snap = self.state
                            DispatchQueue.main.async { [weak self] in
                                self?.onUpdate?(snap)
                            }
                        }
                    }
                }
            }
        }

        if let live = cachedCodexLiveLimits, !live.quotas.isEmpty {
            if !live.plan.isEmpty { s.planBadge = live.plan }
            s.quotas = live.quotas
        } else {
            if let pu = primaryUsed {
                var rem = max(0, 100 - Int(round(pu)))
                var rst = formatResetEpoch(primaryReset)
                if rst == "now" { rem = 100; rst = "" }
                s.quotas.append(AgentQuotaBar(label: "5h", remainingPct: rem, resetText: rst))
            }
            if let su = secondaryUsed {
                var rem = max(0, 100 - Int(round(su)))
                var rst = formatResetEpoch(secondaryReset)
                if rst == "now" { rem = 100; rst = "" }
                s.quotas.append(AgentQuotaBar(label: "7d", remainingPct: rem, resetText: rst))
            }
        }

        if s.modelName.isEmpty { s.modelName = "codex" }
        s.contextUsedTokens = lastCtx
        if lastCtx > 0 && s.contextWindowSize > 0 {
            s.contextUsedPct = min(100, Int(round(Double(lastCtx) * 100.0 / Double(s.contextWindowSize))))
        }
        s.sessionInputTokens = inTok
        s.sessionOutputTokens = outTok
        s.sessionTurns = turns
        s.cacheHitPct = inTok > 0 ? Int(round(Double(cachedTok) * 100.0 / Double(inTok))) : 0
        s.dayTotalTokens = inTok + outTok
        if inTok + outTok > 0 {
            s.topModels = [AgentModelUsage(model: Self.shortModelName(s.modelName), tokens: inTok + outTok)]
        }
        s.lastActivityTime = latestMtime
        s.activityState = computeActivityState(harness: .codex, lastTs: latestMtime, rawAgentState: nil)
        return s
    }

    private func fetchCodexLiveLimits() -> (plan: String, quotas: [AgentQuotaBar])? {
        let candidates = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["app-server", "--listen", "stdio://"]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }
        defer {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            if proc.isRunning {
                proc.terminate()
            }
            proc.waitUntilExit()
        }

        let payload = """
        {"jsonrpc":"2.0","method":"initialize","id":1,"params":{"clientInfo":{"name":"touchbar-cockpit","version":"1.0.0"}}}
        {"jsonrpc":"2.0","method":"initialized","params":{}}
        {"jsonrpc":"2.0","method":"account/rateLimits/read","id":2,"params":{}}

        """
        if let data = payload.data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }

        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        let deadline = CFAbsoluteTimeGetCurrent() + 2.5
        var chunk = [UInt8](repeating: 0, count: 8192)
        var rawBuf = Data()

        while CFAbsoluteTimeGetCurrent() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remMs = max(20, Int32((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0))
            let rc = Darwin.poll(&pfd, 1, remMs)
            if rc <= 0 { break }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            rawBuf.append(chunk, count: n)
            while let nlIdx = rawBuf.firstIndex(of: 0x0A) {
                let lineData = rawBuf.subdata(in: rawBuf.startIndex..<nlIdx)
                rawBuf.removeSubrange(rawBuf.startIndex...nlIdx)
                guard !lineData.isEmpty,
                      let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      intVal(msg["id"]) == 2,
                      let result = msg["result"] as? [String: Any],
                      let rl = result["rateLimits"] as? [String: Any] else { continue }

                let plan = (rl["planType"] as? String)?.uppercased() ?? ""
                var quotas: [AgentQuotaBar] = []
                if let pr = rl["primary"] as? [String: Any], let used = doubleVal(pr["usedPercent"]) {
                    var rem = max(0, 100 - Int(round(used)))
                    var rst = formatResetEpoch(doubleVal(pr["resetsAt"]))
                    if rst == "now" { rem = 100; rst = "" }
                    quotas.append(AgentQuotaBar(label: "5h", remainingPct: rem, resetText: rst))
                }
                if let sc = rl["secondary"] as? [String: Any], let used = doubleVal(sc["usedPercent"]) {
                    var rem = max(0, 100 - Int(round(used)))
                    var rst = formatResetEpoch(doubleVal(sc["resetsAt"]))
                    if rst == "now" { rem = 100; rst = "" }
                    quotas.append(AgentQuotaBar(label: "7d", remainingPct: rem, resetText: rst))
                }
                return (plan, quotas)
            }
        }
        return nil
    }

    // MARK: - File Discovery & Lightweight Parsers
    private struct TimedFile {
        let path: String
        let mtime: TimeInterval
        let size: UInt64
    }

    /// Zero-allocation POSIX `stat()` metadata check (eliminates macOS FileManager listxattr/getxattr/NSDictionary overhead!)
    private func fileMeta(path: String) -> (mtime: TimeInterval, size: UInt64)? {
        var mtime: Double = 0
        var size: UInt64 = 0
        guard TBStatFileMeta(path, &mtime, &size) else { return nil }
        return (mtime, size)
    }

    private func fileModTime(path: String) -> TimeInterval {
        return fileMeta(path: path)?.mtime ?? 0
    }

    private func listAgyTranscripts() -> [TimedFile] {
        let fm = FileManager.default
        let brainDir = "\(homeDir)/.gemini/antigravity-cli/brain"
        guard let entries = try? fm.contentsOfDirectory(atPath: brainDir) else { return [] }
        var out: [TimedFile] = []
        out.reserveCapacity(entries.count)
        for entry in entries {
            let p = "\(brainDir)/\(entry)/.system_generated/logs/transcript.jsonl"
            if let meta = fileMeta(path: p) { out.append(TimedFile(path: p, mtime: meta.mtime, size: meta.size)) }
        }
        return out.sorted { $0.mtime > $1.mtime }
    }

    private func listClaudeProjectLogs() -> [TimedFile] {
        let fm = FileManager.default
        let projDir = "\(homeDir)/.claude/projects"
        guard let projects = try? fm.contentsOfDirectory(atPath: projDir) else { return [] }
        var out: [TimedFile] = []
        for p in projects {
            let sub = "\(projDir)/\(p)"
            guard let files = try? fm.contentsOfDirectory(atPath: sub) else { continue }
            for f in files where f.hasSuffix(".jsonl") {
                let fp = "\(sub)/\(f)"
                if let meta = fileMeta(path: fp) { out.append(TimedFile(path: fp, mtime: meta.mtime, size: meta.size)) }
            }
        }
        return out.sorted { $0.mtime > $1.mtime }
    }

    private func listCodexRollouts() -> [TimedFile] {
        let fm = FileManager.default
        let root = "\(homeDir)/.codex/sessions"
        guard let years = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var out: [TimedFile] = []
        for y in years.sorted(by: >).prefix(2) {
            let yp = "\(root)/\(y)"
            guard let months = try? fm.contentsOfDirectory(atPath: yp) else { continue }
            for m in months.sorted(by: >).prefix(2) {
                let mp = "\(yp)/\(m)"
                guard let days = try? fm.contentsOfDirectory(atPath: mp) else { continue }
                for d in days.sorted(by: >).prefix(4) {
                    let dp = "\(mp)/\(d)"
                    guard let files = try? fm.contentsOfDirectory(atPath: dp) else { continue }
                    for f in files where f.hasPrefix("rollout-") && f.hasSuffix(".jsonl") {
                        let fp = "\(dp)/\(f)"
                        if let meta = fileMeta(path: fp) { out.append(TimedFile(path: fp, mtime: meta.mtime, size: meta.size)) }
                    }
                }
            }
        }
        return out.sorted { $0.mtime > $1.mtime }
    }

    private func readJSONObject(at path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func readTailData(at path: String, maxBytes: UInt64) -> Data? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let end = fh.seekToEndOfFile()
        if end > maxBytes {
            fh.seek(toFileOffset: end - maxBytes)
        } else {
            fh.seek(toFileOffset: 0)
        }
        return fh.readDataToEndOfFile()
    }

    /// Scans raw UTF-8 JSONL bytes line-by-line without decoding a 1.5 MB Swift String or re-encoding lines.
    private func forEachJSONLLine(in data: Data, _ body: (Data) -> Void) {
        var cursor = data.startIndex
        let end = data.endIndex
        while cursor < end {
            let lineEnd = data[cursor..<end].firstIndex(of: 0x0A) ?? end
            if lineEnd > cursor {
                body(data.subdata(in: cursor..<lineEnd))
            }
            cursor = lineEnd < end ? data.index(after: lineEnd) : end
        }
    }

    // MARK: - Formatting & Conversion Helpers
    private func intVal(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    private func doubleVal(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private func normPct(_ any: Any?) -> Int? {
        guard let f = doubleVal(any) else { return nil }
        if f >= 0.0 && f <= 1.0 {
            return max(0, min(100, Int(round(f * 100.0))))
        }
        return max(0, min(100, Int(round(f))))
    }

    private func cacheDayUsage(path: String, value: CachedDayUsage) {
        if dayFileCache[path] == nil {
            dayFileCacheOrder.append(path)
            if dayFileCacheOrder.count > maxDayCacheEntries {
                let evicted = dayFileCacheOrder.removeFirst()
                dayFileCache.removeValue(forKey: evicted)
            }
        }
        dayFileCache[path] = value
    }

    private func cacheSessionParse(path: String, value: CachedSessionParse) {
        if sessionParseCache[path] == nil {
            sessionParseCacheOrder.append(path)
            if sessionParseCacheOrder.count > maxSessionCacheEntries {
                let evicted = sessionParseCacheOrder.removeFirst()
                sessionParseCache.removeValue(forKey: evicted)
            }
        }
        sessionParseCache[path] = value
    }

    /// Lightweight zero-ICU, zero-allocation ISO8601 UTC timestamp parser (e.g. `2026-12-10T04:26:21.123Z`).
    private func parseISOEpoch(_ iso: String) -> TimeInterval? {
        var copy = iso
        return copy.withUTF8 { bytes -> TimeInterval? in
            guard bytes.count >= 19 else { return nil }
            @inline(__always)
            func digit(_ idx: Int) -> Int? {
                let b = bytes[idx]
                return (b >= 48 && b <= 57) ? Int(b - 48) : nil
            }
            @inline(__always)
            func num(_ start: Int, _ len: Int) -> Int? {
                var acc = 0
                for i in start..<(start + len) {
                    guard let d = digit(i) else { return nil }
                    acc = acc * 10 + d
                }
                return acc
            }
            guard let year = num(0, 4),
                  let month = num(5, 2),
                  let day = num(8, 2),
                  let hour = num(11, 2),
                  let minute = num(14, 2),
                  let second = num(17, 2) else {
                return nil
            }
            var t = tm()
            t.tm_year = Int32(year - 1900)
            t.tm_mon = Int32(month - 1)
            t.tm_mday = Int32(day)
            t.tm_hour = Int32(hour)
            t.tm_min = Int32(minute)
            t.tm_sec = Int32(second)
            var epoch = Double(timegm(&t))
            // Handle optional timezone offset (+HH:MM / -HH:MM)
            var tzIdx: Int? = nil
            for i in 19..<bytes.count {
                if bytes[i] == 43 || bytes[i] == 45 {
                    tzIdx = i
                    break
                }
            }
            if let tz = tzIdx,
               tz + 5 < bytes.count,
               let tzH = num(tz + 1, 2),
               let tzM = num(tz + 4, 2) {
                let offsetSec = Double(tzH * 3600 + tzM * 60)
                epoch += (bytes[tz] == 43) ? -offsetSec : offsetSec
            }
            return epoch
        }
    }

    private func formatDuration(_ secs: Double) -> String {
        let rem = Int(secs)
        if rem <= 0 { return "now" }
        let days = rem / 86400
        let hrs = (rem % 86400) / 3600
        let mins = (rem % 3600) / 60
        if days > 0 { return "\(days)d\(hrs)h" }
        if hrs > 0 { return String(format: "%dh%02d", hrs, mins) }
        return "\(mins)m"
    }

    private func formatResetEpoch(_ epoch: Double?) -> String {
        guard let e = epoch, e > 0 else { return "" }
        return formatDuration(e - Date().timeIntervalSince1970)
    }

    private func formatResetISO(_ iso: String) -> String {
        guard let e = parseISOEpoch(iso) else { return "" }
        return formatDuration(e - Date().timeIntervalSince1970)
    }

    private func inferContextWindow(model: String) -> Int {
        let m = model.lowercased()
        if m.contains("gemini") || m.contains("neon") || m.contains("argon") || m.contains("hydrogen") {
            return 1_000_000
        }
        if m.contains("opus-5") || m.contains("sonnet-5") || m.contains("opus-4-8") {
            return 1_000_000
        }
        if m.contains("codex") || m.contains("gpt-5") || m.contains("gpt-6") || m.contains("luna") {
            return 258_400
        }
        return 200_000
    }

    static func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.1fB", Double(n) / 1_000_000_000.0) }
        if n >= 1_000_000     { return String(format: "%.1fM", Double(n) / 1_000_000.0) }
        if n >= 1_000         { return String(format: "%.0fK", Double(n) / 1_000.0) }
        return "\(n)"
    }

    static func shortModelName(_ name: String) -> String {
        var m = name.trimmingCharacters(in: .whitespaces)
        m = m.replacingOccurrences(of: "claude-", with: "")
        m = m.replacingOccurrences(of: "Gemini ", with: "G")
        m = m.replacingOccurrences(of: "gemini-", with: "g")
        if let paren = m.firstIndex(of: "(") {
            m = String(m[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        if m.count > 14 {
            m = String(m.prefix(13)) + "…"
        }
        return m
    }
}
