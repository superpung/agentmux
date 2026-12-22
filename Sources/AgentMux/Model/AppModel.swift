import AgentMuxCore
import Foundation
import Observation

/// Identifies a pane on one tmux server generation. `%3` on another socket,
/// another container or a restarted server is a different pane.
struct PaneRef: Hashable, Sendable, Codable {
    var targetID: String
    var serverPID: Int
    var serverStart: Int
    var paneID: String
}

/// Live state of one configured target.
@MainActor
@Observable
final class TargetState: Identifiable {
    /// Updated in place when the host is edited in Settings.
    var host: HostConfig
    let target: TargetConfig
    var snapshot: InventorySnapshot?
    var snapshotDestination: String?
    var detections: [String: AgentDetection] = [:]
    /// Resolved activity per agent pane, recomputed each refresh.
    var activities: [String: AgentActivity] = [:]
    /// Why an agent that is not working stopped short, per pane.
    var faults: [String: AgentFault] = [:]
    var faultTracker = FaultTracker()
    @ObservationIgnored var codexCompletions = CodexCompletionTracker()
    /// Latest successful literal match checks for the rules on each live pane.
    var terminalRuleStates: [PaneRef: [String: Bool]] = [:]
    var lastSuccess: Date?
    var lastFailure: RemoteFailure?
    var lastAttempt: Date?
    var isRefreshing = false
    /// Set by a manual refresh; the poller picks it up within 250 ms.
    var refreshRequested = false
    /// Next refresh delay; grows on failure.
    var interval: Duration = TargetState.baseInterval

    static let baseInterval: Duration = .seconds(10)
    static let maxInterval: Duration = .seconds(120)
    /// Interval for a target the user is actively viewing (a mirror is open).
    static let activeInterval: Duration = .seconds(2)

    nonisolated var id: String { target.id }

    init(host: HostConfig, target: TargetConfig) {
        self.host = host
        self.target = target
    }

    /// The last snapshot is shown but marked stale after a failed refresh.
    var isStale: Bool {
        lastFailure != nil && snapshot != nil
    }

    func ref(for paneID: String) -> PaneRef? {
        guard let server = snapshot?.server else { return nil }
        return PaneRef(targetID: target.id, serverPID: server.pid, serverStart: server.startTime, paneID: paneID)
    }
}

@MainActor
@Observable
final class AppModel {
    let autoMode = AutoApprovalController()
    let automations = AgentAutomations()
    private(set) var targets: [TargetState] = []
    /// Non-nil only when saving settings failed.
    private(set) var configError: String?
    /// The focused agent: the one shown, or with several shown together, the
    /// tile that has keyboard focus. Selecting anything outside the tiles goes
    /// back to the single view.
    var selection: PaneRef? {
        didSet {
            guard selection != oldValue else { return }
            heldDone = []
            if let selection, tiles.contains(selection) {} else {
                tiles = []
                isZoomed = false
            }
            applyVisibility()
        }
    }
    /// Agents shown together in the detail area, in layout order; empty when
    /// one agent (the selection) fills it.
    private(set) var tiles: [PaneRef] = []
    /// The focused tile temporarily fills the detail area; the others keep
    /// their mirrors and sizes.
    private(set) var isZoomed = false
    /// Sidebar scope: one target (nil = all) and one working directory (nil = all).
    var deviceFilter: String? {
        didSet { if oldValue != deviceFilter { spaceFilter = nil } }
    }
    var spaceFilter: SpaceKey?
    var showDevicePanel = false
    var showSearch = false
    /// The palette on screen: agents (⌘K) or commands (⇧⌘P).
    var palette: PaletteMode? = AppModel.paletteFromEnvironment()
    /// The agent whose rename sheet is open.
    var renaming: AgentEntry?
    /// The main window's Launch Agent sheet is open (AGENTMUX_LAUNCH=1 opens
    /// it at launch, to look at it without clicking).
    var showLaunch = ProcessInfo.processInfo.environment["AGENTMUX_LAUNCH"] == "1"
    private(set) var terminals: [PaneRef: PaneTerminal] = [:]
    /// Mirrors shown in their own window; the main detail renders a placeholder
    /// for these so a single surface is never in two view hierarchies.
    private(set) var poppedOut: Set<PaneRef> = []

    /// The single source of truth, managed in Settings and saved to disk.
    private(set) var settings = AppSettings()
    /// Containers found per host (for the Settings list). Not all are monitored.
    private(set) var discovered: [String: [DiscoveredContainer]] = [:]
    private(set) var isDiscovering = false

    private var targetStates: [String: TargetState] = [:]
    private var isPolling = false
    private var pollers: [String: Task<Void, Never>] = [:]
    /// Live host/container resources, by host id, refreshed only while a view
    /// (the inspector or dashboard) is showing them.
    private(set) var resources: [String: HostResources] = [:]
    /// Rolling metric history for sparklines, by host id then series key
    /// ("host.cpu", "host.mem", "container.<name>.cpu", "container.<name>.mem",
    /// "gpu.<i>"). Oldest-to-newest, capped at `historyCapacity` points.
    private(set) var resourceHistory: [String: [String: [Double]]] = [:]
    private static let historyCapacity = 40
    private var resourcePoller: Task<Void, Never>?
    private var resourceConsumers = 0
    /// When each host's resource snapshot was last stored, for I/O rate deltas.
    private var resourceSampledAt: [String: Date] = [:]
    /// The selected agent's own process resources, and which ref they belong to
    /// (so a just-changed selection never shows the previous agent's figures).
    private var focusedAgentRef: PaneRef?
    private(set) var focusedAgentResources: AgentResources?
    private var focusedGitRef: PaneRef?
    private(set) var focusedGitStatus: GitStatus?
    static let resourceInterval: Duration = .seconds(5)

    // MARK: Inspector / file-preview UI state

    var inspectorVisible = UserDefaults.standard.bool(forKey: "showResourceInspector") {
        didSet { UserDefaults.standard.set(inspectorVisible, forKey: "showResourceInspector") }
    }
    func toggleInspector() { inspectorVisible.toggle() }

    /// A request to preview a file in the Files window. The nonce lets the same
    /// path be re-requested; a view observes this and opens the window.
    struct PreviewRequest: Equatable, Sendable { var spec: FilesWindowSpec; var path: String; var nonce: Int }
    private(set) var previewRequest: PreviewRequest?
    private var previewNonce = 0

    func requestFilePreview(_ path: String, in spec: FilesWindowSpec) {
        previewNonce += 1
        previewRequest = PreviewRequest(spec: spec, path: path, nonce: previewNonce)
    }

    /// The Files window for a pane: its agent's working directory.
    func filesSpec(for ref: PaneRef) -> FilesWindowSpec? {
        let root = [agentEntry(ref)?.space.path, paneEntry(ref)?.space.path].compactMap { $0 }.first { !$0.isEmpty }
        return root.map { FilesWindowSpec(targetID: ref.targetID, root: $0) }
    }

    /// The Files window for the selected agent, if any.
    var selectedFilesSpec: FilesWindowSpec? {
        selection.flatMap(filesSpec(for:))
    }

    /// A path selected in `ref`'s terminal: resolve it (relative paths against
    /// the agent's cwd) and preview it.
    func previewFromTerminal(_ raw: String, ref: PaneRef) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let path: String
        if trimmed.hasPrefix("/") {
            path = trimmed
        } else if let cwd = agentEntry(ref)?.space.path ?? paneEntry(ref)?.space.path, !cwd.isEmpty {
            path = (cwd as NSString).appendingPathComponent(trimmed)
        } else {
            path = trimmed
        }
        if selection != ref { select(ref) }
        // Without a known cwd, browse the folder the path is in.
        let spec = filesSpec(for: ref)
            ?? FilesWindowSpec(targetID: ref.targetID, root: (path as NSString).deletingLastPathComponent)
        requestFilePreview(path, in: spec)
    }
    private var releasedOrphans: Set<String> = []
    @ObservationIgnored private let notifier = Notifier()
    @ObservationIgnored private lazy var updates = UpdateChecker(notifier: notifier)
    /// Every notification, with read state (the toolbar bell).
    let inbox = Inbox()
    var showInbox = false

    /// Whether OS notifications fire (shared with the Settings toggle).
    var notificationsEnabled: Bool {
        UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true
    }

    /// Main windows on screen, each by its own id.
    @ObservationIgnored private var visibleMainWindows: Set<UUID> = []
    /// Agents in their own window that is on screen.
    @ObservationIgnored private var visiblePopouts: Set<PaneRef> = []
    /// Agents that were done when they came on screen. They keep a done
    /// agent's place in the sidebar until they leave it, so a row does not
    /// move away as it is clicked.
    private(set) var heldDone: Set<PaneRef> = []
    /// Idle agents the user put back in the review queue. Unlike a finished
    /// notification, this does not create an inbox item or a Dock badge.
    private(set) var reviewMarks: Set<PaneRef> = {
        guard let data = UserDefaults.standard.data(forKey: "reviewMarks"),
              let refs = try? JSONDecoder().decode([PaneRef].self, from: data)
        else { return [] }
        return Set(refs)
    }()
    /// A mark made while its agent is visible must survive until that view is
    /// left; otherwise the same visibility pass would immediately consume it.
    @ObservationIgnored private var protectedReviewMarks: Set<PaneRef> = []
    /// When each agent's activity last changed, as seen by the app.
    private(set) var activitySince: [PaneRef: Date] = [:]
    @ObservationIgnored private var savedSince = SavedSince.load()

    /// User labels keyed by `AgentEntry.identityKey`, persisted.
    private(set) var pinnedAgents: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "pinnedAgents") ?? [])
    private(set) var customNames: [String: String] = (UserDefaults.standard.dictionary(forKey: "customNames") as? [String: String]) ?? [:]

    func isPinned(_ key: String) -> Bool { pinnedAgents.contains(key) }

    func togglePin(_ key: String) {
        if pinnedAgents.contains(key) { pinnedAgents.remove(key) } else { pinnedAgents.insert(key) }
        UserDefaults.standard.set(Array(pinnedAgents), forKey: "pinnedAgents")
    }

    func customName(_ key: String) -> String? { customNames[key] }

    func setCustomName(_ key: String, _ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { customNames[key] = nil } else { customNames[key] = trimmed }
        UserDefaults.standard.set(customNames, forKey: "customNames")
    }

    /// The palette for embedded terminals: one global setting, since every
    /// mirror shares the terminal engine's single color scheme. `.system`
    /// follows the Mac; pin `.dark`/`.light` when agents render for a fixed theme
    /// (their TUIs usually assume dark).
    private(set) var terminalTheme: TerminalThemePreference =
        UserDefaults.standard.string(forKey: "terminalTheme")
            .flatMap(TerminalThemePreference.init(rawValue:)) ?? .system

    func setTerminalTheme(_ preference: TerminalThemePreference) {
        terminalTheme = preference
        UserDefaults.standard.set(preference.rawValue, forKey: "terminalTheme")
        applyTerminalTheme()
    }

    /// Applies the one global theme to every open terminal and the shared
    /// controller. All surfaces use the same scheme, so switching never flips it.
    func applyTerminalTheme() {
        for terminal in terminals.values { terminal.applyTheme(terminalTheme) }
        for terminal in ephemeralTerminals.values { terminal.applyTheme(terminalTheme) }
        GhosttyRuntime.applyColorScheme(for: terminalTheme)
    }

    /// The font family for embedded terminals. Applied live to every open
    /// surface; defaults to SF Mono when this Mac can resolve it, else Menlo.
    private(set) var terminalFontFamily: String =
        UserDefaults.standard.string(forKey: GhosttyRuntime.fontFamilyKey) ?? GhosttyRuntime.defaultFontFamily

    func setTerminalFontFamily(_ family: String) {
        terminalFontFamily = family
        UserDefaults.standard.set(family, forKey: GhosttyRuntime.fontFamilyKey)
        GhosttyRuntime.applyFontFamily(family)
    }

    /// The terminal font size, persisted so a chosen size (or a zoom) survives a
    /// restart. Applied live to every open surface.
    private(set) var terminalFontSize: Double =
        (UserDefaults.standard.object(forKey: GhosttyRuntime.fontSizeKey) as? Double) ?? GhosttyRuntime.defaultFontSize

    func setTerminalFontSize(_ size: Double) {
        let clamped = min(GhosttyRuntime.maxFontSize, max(GhosttyRuntime.minFontSize, size))
        terminalFontSize = clamped
        UserDefaults.standard.set(clamped, forKey: GhosttyRuntime.fontSizeKey)
        GhosttyRuntime.applyFontSize(clamped)
    }

    /// Remembers a size the user reached by zooming a terminal (⌘ +/−), so new
    /// terminals and the next launch use it. Does not resize other open terminals.
    func rememberTerminalFontSize(_ size: Double) {
        let clamped = min(GhosttyRuntime.maxFontSize, max(GhosttyRuntime.minFontSize, size))
        guard abs(clamped - terminalFontSize) > 0.01 else { return }
        terminalFontSize = clamped
        UserDefaults.standard.set(clamped, forKey: GhosttyRuntime.fontSizeKey)
    }

    /// Which chips the bottom status bar shows. Version is off by default (it is
    /// always available in the hover tooltip); the rest are on.
    private(set) var statusBarFields: Set<StatusBarField> =
        (UserDefaults.standard.array(forKey: "statusBarFields") as? [String])
            .map { Set($0.compactMap(StatusBarField.init(rawValue:))) }
        ?? StatusBarField.defaultVisible

    func showsStatusField(_ field: StatusBarField) -> Bool { statusBarFields.contains(field) }

    func setStatusField(_ field: StatusBarField, _ on: Bool) {
        if on { statusBarFields.insert(field) } else { statusBarFields.remove(field) }
        UserDefaults.standard.set(statusBarFields.map(\.rawValue), forKey: "statusBarFields")
    }

    // MARK: Account links & switching

    /// Which tab the combined container window (Sessions / Accounts) shows.
    var containerTab: ContainerTab = .sessions

    /// Claude account link groups per target, populated lazily when a terminal
    /// opens so the "Switch Account" menu knows which accounts share a project.
    private(set) var linkGroupsByTarget: [String: [ProjectLinkGroup]] = [:]
    /// Codex account dirs + non-secret account ids per target, for switching.
    private(set) var codexAccountsByTarget: [String: [AgentSessionProbe.CodexAccount]] = [:]
    @ObservationIgnored private var accountSwitches: Set<PaneRef> = []
    @ObservationIgnored private var accountLinkRefreshes: Set<String> = []
    @ObservationIgnored private var accountLinksAttempted: [String: Date] = [:]
    private enum AccountDiscovery: Sendable {
        case claude(Result<[ProjectLinkEntry], RemoteFailure>)
        case codex(Result<[AgentSessionProbe.CodexAccount], RemoteFailure>)
    }

    func refreshLinks(_ targetID: String) {
        guard let state = state(targetID), accountLinkRefreshes.insert(targetID).inserted else { return }
        accountLinksAttempted[targetID] = Date()
        let host = state.host
        let target = state.target
        Task { [weak self] in
            defer { self?.accountLinkRefreshes.remove(targetID) }
            // Independent scans: a slow Claude project listing must not delay
            // Codex account discovery or turn a partial failure into a cache hit.
            await withTaskGroup(of: AccountDiscovery.self) { group in
                group.addTask {
                    .claude(await AgentSessionProbe.projectLinks(host: host, target: target))
                }
                group.addTask {
                    .codex(await AgentSessionProbe.codexAccounts(host: host, target: target))
                }
                for await discovery in group {
                    switch discovery {
                    case let .claude(.success(entries)):
                        self?.linkGroupsByTarget[targetID] = AgentSessionProbe.linkGroups(from: entries)
                    case let .codex(.success(accounts)):
                        self?.codexAccountsByTarget[targetID] = accounts
                    case let .claude(.failure(error)), let .codex(.failure(error)):
                        CommandLog.log("account-discovery", targetID, error.detail.isEmpty ? error.kind.rawValue : error.detail)
                    }
                }
            }
        }
    }

    /// The other accounts this agent's project is linked to, so its session can
    /// be resumed under them. Empty unless it is a Claude agent in a shared
    /// project (and the link scan for its container has completed).
    func switchableAccounts(for ref: PaneRef) -> [String] {
        guard let agent = agentEntry(ref) else { return [] }
        switch agent.kind {
        case .claudeCode:
            guard let groups = linkGroupsByTarget[ref.targetID],
                  let group = groups.first(where: { $0.cwd == agent.space.path && $0.isShared })
            else { return [] }
            // An agent on the default account has no CLAUDE_CONFIG_DIR, so no
            // configDir is reported; it is the ".claude" entry in the group.
            let current = agent.configDir ?? group.accounts.first { ($0 as NSString).lastPathComponent == ".claude" }
            return group.accounts.filter { $0 != current }
        case .codex:
            // The handoff verifies the source conversation and carries its
            // runtime state to the selected account. A sessions symlink alone
            // cannot establish continuity between independent SQLite indexes.
            guard let accounts = codexAccountsByTarget[ref.targetID] else { return [] }
            let currentAccount = state(ref.targetID)?.snapshot?.accounts[ref.paneID]
            let currentID = currentAccount.flatMap { $0.hasPrefix("codex:") ? String($0.dropFirst(6)) : nil }
            return accounts
                .filter { $0.accountID != currentID && $0.path != agent.configDir }
                .map(\.path)
        default:
            return []
        }
    }

    /// Switches the Claude agent to another linked account, resuming the same
    /// conversation in place. Returns nil on success (and requests a refresh),
    /// else an error string. Destructive — the caller confirms first.
    func switchAccount(_ ref: PaneRef, to configDir: String) async -> String? {
        guard accountSwitches.insert(ref).inserted else { return "An account switch is already in progress." }
        autoMode.setEnabled(false, for: ref, model: self)
        defer { accountSwitches.remove(ref) }
        guard let state = state(ref.targetID), let agent = agentEntry(ref),
              let pid = state.detections[ref.paneID]?.pid
        else { return "This agent is no longer available." }
        // The switch kills the agent and types the relaunch command into the
        // pane itself. Suspend this mirror's input for the duration so no local
        // key or stray mouse report races ahead of that command and corrupts it.
        terminals[ref]?.setInputSuspended(true)
        defer { terminals[ref]?.setInputSuspended(false) }
        let result: Result<String, RemoteFailure>
        switch agent.kind {
        case .claudeCode:
            result = await AgentAccountSwitch.switchClaudeAccount(
                host: state.host, target: state.target,
                paneID: ref.paneID, claudePID: pid, cwd: agent.space.path, newConfigDir: configDir
            )
        case .codex:
            result = await AgentAccountSwitch.switchCodexAccount(
                host: state.host, target: state.target,
                paneID: ref.paneID, codexPID: pid, cwd: agent.space.path, newConfigDir: configDir
            )
        default:
            return "Account switching is not supported for this agent."
        }
        switch result {
        case .success:
            state.refreshRequested = true
            refreshLinks(ref.targetID)
            return nil
        case let .failure(failure):
            return failure.detail.isEmpty ? failure.kind.rawValue : failure.detail
        }
    }

    var hosts: [HostConfig] { settings.hosts }

    /// AGENTMUX_OPEN=<target-id>/<pane-id>: select and open that pane once it
    /// is discovered (used by scripted smoke tests). Accept the older select
    /// spelling too, and open it the same way as a sidebar selection.
    @ObservationIgnored private var pendingOpen = AppModel.paneFromEnvironment("AGENTMUX_OPEN")
        ?? AppModel.paneFromEnvironment("AGENTMUX_SELECT")
    /// AGENTMUX_TILES=<target-id>/<pane-id>,…: show those panes side by side
    /// once all are found, to look at tiles without clicking.
    @ObservationIgnored private var pendingTiles = (ProcessInfo.processInfo.environment["AGENTMUX_TILES"] ?? "")
        .split(separator: ",").compactMap { item -> (targetID: String, paneID: String)? in
            let text = String(item)
            guard let slash = text.lastIndex(of: "/") else { return nil }
            return (String(text[..<slash]), String(text[text.index(after: slash)...]))
        }

    /// AGENTMUX_PALETTE=agents|commands: the palette is open at launch, to
    /// look at it without pressing keys.
    private static func paletteFromEnvironment() -> PaletteMode? {
        switch ProcessInfo.processInfo.environment["AGENTMUX_PALETTE"] {
        case "agents": .agents
        case "commands": .commands
        default: nil
        }
    }

    private static func paneFromEnvironment(_ name: String) -> (targetID: String, paneID: String)? {
        // Target ids hold slashes ("lab/xp01"); pane ids ("%8") don't.
        guard let value = ProcessInfo.processInfo.environment[name],
              let slash = value.lastIndex(of: "/") else { return nil }
        return (String(value[..<slash]), String(value[value.index(after: slash)...]))
    }

    init() {
        ClientRelease.ownerPrefix = Self.installID()
        loadSettings()
    }

    /// A stable per-install id, generated once and persisted, that scopes tmux
    /// client/session cleanup to this install. Two AgentMux copies on different
    /// machines can watch the same tmux server; without this, one launching
    /// would release the other's live mirror clients (and reap its grouped
    /// sessions), dropping its open terminals. Hex, no dashes, to satisfy the
    /// client-tag character set.
    private static func installID() -> String {
        let key = "installID"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty { return existing }
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    // MARK: Settings

    private var settingsURL: URL { AppSettings.defaultURL() }

    func loadSettings() {
        let url = settingsURL
        if FileManager.default.fileExists(atPath: url.path) {
            // A corrupt file must not be silently replaced with empty settings
            // (and must not be overwritten here) — surface the error instead.
            do {
                settings = try AppSettings.load(from: url)
                configError = nil
            } catch {
                settings = AppSettings()
                configError = "Could not read \(url.lastPathComponent): \(error)"
            }
        } else {
            settings = AppSettings.loadOrImport(url: url)
            configError = nil
        }
        reconcileTargets()
    }

    private func persistSettings() {
        settings.normalize()
        do {
            try settings.save(to: settingsURL)
            configError = nil
        } catch {
            configError = "\(error)"
        }
    }

    // MARK: Hosts

    /// Adds a host (ssh destination is an alias or user@host). The id is derived
    /// from the display name and made unique. Rediscovers afterwards.
    func addHost(displayName: String, sshDestination: String) {
        let name = displayName.trimmingCharacters(in: .whitespaces)
        let ssh = sshDestination.trimmingCharacters(in: .whitespaces)
        guard !ssh.isEmpty else { return }
        let base = Self.slug(name.isEmpty ? ssh : name)
        var id = base
        var n = 2
        let existing = Set(settings.hosts.map(\.id))
        while id.isEmpty || existing.contains(id) { id = "\(base.isEmpty ? "host" : base)-\(n)"; n += 1 }
        settings.hosts.append(HostConfig(id: id, displayName: name.isEmpty ? ssh : name, sshDestination: ssh))
        persistSettings()
        reconcileTargets()
        Task { await discover(hostID: id) }
    }

    func updateHost(id: String, displayName: String, sshDestination: String) {
        guard let index = settings.hosts.firstIndex(where: { $0.id == id }) else { return }
        let name = displayName.trimmingCharacters(in: .whitespaces)
        let ssh = sshDestination.trimmingCharacters(in: .whitespaces)
        guard !ssh.isEmpty else { return }
        settings.hosts[index].displayName = name.isEmpty ? ssh : name
        settings.hosts[index].sshDestination = ssh
        persistSettings()
        reconcileTargets()
        Task { await discover(hostID: id) }
    }

    func removeHost(id: String) {
        settings.hosts.removeAll { $0.id == id }
        settings.monitoredContainers.removeAll { $0.hasPrefix("\(id)/") }
        discovered[id] = nil
        persistSettings()
        reconcileTargets()
    }

    private static func slug(_ text: String) -> String {
        let allowed = text.lowercased().map { ($0.isLetter || $0.isNumber) ? $0 : "-" }
        return String(allowed).split(separator: "-").joined(separator: "-")
    }

    // MARK: Target set

    /// The targets to monitor: every discovered container the user enabled in
    /// Settings whose host still exists.
    private func desiredTargets() -> [(HostConfig, TargetConfig)] {
        var result: [(HostConfig, TargetConfig)] = []
        var seen = Set<String>()
        for key in settings.monitoredContainers {
            guard let parts = AppSettings.splitKey(key),
                  let host = hosts.first(where: { $0.id == parts.hostID }),
                  seen.insert(key).inserted else { continue }
            result.append((host, .discovered(host: host, container: parts.container)))
        }
        return result
    }

    /// Brings the live `targets` in line with `desiredTargets()`, keeping the
    /// states that persist, adding new ones (and their pollers, if polling),
    /// and tearing down the ones that left (poller, mirrors, selection).
    private func reconcileTargets() {
        let desired = desiredTargets()
        let desiredIDs = Set(desired.map { $0.1.id })

        // Snapshot keys before mutating the dictionaries we iterate.
        for id in Array(targetStates.keys) where !desiredIDs.contains(id) {
            pollers.removeValue(forKey: id)?.cancel()
            autoMode.forgetTarget(id)
            stopNudges(on: id)
            for ref in Array(terminals.keys) where ref.targetID == id { closeTerminal(ref) }
            if selection?.targetID == id { selection = nil }
            releasedOrphans.remove(id)
            targetStates.removeValue(forKey: id)
        }

        for (host, target) in desired {
            if let existing = targetStates[target.id] {
                // Keep the live state, but pick up an edited host name / ssh.
                if existing.host.sshDestination != host.sshDestination {
                    autoMode.forgetTarget(target.id)
                    stopNudges(on: target.id)
                    existing.codexCompletions = CodexCompletionTracker()
                }
                if existing.host != host { existing.host = host }
            } else {
                let state = TargetState(host: host, target: target)
                targetStates[target.id] = state
                if isPolling {
                    pollers[target.id] = Task { [weak self] in await self?.poll(state) }
                }
            }
        }

        targets = desired.compactMap { targetStates[$0.1.id] }
    }

    // MARK: Container selection

    var monitoredCount: Int { settings.monitoredContainers.count }

    func isContainerEnabled(host: HostConfig, container: DiscoveredContainer) -> Bool {
        settings.monitoredContainers.contains("\(host.id)/\(container.name)")
    }

    /// Enables or disables a discovered container and reconciles the target set.
    func setContainer(_ container: DiscoveredContainer, on host: HostConfig, enabled: Bool) {
        let key = "\(host.id)/\(container.name)"
        settings.monitoredContainers.removeAll { $0 == key }
        if enabled { settings.monitoredContainers.append(key) }
        persistSettings()
        reconcileTargets()
    }

    // MARK: Discovery

    /// Lists containers on every host (read-only) and refreshes the Settings
    /// list. Discovery only fills the container list; the monitored target set
    /// comes from `settings` and is reconciled when the selection changes, so no
    /// reconcile is needed here.
    func discoverAll() async {
        guard !isDiscovering else { return }
        isDiscovering = true
        defer { isDiscovering = false }
        for host in hosts {
            await discover(host: host)
        }
    }

    /// Discovers one host by id (after it is added or edited).
    func discover(hostID: String) async {
        guard !isDiscovering, let host = hosts.first(where: { $0.id == hostID }) else { return }
        isDiscovering = true
        defer { isDiscovering = false }
        await discover(host: host)
    }

    private func discover(host: HostConfig) async {
        let result = await DockerDiscovery.list(host: host)
        if case let .success(containers) = result {
            discovered[host.id] = containers.sorted { $0.name < $1.name }
        }
    }

    // MARK: Polling

    func startPolling() {
        isPolling = true
        for state in targets where pollers[state.id] == nil {
            pollers[state.id] = Task { [weak self] in
                await self?.poll(state)
            }
        }
        if resourcePoller == nil {
            resourcePoller = Task { [weak self] in await self?.pollResourcesLoop() }
        }
    }

    func stopPolling() {
        autoMode.stopAll()
        for ref in Array(nudgeTasks.keys) { stopNudge(ref) }
        isPolling = false
        pollers.values.forEach { $0.cancel() }
        pollers.removeAll()
        resourcePoller?.cancel()
        resourcePoller = nil
    }

    // MARK: Resource monitoring

    /// Resource polling runs only while something is watching it.
    func beginResourceMonitoring() {
        resourceConsumers += 1
    }

    func endResourceMonitoring() {
        resourceConsumers = max(0, resourceConsumers - 1)
    }

    private func pollResourcesLoop() async {
        while !Task.isCancelled {
            if resourceConsumers > 0 {
                for host in hosts {
                    if case let .success(snapshot) = await ResourceProbe.run(host: host) {
                        var snapshot = snapshot
                        let now = Date()
                        fillIORates(&snapshot, previous: resources[host.id], since: resourceSampledAt[host.id], now: now)
                        resourceSampledAt[host.id] = now
                        resources[host.id] = snapshot
                        recordHistory(host.id, snapshot)
                    }
                }
                await pollFocusedAgent()
                try? await Task.sleep(for: Self.resourceInterval)
            } else {
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Resources for the host behind a target id.
    func resources(forTarget targetID: String) -> HostResources? {
        guard let hostID = state(targetID)?.host.id else { return nil }
        return resources[hostID]
    }

    /// A rolling series for sparklines (oldest-to-newest); empty until enough
    /// samples have arrived.
    func history(_ hostID: String, _ key: String) -> [Double] {
        resourceHistory[hostID]?[key] ?? []
    }

    /// Fills each container's I/O rate by differencing the cumulative Docker
    /// figures against the previous snapshot. Left nil when the container is new,
    /// the counters went backwards (container restarted), or the interval is too
    /// short to trust.
    private func fillIORates(_ snapshot: inout HostResources, previous: HostResources?, since: Date?, now: Date) {
        guard let previous, let since else { return }
        let dt = now.timeIntervalSince(since)
        guard dt > 0.5 else { return }
        for (name, container) in snapshot.containers {
            guard let prev = previous.containers[name] else { continue }
            var updated = container
            if let newNet = ResourceProbe.pairTotalBytes(container.netText),
               let oldNet = ResourceProbe.pairTotalBytes(prev.netText), newNet >= oldNet {
                updated.netRateBytesPerSec = (newNet - oldNet) / dt
            }
            if let newBlk = ResourceProbe.pairTotalBytes(container.blockText),
               let oldBlk = ResourceProbe.pairTotalBytes(prev.blockText), newBlk >= oldBlk {
                updated.blockRateBytesPerSec = (newBlk - oldBlk) / dt
            }
            snapshot.containers[name] = updated
        }
    }

    /// Probes just the selected agent's own process (CPU / memory / uptime) and
    /// its workspace filesystem, inside that agent's container. Runs once per
    /// cycle for the current selection only — never for every container.
    private func pollFocusedAgent() async {
        guard let ref = selection,
              let state = state(ref.targetID),
              let pid = state.detections[ref.paneID]?.pid
        else {
            focusedAgentResources = nil
            focusedAgentRef = nil
            focusedGitStatus = nil
            focusedGitRef = nil
            return
        }
        let cwd = agentEntry(ref)?.space.path
        if case let .success(resources) = await AgentResourceProbe.run(host: state.host, target: state.target, pid: pid, cwd: cwd),
           selection == ref {
            focusedAgentResources = resources
            focusedAgentRef = ref
        }
        if let cwd, !cwd.isEmpty,
           case let .success(git) = await GitStatusProbe.run(host: state.host, target: state.target, cwd: cwd),
           selection == ref {
            focusedGitStatus = git
            focusedGitRef = ref
        }
    }

    /// The selected agent's git working-tree summary, when its directory is a
    /// repo and the latest probe was for this exact ref.
    func gitStatus(for ref: PaneRef) -> GitStatus? {
        focusedGitRef == ref ? focusedGitStatus : nil
    }

    /// The unified diff of one changed file in the selected agent's working tree,
    /// fetched on demand when the user opens that file (never on the refresh
    /// cycle). Read-only `git diff HEAD -- <path>`.
    func fileDiff(for ref: PaneRef, path: String) async -> Result<String, RemoteFailure> {
        guard let state = state(ref.targetID) else {
            return .failure(RemoteFailure(.remoteCommandFailed, detail: "no container"))
        }
        guard let cwd = agentEntry(ref)?.space.path, !cwd.isEmpty else {
            return .failure(RemoteFailure(.remoteCommandFailed, detail: "no working directory"))
        }
        return await GitDiffProbe.file(host: state.host, target: state.target, cwd: cwd, path: path)
    }

    /// Any agent's usage (context tokens / rate limit) from the latest snapshot,
    /// with Claude's context window inferred so a fraction is available for both.
    func usage(for ref: PaneRef) -> InventorySnapshot.AgentUsage? {
        state(ref.targetID)?.snapshot?.usage[ref.paneID]?.withInferredWindow()
    }

    /// The selected agent's own process resources, but only when the latest
    /// focused probe was for this exact ref (otherwise nil, never stale).
    func agentResources(for ref: PaneRef) -> AgentResources? {
        focusedAgentRef == ref ? focusedAgentResources : nil
    }

    private func recordHistory(_ hostID: String, _ snapshot: HostResources) {
        var series = resourceHistory[hostID] ?? [:]
        func push(_ key: String, _ value: Double) {
            var points = series[key] ?? []
            points.append(value)
            if points.count > Self.historyCapacity {
                points.removeFirst(points.count - Self.historyCapacity)
            }
            series[key] = points
        }
        let cores = Double(max(snapshot.cores, 1))
        push("host.cpu", min(100, snapshot.load1 / cores * 100))
        push("host.mem", snapshot.memPercent)
        for (name, container) in snapshot.containers {
            // docker's cpuPercent is summed across cores (0…cores*100); scale to
            // a share of the whole host so the sparkline reads 0…100.
            push("container.\(name).cpu", min(100, container.cpuPercent / cores))
            push("container.\(name).mem", container.memPercent)
        }
        for gpu in snapshot.gpus { push("gpu.\(gpu.index)", gpu.utilizationPercent) }
        // Drop series for containers / GPUs that are gone, so stale keys don't
        // accumulate over a long session.
        var live: Set<String> = ["host.cpu", "host.mem"]
        for name in snapshot.containers.keys { live.insert("container.\(name).cpu"); live.insert("container.\(name).mem") }
        for gpu in snapshot.gpus { live.insert("gpu.\(gpu.index)") }
        series = series.filter { live.contains($0.key) }
        resourceHistory[hostID] = series
    }

    // MARK: Session admin (only from the Sessions window; deletes are confirmed)

    /// Returns nil on success (and requests a refresh), or an error string.
    private func adminResult(_ result: Result<Void, RemoteFailure>, targetID: String) -> String? {
        switch result {
        case .success:
            state(targetID)?.refreshRequested = true
            return nil
        case let .failure(failure):
            return "\(failure.kind.rawValue): \(failure.detail)"
        }
    }

    func newSession(_ targetID: String, name: String) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        return adminResult(await TmuxAdmin.newSession(host: s.host, target: s.target, name: name), targetID: targetID)
    }

    func newWindow(_ targetID: String, sessionID: String) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        return adminResult(await TmuxAdmin.newWindow(host: s.host, target: s.target, sessionID: sessionID), targetID: targetID)
    }

    func killSession(_ targetID: String, sessionID: String) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        return adminResult(await TmuxAdmin.killSession(host: s.host, target: s.target, sessionID: sessionID), targetID: targetID)
    }

    func killWindow(_ targetID: String, windowID: String) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        return adminResult(await TmuxAdmin.killWindow(host: s.host, target: s.target, windowID: windowID), targetID: targetID)
    }

    func killPane(_ targetID: String, paneID: String) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        return adminResult(await TmuxAdmin.killPane(host: s.host, target: s.target, paneID: paneID), targetID: targetID)
    }

    /// Sends a prompt to an agent from the command palette: selects and opens
    /// it (so the user sees what was sent), waits for the mirror to connect,
    /// then pastes the text and presses Enter. Returns nil on success, else an
    /// error string. Observe-only targets are refused.
    func sendPrompt(_ ref: PaneRef, _ text: String) async -> String? {
        guard state(ref.targetID)?.target.access.allowsAttach == true else {
            return "This target is observe-only."
        }
        select(ref)
        // Wait up to ~4s for the control-mode mirror to go live.
        for _ in 0 ..< 40 {
            if terminal(for: ref)?.canSend == true { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let terminal = terminal(for: ref), terminal.canSend else {
            return "The agent isn't connected yet. Try again in a moment."
        }
        return terminal.send(text, submit: true) ? nil : "Couldn't send input to this pane."
    }

    // MARK: Agent launch (only from the Sessions window)

    func agentConfigDirs(_ targetID: String) async -> Result<[AgentConfigDir], RemoteFailure> {
        guard let s = state(targetID) else { return .failure(RemoteFailure(.remoteCommandFailed, detail: "unknown target")) }
        return await AgentSessionProbe.configDirs(host: s.host, target: s.target)
    }

    func agentSessions(_ targetID: String, _ dir: AgentConfigDir) async -> Result<[AgentSessionInfo], RemoteFailure> {
        guard let s = state(targetID) else { return .failure(RemoteFailure(.remoteCommandFailed, detail: "unknown target")) }
        return await AgentSessionProbe.sessions(host: s.host, target: s.target, configDir: dir)
    }

    /// Starts (or resumes) one agent in its own new tmux session. Returns nil on
    /// success, else an error string. The new agent is shown once it is up.
    func launchAgent(_ targetID: String, kind: AgentKind, configDir: String, cwd: String, resumeID: String?) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        guard let command = AgentCommand.launch(kind: kind, configDir: configDir, resumeID: resumeID) else {
            return "Couldn't build a launch command for this agent."
        }
        let name = uniqueSessionName(targetID, base: SpaceLabel.label(cwd))
        return launched(await AgentLauncher.launchInNewSession(host: s.host, target: s.target, name: name, cwd: cwd, command: command,
                                                               defaultColors: GhosttyRuntime.defaultColors(for: terminalTheme)), targetID: targetID)
    }

    /// Starts (or resumes) one agent in a new window of an existing session.
    func launchAgentInWindow(_ targetID: String, sessionID: String, kind: AgentKind, configDir: String, cwd: String, resumeID: String?) async -> String? {
        guard let s = state(targetID) else { return "unknown target" }
        guard let command = AgentCommand.launch(kind: kind, configDir: configDir, resumeID: resumeID) else {
            return "Couldn't build a launch command for this agent."
        }
        return launched(await AgentLauncher.launchInNewWindow(host: s.host, target: s.target, sessionID: sessionID, cwd: cwd, command: command,
                                                              defaultColors: GhosttyRuntime.defaultColors(for: terminalTheme)), targetID: targetID)
    }

    /// The refresh this asks for finds the new pane, then selects and opens it
    /// as a click would. Of several launched at once, the last is shown.
    private func launched(_ result: Result<String, RemoteFailure>, targetID: String) -> String? {
        if case let .success(paneID) = result { pendingOpen = (targetID, paneID) }
        return adminResult(result.map { _ in () }, targetID: targetID)
    }

    /// Real (non-grouped) sessions on a target, for the launch destination picker.
    func realSessions(_ targetID: String) -> [InventorySnapshot.Session] {
        (state(targetID)?.snapshot?.sessions ?? []).filter { !$0.name.hasPrefix(RemoteCommand.groupedSessionPrefix) }
    }

    /// A tmux-safe session name derived from `base`, made unique against the
    /// sessions already on the target.
    func uniqueSessionName(_ targetID: String, base: String) -> String {
        let cleaned = base.map { ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" }
        var name = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if name.isEmpty { name = "agent" }
        let existing = Set(state(targetID)?.snapshot?.sessions.map(\.name) ?? [])
        guard existing.contains(name) else { return name }
        var n = 2
        while existing.contains("\(name)-\(n)") { n += 1 }
        return "\(name)-\(n)"
    }

    func refresh(_ targetID: String) {
        state(targetID)?.refreshRequested = true
    }

    func refreshAll() {
        targets.forEach { $0.refreshRequested = true }
    }

    private func poll(_ state: TargetState) async {
        while !Task.isCancelled {
            await refreshOnce(state)
            // Wait for the interval, or less if a manual refresh / activity
            // nudge comes in.
            let deadline = ContinuousClock.now + effectiveInterval(state)
            while !Task.isCancelled, ContinuousClock.now < deadline, !state.refreshRequested {
                try? await Task.sleep(for: .milliseconds(250))
            }
            state.refreshRequested = false
        }
    }

    /// The target of the agent the user is currently viewing is polled much
    /// faster, so its idle/working state tracks closely. Everything else stays
    /// on the background interval to keep remote load low; output from any open
    /// mirror still nudges its own target (see `nudge`).
    private func effectiveInterval(_ state: TargetState) -> Duration {
        if state.lastFailure == nil, visibleRefs.contains(where: { $0.targetID == state.id }) {
            return min(TargetState.activeInterval, state.interval)
        }
        return state.interval
    }

    /// An open mirror saw output (the agent is doing something): refresh its
    /// target now so the sidebar flips to working without waiting a full cycle.
    /// Throttled on the terminal side; a no-op while the target is failing.
    func nudge(_ targetID: String) {
        guard let state = state(targetID), state.lastFailure == nil else { return }
        state.refreshRequested = true
    }

    private func refreshOnce(_ state: TargetState) async {
        state.isRefreshing = true
        state.lastAttempt = Date()
        let watched = Set(visibleRefs.filter { $0.targetID == state.id }).union(autoMode.enabledRefs.filter { $0.targetID == state.id })
        var approvalAgents: [String: AgentApproval.Agent] = [:]
        for ref in watched {
            if let detection = state.detections[ref.paneID], detection.kind.supportsApproval,
               let pid = detection.pid, let ticks = detection.startTicks {
                approvalAgents[ref.paneID] = AgentApproval.Agent(pid: pid, startTicks: ticks)
            }
        }
        let host = state.host
        let rules = terminalWatches(in: state)
        let result = await TargetProbe.run(host: host, target: state.target, approvalAgents: approvalAgents,
                                           terminalRules: rules.map(\.watch))
        state.isRefreshing = false
        guard !Task.isCancelled, state.host.sshDestination == host.sshDestination else { return }
        switch result {
        case .success(var snapshot):
            let previous = ActivityPollBaseline(
                snapshot: state.snapshot, detections: state.detections, observedAt: state.lastSuccess,
                failure: state.lastFailure?.kind, done: donePanes(in: state)
            )
            let previousServer = previous.snapshot?.server
            if previousServer != snapshot.server {
                state.faultTracker = FaultTracker()
                stopNudges(on: state.id)
            }
            snapshot.retainProgressIdentity(from: state.snapshot)
            for job in snapshot.progress.values {
                guard let reported = job.reportedPane, let actual = job.pane, reported != actual else { continue }
                let old = state.snapshot?.progress[job.id]
                if old?.runID == job.runID, old?.pane == actual, old?.reportedPane == reported { continue }
                CommandLog.log("progress", state.id, "job=\(job.id) reported-pane=\(reported) resolved-pane=\(actual) thread=\(job.codexThreadID ?? "unknown")")
            }
            state.snapshot = snapshot
            state.snapshotDestination = host.sshDestination
            let observedAt = Date()
            state.lastSuccess = observedAt
            state.lastFailure = nil
            if terminals.keys.contains(where: { $0.targetID == state.id }),
               codexAccountsByTarget[state.id] == nil || linkGroupsByTarget[state.id] == nil,
               Date().timeIntervalSince(accountLinksAttempted[state.id] ?? .distantPast) >= 15 {
                refreshLinks(state.id)
            }
            state.detections = AgentDetector.detect(snapshot)
            let textEvents = observeTerminalRules(rules, in: state, results: snapshot.terminalRuleMatches)
            let newActivities = Self.resolveActivities(snapshot: snapshot, detections: state.detections)
            noteActivitySince(state, old: state.activities, new: newActivities)
            // A fault only describes an agent that is not busy: a working or
            // waiting agent has moved past it.
            let newFaults = snapshot.faults.filter { pane, _ in
                let activity = newActivities[pane] ?? .unknown
                return activity != .working && !activity.needsAttention
            }
            reconcileReviewMarks(state, activities: newActivities, faults: newFaults)
            let finished = noteActivityTransitions(state, old: state.activities, new: newActivities,
                                                   faults: newFaults, textEvents: textEvents)
            logActivityChanges(state, previous: previous, snapshot: snapshot, observedAt: observedAt,
                               activities: newActivities, faults: newFaults, finished: finished)
            state.activities = newActivities
            state.faults = newFaults
            // Let the mirror forward mouse reports only while a live agent holds
            // the pane; a killed/terminated agent drops to a shell and mouse is
            // stripped so pointer events are not typed into it as commands.
            for (ref, terminal) in terminals where ref.targetID == state.id {
                terminal.setMouseForwardingAllowed(state.detections[ref.paneID]?.kind.isAgent ?? false)
            }
            state.interval = TargetState.baseInterval
            if previousServer != snapshot.server {
                invalidateTerminals(of: state)
            }
            closeOrphanedMirrors(state)
            autoMode.reconcile(state, probedAgents: approvalAgents, model: self)
            await releaseOrphansOnce(state)
            if let pending = pendingOpen, pending.targetID == state.id,
               snapshot.pane(pending.paneID) != nil, let ref = state.ref(for: pending.paneID)
            {
                pendingOpen = nil
                select(ref)
            }
            if !pendingTiles.isEmpty {
                let refs = pendingTiles.compactMap { pending -> PaneRef? in
                    guard let state = self.state(pending.targetID), state.snapshot?.pane(pending.paneID) != nil else { return nil }
                    return state.ref(for: pending.paneID)
                }
                if refs.count == pendingTiles.count {
                    pendingTiles = []
                    show(Set(refs), sidebarOrder: refs)
                }
            }
        case let .failure(failure):
            if state.lastFailure?.kind != failure.kind {
                CommandLog.activity(state.id, "event=poll-failed kind=\(failure.kind.rawValue)")
            }
            state.lastFailure = failure
            state.terminalRuleStates.removeAll()
            autoMode.pause(state.id)
            stopNudges(on: state.id)
            let doubled = state.interval * 2
            state.interval = doubled > TargetState.maxInterval ? TargetState.maxInterval : doubled
        }
    }

    /// After a crash or lost connection, tagged clients of earlier views stay
    /// attached (docker exec keeps them alive). Release them once per run,
    /// keeping the views that are open now. Only clients carrying the
    /// AgentMux tag are touched.
    private func releaseOrphansOnce(_ state: TargetState) async {
        guard state.target.access.allowsAttach, !releasedOrphans.contains(state.id),
              let context = try? state.target.executionContext() else { return }
        releasedOrphans.insert(state.id)
        let live = terminals.values.filter { $0.ref.targetID == state.id }.map(\.clientTag)
        _ = await ClientRelease.release(host: state.host, context: context, options: SSHOptions(), tags: [], keeping: live)
        // We no longer set `destroy-unattached` (it crashes tmux on abrupt
        // teardown), so reap grouped mirror sessions a crashed instance left
        // behind — now unattached after ClientRelease, killed safely here.
        await PaneMirror.reapOrphanGroupedSessions(prefix: RemoteCommand.groupedSessionPrefix + ClientRelease.ownerPrefix, host: state.host, target: state.target)
    }

    /// Closes a mirror once its pane no longer belongs to any real (non-grouped)
    /// session — i.e. the user killed their session and only our own grouped
    /// mirror session was keeping that window (and its agent) alive. Closing the
    /// mirror destroys the grouped session, so the window dies as the user
    /// intended and the ghost leaves the UI. A grouped session always coexists
    /// with its real session while open, so this never fires on a live view.
    private func closeOrphanedMirrors(_ state: TargetState) {
        guard let snapshot = state.snapshot else { return }
        for ref in Array(terminals.keys) where ref.targetID == state.id {
            if !snapshot.hasRealSession(ref.paneID) {
                closeTerminal(ref)
                if selection == ref { selection = nil }
            }
        }
    }

    /// A restarted tmux server reuses pane ids; views of the old generation
    /// must not keep sending input.
    private func invalidateTerminals(of state: TargetState) {
        for (ref, terminal) in terminals where ref.targetID == state.id {
            if ref.serverPID != state.snapshot?.server?.pid || ref.serverStart != state.snapshot?.server?.startTime {
                terminal.markStale(reason: "tmux server changed")
            }
        }
    }

    // MARK: Activity & notifications

    /// Resolves each agent pane's activity from the snapshot's log/screen
    /// signals. Shared by the sidebar and by notification transitions.
    static func resolveActivities(snapshot: InventorySnapshot, detections: [String: AgentDetection]) -> [String: AgentActivity] {
        var result: [String: AgentActivity] = [:]
        for (paneID, detection) in detections where detection.kind.isAgent {
            result[paneID] = ActivityDetector.observe(pane: paneID, agent: detection, in: snapshot).activity
        }
        return result
    }

    private struct ActivityPollBaseline {
        let snapshot: InventorySnapshot?
        let detections: [String: AgentDetection]
        let observedAt: Date?
        let failure: RemoteFailureKind?
        let done: Set<PaneRef>
    }

    private func donePanes(in state: TargetState) -> Set<PaneRef> {
        inbox.unreadFinished.union(reviewMarks).filter { ref in
            guard state.ref(for: ref.paneID) == ref, state.faults[ref.paneID] == nil,
                  state.snapshot?.hasRealSession(ref.paneID) == true, let activity = state.activities[ref.paneID]
            else { return false }
            return isDone(ref, activity)
        }
    }

    private func logActivityChanges(_ state: TargetState, previous: ActivityPollBaseline, snapshot: InventorySnapshot,
                                    observedAt: Date, activities: [String: AgentActivity], faults: [String: AgentFault],
                                    finished: [String: InboxItem]) {
        let priorPoll = previous.observedAt?.ISO8601Format(.init(includingFractionalSeconds: true)) ?? "-"
        if let failure = previous.failure {
            CommandLog.activity(state.id, "event=poll-recovered previous-poll=\(priorPoll) from=\(failure.rawValue)", at: observedAt)
        }
        for (paneID, activity) in activities {
            guard let ref = state.ref(for: paneID), let agent = state.detections[paneID] else { continue }
            let wasDone = previous.done.contains(ref)
            let done = faults[paneID] == nil && snapshot.hasRealSession(paneID) && isDone(ref, activity)
            let item = finished[paneID]
            guard state.activities[paneID] != activity || done != wasDone || item != nil else { continue }

            let before: String
            if let old = previous.snapshot, let oldAgent = previous.detections[paneID], state.activities[paneID] != nil {
                before = ActivityDetector.diagnosticDescription(pane: paneID, agent: oldAgent, in: old)
            } else {
                before = "-"
            }
            let after = ActivityDetector.diagnosticDescription(pane: paneID, agent: agent, in: snapshot)
            var fields = [
                "pane=\(paneID)", "previous-poll=\(priorPoll)", "before={\(before)}", "after={\(after)}",
                "fault=\(state.faults[paneID]?.scenario.rawValue ?? "-")->\(faults[paneID]?.scenario.rawValue ?? "-")",
                "done=\(wasDone)->\(done)",
            ]
            if let item {
                fields.append("finished-inbox=\(item.id) unread=\(!item.isRead)")
            } else if done, !wasDone {
                let source = inbox.unreadFinished.contains(ref) ? "existing-inbox" : "manual-mark"
                fields.append("done-from=\(source)")
            }
            CommandLog.activity(state.id, fields.joined(separator: " "), at: observedAt)
        }
    }

    /// Reports newly completed turns and agents that need input or hit a fault.
    /// Codex completion comes from the same live conversation's rollout, even
    /// when the whole turn ran between two refreshes.
    private func noteActivityTransitions(_ state: TargetState, old: [String: AgentActivity],
                                         new: [String: AgentActivity], faults: [String: AgentFault],
                                         textEvents: TerminalRuleEvents) -> [String: InboxItem] {
        let first = old.isEmpty
        let started = state.faultTracker.update(faults, now: Date(), report: !first)
        let codexFinished = state.snapshot.map {
            state.codexCompletions.update(snapshot: $0, detections: state.detections)
        } ?? []
        reconcilePendingNudges(state, faults: faults)
        defer { scheduleDefaultNudges(state, faults: faults) }
        var finished: [String: InboxItem] = [:]
        for (paneID, now) in new {
            let before = old[paneID]
            let completed = state.detections[paneID]?.kind == .codex
                ? codexFinished.contains(paneID)
                : before == .working && now == .idle
            if completed, !now.needsAttention, faults[paneID] == nil {
                finished[paneID] = post(.finished, state, paneID)
            } else if let before, !before.needsAttention, now.needsAttention {
                post(.needsInput, state, paneID)
            }
        }
        guard !first else { return finished }
        for (paneID, fault) in started {
            let notify = state.ref(for: paneID).flatMap { legacyRule(for: $0, scenario: fault.scenario) }
                .map { $0.enabled && $0.action == .notify } ?? false
            let matched = textEvents.notices[paneID].map(Self.ruleNotice)
            switch fault.kind {
            case .usageLimit:
                post(.usageLimit, state, paneID, detail: [usageDetail(fault), matched].compactMap { $0 }.joined(separator: " · "),
                     forceBanner: notify || matched != nil)
            case .error:
                let retry = scheduleNudge(state, paneID: paneID, fault: fault)
                post(.error, state, paneID, detail: [fault.summary, matched, retry].compactMap { $0 }.joined(separator: " · "),
                     forceBanner: notify || matched != nil)
            }
        }
        for (paneID, texts) in textEvents.notices where started[paneID] == nil {
            post(.automationMatched, state, paneID, detail: Self.ruleNotice(texts), forceBanner: true)
        }
        for (paneID, ruleIDs) in textEvents.sends where started[paneID] == nil {
            _ = scheduleRuleNudge(state, paneID: paneID, ruleIDs: ruleIDs, fault: faults[paneID])
        }
        return finished
    }

    /// "5-hour limit · resets 4:00 PM"
    private func usageDetail(_ fault: AgentFault) -> String {
        guard let resetsAt = fault.resetsAt else { return fault.summary }
        let date = Date(timeIntervalSince1970: TimeInterval(resetsAt))
        let style: Date.FormatStyle = Calendar.current.isDateInToday(date)
            ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute()
        return "\(fault.summary) · resets \(date.formatted(style))"
    }

    /// Adds an inbox item for `paneID`; it arrives already read, and without
    /// a banner, when the agent is on screen. An auto-continue is a log entry
    /// next to its error, so it arrives read too.
    @discardableResult
    private func post(_ kind: InboxItem.Kind, _ state: TargetState, _ paneID: String, detail: String? = nil,
                      banner: Bool = true, forceBanner: Bool = false) -> InboxItem? {
        guard let ref = state.ref(for: paneID) else { return nil }
        let viewed = isOnScreen(ref)
        let name = agentEntry(ref).map { customName($0.identityKey) ?? $0.title } ?? agentTitle(state, paneID: paneID)
        let item = InboxItem(kind: kind, ref: ref, agent: name, place: state.device.name, detail: detail,
                             isRead: (viewed && !forceBanner) || kind == .autoContinued)
        inbox.add(item)
        if banner, (!viewed || forceBanner), notificationsEnabled { notifier.notify(item) }
        return item
    }

    // MARK: Updates

    func startUpdateChecks() { updates.start() }

    func checkForUpdates() {
        Task { await updates.check(manual: true) }
    }

    // MARK: Done and seen

    /// Whether `ref` is in a window on screen: not minimized, hidden or
    /// fully covered.
    func isOnScreen(_ ref: PaneRef) -> Bool {
        if poppedOut.contains(ref) { return visiblePopouts.contains(ref) }
        return !visibleMainWindows.isEmpty && visibleRefs.contains(ref)
    }

    /// A main window went on or off screen.
    func setMainWindow(_ id: UUID, visible: Bool) {
        if visible { visibleMainWindows.insert(id) } else { visibleMainWindows.remove(id) }
        markOnScreenSeen()
    }

    /// An agent's own window went on or off screen.
    func setPopout(_ ref: PaneRef, visible: Bool) {
        if visible, poppedOut.contains(ref) { visiblePopouts.insert(ref) } else { visiblePopouts.remove(ref) }
        markOnScreenSeen()
    }

    /// Done while no one was looking, and not busy since.
    func isDone(_ ref: PaneRef, _ activity: AgentActivity) -> Bool {
        let finished = activity != .working && !activity.needsAttention && inbox.unreadFinished.contains(ref)
        let markedForReview = activity == .idle && reviewMarks.contains(ref)
        return finished || markedForReview
    }

    /// Puts an ordinary idle agent back in Done, so it can be reviewed later.
    /// A mark made on the visible agent is protected until that view is left.
    func markDoneForReview(_ ref: PaneRef) {
        guard let agent = agentEntry(ref), agent.activity == .idle, agent.fault == nil, !agent.isDone else { return }
        guard reviewMarks.insert(ref).inserted else { return }
        if isOnScreen(ref) { protectedReviewMarks.insert(ref) }
        saveReviewMarks()
        CommandLog.activity(ref.targetID, "event=manual-done pane=\(ref.paneID) tmux=\(ref.serverPID)/\(ref.serverStart)")
    }

    /// Agents on screen have been seen: their notifications are read and
    /// their banners withdrawn.
    private func markOnScreenSeen() {
        let onScreen = Set(visibleRefs + poppedOut).filter(isOnScreen)
        let protected = protectedReviewMarks.intersection(onScreen)
        let reviewedMarks = onScreen.intersection(reviewMarks).subtracting(protected)
        if !reviewedMarks.isEmpty {
            reviewMarks.subtract(reviewedMarks)
            saveReviewMarks()
        }
        protectedReviewMarks = protected
        let done = onScreen.intersection(inbox.unreadFinished).union(reviewedMarks)
        if !onScreen.isEmpty { notifier.withdraw(inbox.markRead { onScreen.contains($0.ref) }) }
        let held = heldDone.intersection(onScreen).union(done)
        if held != heldDone { heldDone = held }
    }

    /// Clears every agent's done mark without opening them.
    func markAllDoneSeen() {
        notifier.withdraw(inbox.markRead { $0.kind == .finished })
        guard !reviewMarks.isEmpty else { return }
        reviewMarks.removeAll()
        protectedReviewMarks.removeAll()
        saveReviewMarks()
    }

    /// A review mark belongs to one idle process generation. New work, a fault,
    /// a replaced tmux server or a vanished pane makes the old mark obsolete.
    private func reconcileReviewMarks(_ state: TargetState, activities: [String: AgentActivity],
                                      faults: [String: AgentFault]) {
        let stale = reviewMarks.filter { ref in
            guard ref.targetID == state.id else { return false }
            return state.ref(for: ref.paneID) != ref
                || state.detections[ref.paneID]?.kind.isAgent != true
                || activities[ref.paneID] != .idle
                || faults[ref.paneID] != nil
        }
        guard !stale.isEmpty else { return }
        reviewMarks.subtract(stale)
        protectedReviewMarks.subtract(stale)
        saveReviewMarks()
    }

    private func saveReviewMarks() {
        if reviewMarks.isEmpty {
            UserDefaults.standard.removeObject(forKey: "reviewMarks")
        } else if let data = try? JSONEncoder().encode(Array(reviewMarks)) {
            UserDefaults.standard.set(data, forKey: "reviewMarks")
        }
    }

    /// Stamps when each agent's activity changed. On a target's first
    /// refresh there is nothing to compare with, so an agent keeps the stamp
    /// the last run saved if it is still doing the same thing, and has none
    /// otherwise.
    private func noteActivitySince(_ state: TargetState, old: [String: AgentActivity], new: [String: AgentActivity]) {
        let now = Date()
        var current: [PaneRef: AgentActivity] = [:]
        for (paneID, activity) in new {
            guard let ref = state.ref(for: paneID) else { continue }
            current[ref] = activity
            if old.isEmpty {
                activitySince[ref] = savedSince.date(ref, activity)
            } else if old[paneID] != activity {
                activitySince[ref] = now
            }
        }
        for ref in activitySince.keys where ref.targetID == state.id && current[ref] == nil {
            activitySince[ref] = nil
        }
        var stamps: [PaneRef: SavedSince.Stamp] = [:]
        for (ref, activity) in current {
            if let at = activitySince[ref] { stamps[ref] = SavedSince.Stamp(activity: activity.rawValue, at: at) }
        }
        savedSince.replace(target: state.id, with: stamps)
    }

    /// Opens the agent an inbox item is about (if it is still there) and
    /// marks the item read. Also the action of clicking its banner.
    func openInboxItem(_ id: UUID) {
        guard let item = inbox.item(id) else { return }
        markInboxRead(id)
        guard let state = state(item.ref.targetID), state.snapshot?.pane(item.ref.paneID) != nil,
              state.ref(for: item.ref.paneID) == item.ref else { return }
        select(item.ref)
    }

    func markInboxRead(_ id: UUID, _ read: Bool = true) {
        inbox.setRead(id, read)
        if read { notifier.withdraw([id]) }
    }

    func markAllInboxRead() {
        let unread = inbox.items.filter { !$0.isRead }.map(\.id)
        inbox.markAllRead()
        notifier.withdraw(unread)
    }

    func removeInboxItems(_ ids: [UUID]) {
        for id in ids { inbox.remove(id) }
        notifier.withdraw(ids)
    }

    // MARK: Automations

    func recoveryRules(for ref: PaneRef) -> [AgentAutomationRule] {
        guard let agent = state(ref.targetID)?.liveAgent(for: ref) else { return [] }
        return automations.rules(for: ref, agent: agent)
    }

    private func legacyRule(for ref: PaneRef, scenario: AgentFault.Scenario) -> AgentAutomationRule? {
        recoveryRules(for: ref).first { $0.matchText == nil && $0.scenario == scenario }
    }

    func captureAutomationPreview(for ref: PaneRef, agent: LiveAgentIdentity) async -> TerminalRuleProbe.Preview? {
        guard let state = state(ref.targetID), state.liveAgent(for: ref) == agent else { return nil }
        let result = await TerminalRuleProbe.capture(host: state.host, target: state.target, pane: ref.paneID,
                                                     agent: agent.agent, serverPID: ref.serverPID,
                                                     serverStart: ref.serverStart, containerID: agent.containerID)
        guard !Task.isCancelled, targetStates[state.id] === state, state.liveAgent(for: ref) == agent else { return nil }
        return try? result.get()
    }

    func saveRecoveryRule(_ rule: AgentAutomationRule, replacing previousID: String?,
                          for ref: PaneRef, agent: LiveAgentIdentity) {
        guard rule.isValid, let state = state(ref.targetID), state.liveAgent(for: ref) == agent else { return }
        automations.store(rule, replacing: previousID, for: ref, agent: agent)
        if let previousID { state.terminalRuleStates[ref]?[previousID] = nil }
        state.terminalRuleStates[ref]?[rule.id] = nil
        if state.faults[ref.paneID] != nil { cancelNudge(ref) }
        state.refreshRequested = true
    }

    func removeRecoveryRule(_ id: String, for ref: PaneRef, agent: LiveAgentIdentity) {
        guard let state = state(ref.targetID), state.liveAgent(for: ref) == agent else { return }
        automations.remove(id, for: ref, agent: agent)
        state.terminalRuleStates[ref]?[id] = nil
        if state.faults[ref.paneID] != nil { cancelNudge(ref) }
    }

    func resumeAutomaticSending(_ ruleID: String, for ref: PaneRef, agent: LiveAgentIdentity) {
        guard let state = state(ref.targetID), state.liveAgent(for: ref) == agent else { return }
        automations.resume(ruleID, for: ref, agent: agent)
        // A manual resume applies from the next occurrence of this rule.
        if let fault = state.faults[ref.paneID], nudgePlan(state, ref: ref, fault: fault)?.ruleID == ruleID {
            state.faultTracker.abandon(ref.paneID)
        }
    }

    private struct BoundTerminalWatch {
        let ref: PaneRef
        let agent: LiveAgentIdentity
        let rule: AgentAutomationRule
        let watch: TerminalRuleProbe.Watch
    }

    private struct TerminalRuleEvents {
        var notices: [String: [String]] = [:]
        var sends: [String: Set<String>] = [:]
    }

    private func terminalWatches(in state: TargetState) -> [BoundTerminalWatch] {
        var watches: [BoundTerminalWatch] = []
        for pane in state.detections.keys {
            guard let ref = state.ref(for: pane), let agent = state.liveAgent(for: ref) else { continue }
            for rule in automations.rules(for: ref, agent: agent) where rule.enabled && rule.isValid {
                guard let text = rule.matchText else { continue }
                let watch = TerminalRuleProbe.Watch(token: watches.count, pane: pane, text: text)
                watches.append(BoundTerminalWatch(ref: ref, agent: agent, rule: rule, watch: watch))
            }
        }
        return watches
    }

    private func observeTerminalRules(_ watches: [BoundTerminalWatch], in state: TargetState,
                                      results: [Int: Bool]) -> TerminalRuleEvents {
        var next: [PaneRef: [String: Bool]] = [:]
        var events = TerminalRuleEvents()
        for observation in watches {
            let ref = observation.ref
            let rule = observation.rule
            guard state.liveAgent(for: ref) == observation.agent,
                  automations.rules(for: ref, agent: observation.agent).contains(rule),
                  let matched = results[observation.watch.token] else { continue }
            // Seed the first observation silently. Later appearances notify
            // once, after a previously verified absence.
            if matched, state.terminalRuleStates[ref]?[rule.id] == false {
                switch rule.action {
                case .notify: events.notices[ref.paneID, default: []].append(observation.watch.text)
                case .sendMessage: events.sends[ref.paneID, default: []].insert(rule.id)
                }
            }
            next[ref, default: [:]][rule.id] = matched
        }
        state.terminalRuleStates = next
        return events
    }

    private static func ruleNotice(_ texts: [String]) -> String {
        let labels = texts.map { "“\($0.prefix(120))”" }.joined(separator: ", ")
        return "Matched \(labels)"
    }

    /// The default rule applies to verified errors without a matching rule.
    var autoContinueEnabled: Bool { UserDefaults.standard.bool(forKey: "autoContinueEnabled") }
    var autoContinueMessage: String {
        let text = UserDefaults.standard.string(forKey: "autoContinueMessage")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "continue" : text
    }
    var defaultPauseOnRapidRepeat: Bool {
        UserDefaults.standard.object(forKey: AgentAutomations.defaultPausePreference) as? Bool ?? true
    }

    /// Wait before each try. The agent has already retried on its own, so
    /// the first comes soon (long enough to see it coming and cancel), later
    /// ones give the service more time.
    static let nudgeDelays: [Duration] = [.seconds(10), .seconds(60), .seconds(300)]
    /// No try while someone typed into the agent within this long.
    static let nudgeQuietSeconds = 30

    fileprivate struct NudgePlan: Equatable {
        var agent: LiveAgentIdentity
        var message: String
        var ruleID: String
        var pauseOnRapidRepeat: Bool
        var matchText: String?

        var isDefault: Bool { ruleID == AgentAutomations.defaultRuleID }
    }

    /// A try waiting to be sent, shown as a filling ring with Send Now / Cancel.
    struct PendingNudge: Equatable {
        fileprivate let id = UUID()
        var start: Date
        var fireAt: Date
        var attempt: Int
        var fault: AgentFault?
        fileprivate var plan: NudgePlan
    }

    private(set) var pendingNudges: [PaneRef: PendingNudge] = [:]
    /// A scheduled or in-flight try per agent; at most one at a time.
    @ObservationIgnored private var nudgeTasks: [PaneRef: (id: UUID, task: Task<Void, Never>)] = [:]

    private func textRulePlan(_ state: TargetState, ref: PaneRef, matching ruleIDs: Set<String>) -> NudgePlan? {
        guard let agent = state.liveAgent(for: ref) else { return nil }
        let observed = state.terminalRuleStates[ref] ?? [:]
        let rules = automations.rules(for: ref, agent: agent).filter {
            $0.matchText != nil && $0.enabled && $0.isValid && ruleIDs.contains($0.id) && observed[$0.id] == true
        }
        guard !rules.contains(where: { $0.action == .notify }), let rule = rules.last,
              let message = rule.messageToSend(after: nil) else { return nil }
        return NudgePlan(agent: agent, message: message, ruleID: rule.id,
                         pauseOnRapidRepeat: rule.pauseOnRapidRepeat, matchText: rule.matchText)
    }

    private func nudgePlan(_ state: TargetState, ref: PaneRef, fault: AgentFault) -> NudgePlan? {
        guard let agent = state.liveAgent(for: ref) else { return nil }
        let textRules = automations.rules(for: ref, agent: agent).filter { $0.matchText != nil && $0.enabled && $0.isValid }
        let observed = state.terminalRuleStates[ref] ?? [:]
        // Wait for fresh observations before deciding that the default applies.
        guard textRules.allSatisfy({ observed[$0.id] != nil }) else { return nil }
        let matched = textRules.filter { observed[$0.id] == true }
        if matched.contains(where: { $0.action == .notify }) { return nil }
        if let plan = textRulePlan(state, ref: ref, matching: Set(matched.map(\.id))) { return plan }
        guard fault.isRetryable, fault.scenario.allowsMessage else { return nil }
        if let rule = legacyRule(for: ref, scenario: fault.scenario) {
            guard let message = rule.messageToSend(after: fault) else { return nil }
            return NudgePlan(agent: agent, message: message, ruleID: rule.id,
                             pauseOnRapidRepeat: rule.pauseOnRapidRepeat, matchText: rule.matchText)
        }
        guard autoContinueEnabled, let message = AgentNudge.validatedMessage(autoContinueMessage) else { return nil }
        return NudgePlan(agent: agent, message: message, ruleID: AgentAutomations.defaultRuleID,
                         pauseOnRapidRepeat: defaultPauseOnRapidRepeat, matchText: nil)
    }

    /// Cancel old countdowns before considering new stops in this snapshot.
    private func reconcilePendingNudges(_ state: TargetState, faults: [String: AgentFault]) {
        for (ref, pending) in pendingNudges where ref.targetID == state.id {
            let conditionStillMatches: Bool
            if let fault = pending.fault, let current = faults[ref.paneID], current.isSameOccurrence(as: fault) {
                conditionStillMatches = nudgePlan(state, ref: ref, fault: current) == pending.plan
            } else if pending.fault == nil, state.terminalRuleStates[ref]?[pending.plan.ruleID] == true {
                conditionStillMatches = textRulePlan(state, ref: ref, matching: Set([pending.plan.ruleID])) == pending.plan
            } else {
                conditionStillMatches = false
            }
            if conditionStillMatches,
               !pending.plan.pauseOnRapidRepeat ||
                !automations.retryState(for: ref, agent: pending.plan.agent).isPaused(pending.plan.ruleID) { continue }
            stopNudge(ref)
        }
    }

    private func scheduleDefaultNudges(_ state: TargetState, faults: [String: AgentFault]) {
        // Only the legacy default applies to faults already on screen. A
        // newly added per-agent rule starts with the next matching occurrence.
        for (paneID, fault) in faults where !state.faultTracker.isHandled(paneID) {
            guard let ref = state.ref(for: paneID), nudgeTasks[ref] == nil,
                  let plan = nudgePlan(state, ref: ref, fault: fault), plan.isDefault else { continue }
            _ = scheduleNudge(state, paneID: paneID, fault: fault, newStop: false)
        }
    }

    /// Schedules the next try for an agent stopped by `fault`, when allowed.
    /// Returns what the error notification should say about it ("continuing
    /// in 10 s"), or nil when nothing is scheduled.
    private func scheduleNudge(_ state: TargetState, paneID: String, fault: AgentFault,
                               newStop: Bool = true) -> String? {
        guard let ref = state.ref(for: paneID), let plan = nudgePlan(state, ref: ref, fault: fault) else { return nil }
        return scheduleNudge(state, paneID: paneID, ref: ref, fault: fault, plan: plan, newOccurrence: newStop)
    }

    private func scheduleRuleNudge(_ state: TargetState, paneID: String, ruleIDs: Set<String>,
                                   fault: AgentFault?) -> String? {
        guard let ref = state.ref(for: paneID),
              let plan = textRulePlan(state, ref: ref, matching: ruleIDs) else { return nil }
        return scheduleNudge(state, paneID: paneID, ref: ref, fault: fault, plan: plan, newOccurrence: true)
    }

    private func scheduleNudge(_ state: TargetState, paneID: String, ref: PaneRef, fault: AgentFault?,
                               plan: NudgePlan, newOccurrence: Bool) -> String? {
        // An in-flight send has no verdict yet. Its completion can check a
        // newer condition observed while waiting for the result.
        guard nudgeTasks[ref] == nil || pendingNudges[ref] != nil else { return nil }
        let now = Date()
        var retry = automations.retryState(for: ref, agent: plan.agent)
        if newOccurrence,
           retry.pauseIfRepeated(plan.ruleID, enabled: plan.pauseOnRapidRepeat, at: now) {
            automations.storeRetryState(retry, for: ref, agent: plan.agent)
            if pendingNudges[ref]?.plan == plan { stopNudge(ref) }
            post(.gaveUp, state, paneID, detail: "\(AgentAutomations.rapidRepeatDetail) Resume the rule in Automation.")
            return nil
        }
        guard !plan.pauseOnRapidRepeat || !retry.isPaused(plan.ruleID),
              nudgeTasks[ref] == nil, fault == nil || !state.faultTracker.isHandled(paneID) else { return nil }
        guard let attempt = retry.nextSendNumber(at: now) else {
            reportSendLimit(state, paneID: paneID, abandonFault: fault != nil)
            return nil
        }
        let delay = Self.nudgeDelays[min(attempt, Self.nudgeDelays.count) - 1]
        startNudge(state, ref: ref, fault: fault, plan: plan, attempt: attempt, after: delay)
        return "sending in \(Self.short(delay))"
    }

    private func reportSendLimit(_ state: TargetState, paneID: String, abandonFault: Bool) {
        if abandonFault { state.faultTracker.abandon(paneID) }
        post(.gaveUp, state, paneID,
             detail: "Automatic send limit reached (\(AutomationRetryState.sendLimit) per \(AutomationRetryState.sendWindowMinutes) minutes).")
    }

    private func startNudge(_ state: TargetState, ref: PaneRef, fault: AgentFault?, plan: NudgePlan,
                            attempt: Int, after delay: Duration) {
        stopNudge(ref)
        let now = Date()
        let pending = PendingNudge(start: now, fireAt: now.addingTimeInterval(TimeInterval(delay.components.seconds)),
                                   attempt: attempt, fault: fault, plan: plan)
        if delay > .zero { pendingNudges[ref] = pending }
        nudgeTasks[ref] = (pending.id, Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.nudge(state, ref: ref, pending: pending)
        })
    }

    /// Sends the waiting try for `ref` right away.
    func sendNudgeNow(_ ref: PaneRef) {
        guard let pending = pendingNudges[ref], let state = state(ref.targetID) else { return }
        startNudge(state, ref: ref, fault: pending.fault, plan: pending.plan, attempt: pending.attempt, after: .zero)
    }

    /// Cancels the waiting try for `ref`; no more tries during this fault.
    func cancelNudge(_ ref: PaneRef) {
        let hadFault = pendingNudges[ref]?.fault != nil
        stopNudge(ref)
        if hadFault { state(ref.targetID)?.faultTracker.abandon(ref.paneID) }
    }

    private func stopNudge(_ ref: PaneRef) {
        nudgeTasks.removeValue(forKey: ref)?.task.cancel()
        pendingNudges[ref] = nil
    }

    private func stopNudges(on targetID: String) {
        for ref in nudgeTasks.keys.filter({ $0.targetID == targetID }) { stopNudge(ref) }
    }

    /// Types the message into the agent if it is still stopped on the same
    /// fault or literal rule, nobody is typing to it, and the rule is still on. Its task
    /// stays registered until the send is done, so a refresh in the meantime
    /// does not schedule a second one.
    private func nudge(_ state: TargetState, ref: PaneRef, pending: PendingNudge) async {
        guard nudgeTasks[ref]?.id == pending.id else { return }
        let paneID = ref.paneID
        let fault = pending.fault
        let plan = pending.plan
        let attempt = pending.attempt
        pendingNudges[ref] = nil
        guard targetStates[state.id] === state, let kind = AgentKind(rawValue: plan.agent.kind) else {
            nudgeTasks[ref] = nil
            return
        }
        let conditionStillMatches: Bool
        if let fault, let current = state.faults[paneID], current.isSameOccurrence(as: fault) {
            conditionStillMatches = nudgePlan(state, ref: ref, fault: current) == plan
        } else if fault == nil, state.terminalRuleStates[ref]?[plan.ruleID] == true {
            conditionStillMatches = textRulePlan(state, ref: ref, matching: Set([plan.ruleID])) == plan
        } else {
            conditionStillMatches = false
        }
        guard conditionStillMatches else {
            nudgeTasks[ref] = nil
            return
        }
        if let typed = terminals[ref]?.lastInputAt, Date().timeIntervalSince(typed) < Double(Self.nudgeQuietSeconds) {
            CommandLog.activity(state.id, "pane=\(paneID) event=auto-send-deferred reason=local-input")
            startNudge(state, ref: ref, fault: fault, plan: plan, attempt: attempt, after: .seconds(Self.nudgeQuietSeconds))
            return
        }
        var retry = automations.retryState(for: ref, agent: plan.agent)
        guard !plan.pauseOnRapidRepeat || !retry.isPaused(plan.ruleID) else {
            nudgeTasks[ref] = nil
            return
        }
        guard let reservation = retry.reserve(ruleID: plan.ruleID, at: Date()) else {
            nudgeTasks[ref] = nil
            reportSendLimit(state, paneID: paneID, abandonFault: fault != nil)
            return
        }
        automations.storeRetryState(retry, for: ref, agent: plan.agent)
        let expected = AgentNudge.ExpectedStop(agent: plan.agent.agent, kind: kind, serverPID: ref.serverPID,
                                               serverStart: ref.serverStart, containerID: plan.agent.containerID,
                                               scenario: fault?.scenario, matchText: plan.matchText,
                                               waitingForBackgroundAgents: fault?.waitingForBackgroundAgents == true)
        let result = await AgentNudge.send(plan.message, host: state.host, target: state.target, paneID: paneID,
                                           expected: expected, quietSeconds: Self.nudgeQuietSeconds,
                                           mirrorTag: terminals[ref]?.clientTag)
        let outcome = (try? result.get())?.rawValue ?? "remote-failure"
        CommandLog.activity(state.id, "pane=\(paneID) event=auto-send attempt=\(attempt) outcome=\(outcome)")
        // Account for a possible send even if a refresh or edit cancelled
        // this task while the remote command was running.
        let saved = automations.retryState(for: ref, agent: plan.agent)
        retry = saved
        let mayHaveSubmitted = (try? result.get()).map { $0 == .sent } ?? true
        retry.finish(reservation, mayHaveSubmitted: mayHaveSubmitted, at: Date())
        if retry != saved { automations.storeRetryState(retry, for: ref, agent: plan.agent) }
        guard nudgeTasks[ref]?.id == pending.id else { return }
        let latest = state.faults[paneID]
        let sameAgent = state.liveAgent(for: ref) == plan.agent
        let sameFault = fault.map { latest?.isSameOccurrence(as: $0) == true } ?? false
        let sameRule = fault == nil && state.terminalRuleStates[ref]?[plan.ruleID] == true
        let sameStop = sameAgent && (sameFault || sameRule)
        nudgeTasks[ref] = nil
        switch result {
        case .success(.sent):
            if sameStop, fault != nil { state.faultTracker.noteNudge(paneID, at: Date()) }
            post(.autoContinued, state, paneID,
                 detail: "Sent “\(plan.message)” · try \(reservation.number) of \(AutomationRetryState.sendLimit)", banner: false)
            if fault != nil, let latest, sameAgent, !sameStop {
                _ = scheduleNudge(state, paneID: paneID, fault: latest)
            }
            state.refreshRequested = true
        case .success(.busy):
            if sameStop {
                startNudge(state, ref: ref, fault: fault, plan: plan, attempt: attempt, after: .seconds(Self.nudgeQuietSeconds))
            }
        case .success(.gone), .success(.changed):
            if sameStop, fault != nil { state.faultTracker.abandon(paneID) }
            state.refreshRequested = true
        case .success(.draft):
            if sameStop, fault != nil { state.faultTracker.abandon(paneID) }
            post(.gaveUp, state, paneID, detail: "Not sent: its prompt holds unsent text")
        case let .failure(failure):
            if sameStop, fault != nil { state.faultTracker.abandon(paneID) }
            post(.gaveUp, state, paneID, detail: "Could not send: \(failure.detail.isEmpty ? failure.kind.rawValue : failure.detail)")
        }
    }

    private static func short(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min"
    }

    func requestNotificationAuthorization() {
        if notificationsEnabled { notifier.requestAuthorizationIfNeeded() }
    }

    /// Moves the selection to the next (`delta` = 1) or previous agent in the
    /// current scope, wrapping around, and opens it like a click would. With
    /// several agents shown, it moves focus between their tiles instead.
    func selectAdjacentAgent(_ delta: Int) {
        if isTiled {
            let index = selection.flatMap { tiles.firstIndex(of: $0) } ?? 0
            selection = tiles[(index + delta + tiles.count) % tiles.count]
            return
        }
        let refs = agentEntries.map(\.ref)
        guard !refs.isEmpty else { return }
        if let current = selection, let index = refs.firstIndex(of: current) {
            select(refs[(index + delta + refs.count) % refs.count])
        } else {
            select(delta >= 0 ? refs[0] : refs[refs.count - 1])
        }
    }

    private func agentTitle(_ state: TargetState, paneID: String) -> String {
        guard let snapshot = state.snapshot, let pane = snapshot.pane(paneID) else { return paneID }
        let kind = state.detections[paneID]?.kind ?? .none
        return AgentTitle.from(paneTitle: pane.title, kind: kind) ?? SpaceLabel.label(pane.currentPath)
    }

    // MARK: Derived data

    func state(_ targetID: String) -> TargetState? {
        targetStates[targetID]
    }

    /// `session:window.pane` using the first membership.
    func location(of paneID: String, in snapshot: InventorySnapshot) -> String {
        guard let row = snapshot.primaryMembership(of: paneID) else { return paneID }
        let session = snapshot.sessions.first { $0.id == row.sessionID }?.name ?? row.sessionID
        return "\(session):\(row.windowIndex).\(row.paneIndex)"
    }

    // MARK: Selection and terminals

    /// How many mirrors stay open at once. Open mirrors are live control-mode
    /// connections to a shared, often loaded server, so the least-recently
    /// viewed ones are closed rather than accumulating without bound.
    static let maxOpenTerminals = 4

    /// Most-recently viewed first; drives eviction.
    private var recentlyViewed: [PaneRef] = []

    /// Selecting a pane on an attachable target opens its mirror at once;
    /// mirroring changes nothing shared in tmux. A pane already in the tiles
    /// just takes focus.
    func select(_ ref: PaneRef) {
        selection = ref
        open([ref])
        applyVisibility()
    }

    /// Shows the sidebar's selection: one row fills the detail area, several
    /// are tiled. Tiles keep their places; new ones join at the end in sidebar
    /// order and the last of them takes focus. Past `TileLayout.maxTiles` the
    /// extra rows are left out.
    func show(_ refs: Set<PaneRef>, sidebarOrder: [PaneRef]) {
        guard refs.count > 1 else {
            if let ref = refs.first {
                tiles = []
                select(ref)
            } else {
                selection = nil
            }
            return
        }
        var next = tiles.filter(refs.contains)
        if next.isEmpty, let selection, refs.contains(selection) { next = [selection] }
        let added = sidebarOrder.filter { refs.contains($0) && !next.contains($0) }
        next += added
        next = Array(next.prefix(TileLayout.maxTiles))
        let focus = added.last(where: next.contains) ?? selection.flatMap { next.contains($0) ? $0 : nil } ?? next[0]
        tiles = next.count > 1 ? next : []
        selection = focus
        open(next)
        applyVisibility()
    }

    /// The agents in the detail area right now (all tiles, or the zoomed or
    /// single one).
    var visibleRefs: [PaneRef] {
        if isTiled, !isZoomed { return tiles }
        return selection.map { [$0] } ?? []
    }

    var isTiled: Bool { tiles.count > 1 }

    /// A tile's surface took keyboard focus (the user clicked into it).
    func focusTile(_ ref: PaneRef) {
        guard tiles.contains(ref), selection != ref else { return }
        selection = ref
    }

    /// Takes a tile out of the view; its mirror stays open like any recently
    /// viewed one. The last remaining tile fills the area again.
    func removeTile(_ ref: PaneRef) {
        guard let index = tiles.firstIndex(of: ref) else { return }
        var next = tiles
        next.remove(at: index)
        let focus = selection == ref ? next[min(index, next.count - 1)] : selection
        tiles = next.count > 1 ? next : []
        if tiles.isEmpty { isZoomed = false }
        selection = focus
        applyVisibility()
    }

    /// Swaps two tiles' places (a header dragged onto another tile).
    func swapTiles(_ a: PaneRef, _ b: PaneRef) {
        guard let i = tiles.firstIndex(of: a), let j = tiles.firstIndex(of: b), i != j else { return }
        tiles.swapAt(i, j)
    }

    func toggleZoom() {
        guard isTiled else { return }
        isZoomed.toggle()
        applyVisibility()
    }

    /// Closes the view of `ref` from its Actions menu: a tile leaves the
    /// tiles; a single view returns to the dashboard.
    func closeView(_ ref: PaneRef) {
        if tiles.contains(ref) { removeTile(ref) } else if selection == ref { selection = nil }
        closeTerminal(ref)
    }

    /// Opens the mirrors of `refs` on attachable targets and marks them
    /// recently viewed.
    private func open(_ refs: [PaneRef]) {
        for ref in refs.reversed() where state(ref.targetID)?.target.access.allowsAttach == true {
            if terminals[ref] == nil { openTerminal(ref) }
            recentlyViewed.removeAll { $0 == ref }
            recentlyViewed.insert(ref, at: 0)
        }
        evictStaleTerminals()
    }

    /// Shows, and opens input to, exactly the mirrors on screen in the detail
    /// area, and gives the selected one keyboard focus. Mirrors in their own
    /// window are left alone.
    private func applyVisibility() {
        let shown = Set(visibleRefs)
        for terminal in terminals.values where !poppedOut.contains(terminal.ref) {
            terminal.setVisible(shown.contains(terminal.ref))
        }
        if let selection, !poppedOut.contains(selection) { terminals[selection]?.focus() }
        markOnScreenSeen()
    }

    /// Closes mirrors beyond the cap, oldest first, never one on screen or
    /// one shown in its own window.
    private func evictStaleTerminals() {
        while terminals.count > Self.maxOpenTerminals,
              let victim = recentlyViewed.last(where: {
                  $0 != selection && !tiles.contains($0) && !poppedOut.contains($0) && terminals[$0] != nil
              })
        {
            recentlyViewed.removeAll { $0 == victim }
            closeTerminal(victim)
        }
    }

    /// Moves the selected agent's mirror into its own window. The mirror itself
    /// is unchanged; only which window renders its surface moves.
    func popOut(_ ref: PaneRef) {
        guard state(ref.targetID)?.target.access.allowsAttach == true else { return }
        if terminals[ref] == nil { openTerminal(ref) }
        poppedOut.insert(ref)
        terminals[ref]?.setActive(true)
        // A tile moving to its own window leaves the tiles.
        removeTile(ref)
    }

    /// The window closed: the mirror returns to the main detail pane.
    func returnFromWindow(_ ref: PaneRef) {
        poppedOut.remove(ref)
        visiblePopouts.remove(ref)
        applyVisibility()
    }

    func terminal(for ref: PaneRef) -> PaneTerminal? {
        terminals[ref]
    }

    var hasOpenTerminals: Bool { !terminals.isEmpty }

    func openTerminal(_ ref: PaneRef) {
        // Group the mirror onto the pane's REAL session, never a leftover
        // "agentmux-…" grouped mirror. `list-panes -a` orders rows by session
        // name, so a grouped mirror (which sorts before real names) would be
        // `memberships.first`; grouping a new mirror onto it orphans the view
        // when that mirror is reaped. `primaryMembership` prefers the real one.
        guard terminals[ref] == nil, let state = state(ref.targetID),
              let sessionID = state.snapshot?.primaryMembership(of: ref.paneID)?.sessionID
        else { return }
        do {
            let terminal = try PaneTerminal(ref: ref, sessionID: sessionID, host: state.host, target: state.target, theme: terminalTheme)
            terminal.onActivity = { [weak self] in self?.nudge(ref.targetID) }
            terminal.onPreviewRequest = { [weak self] raw in self?.previewFromTerminal(raw, ref: ref) }
            terminal.onFontSizeChanged = { [weak self] size in self?.rememberTerminalFontSize(size) }
            terminal.onFocus = { [weak self] in self?.focusTile(ref) }
            terminal.onUserInput = { [weak self] in self?.autoMode.cancel(ref, source: "terminal-input") }
            terminal.applyTheme(terminalTheme)
            terminal.setMouseForwardingAllowed(state.detections[ref.paneID]?.kind.isAgent ?? false)
            terminals[ref] = terminal
            // Populate the account-link map so "Switch Account" is ready.
            if linkGroupsByTarget[ref.targetID] == nil || codexAccountsByTarget[ref.targetID] == nil { refreshLinks(ref.targetID) }
        } catch {
            state.lastFailure = RemoteFailure(.remoteCommandFailed, detail: "\(error)")
        }
    }

    /// Ends this view's mirror. The pane and its programs keep running.
    func closeTerminal(_ ref: PaneRef) {
        poppedOut.remove(ref)
        removeTile(ref)
        terminals.removeValue(forKey: ref)?.close()
    }

    /// Closes every mirror. Each control client leaves when its input
    /// closes, so quitting right after is safe.
    func closeAllTerminals() {
        terminals.values.forEach { $0.close() }
        terminals.removeAll()
        ephemeralTerminals.values.forEach { $0.close() }
        ephemeralTerminals.removeAll()
    }

    // MARK: Ephemeral terminals (throwaway shells, not in tmux)

    private var ephemeralTerminals: [UUID: EphemeralTerminal] = [:]

    /// A spec for a throwaway shell in the selected agent's container/host, or
    /// nil when nothing suitable is selected. A fresh id opens a new window.
    /// A throwaway shell in `targetID`'s container, whatever is selected.
    func newTerminalSpec(targetID: String) -> EphemeralTerminalSpec? {
        guard let state = state(targetID) else { return nil }
        return EphemeralTerminalSpec(targetID: targetID, label: state.device.name, id: UUID())
    }

    func newTerminalSpec() -> EphemeralTerminalSpec? {
        guard let ref = selection, let agent = agentEntry(ref), state(ref.targetID) != nil else { return nil }
        return EphemeralTerminalSpec(targetID: ref.targetID, label: agent.device.name, id: UUID())
    }

    /// The terminal for a window's spec, created lazily on first access.
    func ephemeralTerminal(for spec: EphemeralTerminalSpec) -> EphemeralTerminal? {
        if let existing = ephemeralTerminals[spec.id] { return existing }
        guard let state = state(spec.targetID),
              let terminal = try? EphemeralTerminal(host: state.host, target: state.target)
        else { return nil }
        terminal.applyTheme(terminalTheme)
        ephemeralTerminals[spec.id] = terminal
        return terminal
    }

    func closeEphemeral(_ id: UUID) {
        ephemeralTerminals.removeValue(forKey: id)?.close()
    }
}
