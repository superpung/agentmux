import AgentMuxCore
import AppKit
import SwiftUI

struct AgentAutomationStatus: View {
    @Environment(AppModel.self) private var model
    @State private var editor: AgentAutomationEditor.Context?
    let ref: PaneRef

    var body: some View {
        if let agent = model.agentEntry(ref), agent.kind.supportsApproval {
            let approval = model.autoMode.entries[ref]
            let identity = model.state(ref.targetID)?.liveAgent(for: ref)
            let rules = model.recoveryRules(for: ref)
            let enabled = approval != nil || rules.contains(where: \.enabled)
            let retry = identity.map { model.automations.retryState(for: ref, agent: $0) }
            let paused = rules.contains {
                $0.enabled && $0.action == .sendMessage && $0.pauseOnRapidRepeat && retry?.isPaused($0.id) == true
            } || (model.autoContinueEnabled && model.defaultPauseOnRapidRepeat &&
                  retry?.isPaused(AgentAutomations.defaultRuleID) == true)
            HStack(spacing: 7) {
                if let start = approval?.countdown.startedAt {
                    ScheduledActionControls(start: start, fireAt: start.addingTimeInterval(ApprovalCountdown.delay),
                                            countdownAction: "Yes",
                                            cancelHelp: "Skip this approval and keep the rule enabled",
                                            cancel: { model.autoMode.cancel(ref) })
                } else if let approval, approval.approving {
                    Text("Approving…")
                } else if let approval, approval.needsManualApproval || agent.activity.needsAttention {
                    Text("Manual approval").help(approval.message ?? "Review this request")
                } else if let pending = model.pendingNudges[ref] {
                    ScheduledActionControls(start: pending.start, fireAt: pending.fireAt,
                                            sendNow: { model.sendNudgeNow(ref) },
                                            cancel: { model.cancelNudge(ref) })
                } else if paused {
                    Text("Sending paused").help(AgentAutomations.rapidRepeatDetail)
                }

                Button {
                    guard let identity else { return }
                    editor = AgentAutomationEditor.Context(ref: ref, identity: identity,
                        title: model.customName(agent.identityKey) ?? agent.title)
                } label: {
                    Label("Automation", systemImage: enabled ? "bolt.fill" : "bolt")
                        .foregroundStyle(enabled ? Color.primary : Color.secondary)
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(HoverButtonStyle(keepsColor: true))
                .background {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(enabled ? 0.07 : 0))
                }
                .disabled(identity == nil)
                .help("Manage rules for this agent")
                .sheet(item: $editor) { AgentAutomationEditor(context: $0).environment(model) }
            }
        }
    }
}

private struct AgentAutomationEditor: View {
    struct Context: Identifiable {
        let ref: PaneRef
        let identity: LiveAgentIdentity
        let title: String
        var id: PaneRef { ref }
    }

    private enum Action: String, CaseIterable {
        case approve
        case send
        case notify

        var title: String {
            switch self {
            case .approve: "Auto-approve"
            case .send: "Send a message"
            case .notify: "Notify me"
            }
        }

        var detail: String {
            switch self {
            case .approve: "Choose Yes after a 5-second countdown."
            case .send: "Send text when matching terminal output appears."
            case .notify: "Notify when matching terminal output appears."
            }
        }

        var icon: String {
            switch self {
            case .approve: "checkmark.shield"
            case .send: "paperplane"
            case .notify: "bell"
            }
        }

        var enableLabel: String {
            switch self {
            case .approve: "Enable Auto-Approve"
            case .send: "Enable Send Rule"
            case .notify: "Enable Notification"
            }
        }
    }

    private enum Editing: Equatable {
        case recovery(AgentAutomationRule)
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsView.tabKey) private var settingsTab = "general"
    @State private var preview: TerminalRuleProbe.Preview?
    @State private var captureID = UUID()
    @State private var capturing = true
    @State private var editing: Editing?
    @State private var action: Action = .approve
    @State private var match = ""
    @State private var message = "continue"
    @State private var pauseOnRapidRepeat = true
    let context: Context

    private var canEdit: Bool {
        model.state(context.ref.targetID)?.liveAgent(for: context.ref) == context.identity
    }

    private var rules: [AgentAutomationRule] {
        model.automations.rules(for: context.ref, agent: context.identity)
    }

    private var approvalEnabled: Bool { model.autoMode.entries[context.ref] != nil }
    private var retry: AutomationRetryState {
        model.automations.retryState(for: context.ref, agent: context.identity)
    }

    private var previousRule: AgentAutomationRule? {
        if case let .recovery(rule) = editing { return rule }
        return nil
    }

    private var draftRule: AgentAutomationRule? {
        guard action != .approve else { return nil }
        let text = TerminalRuleProbe.matchText(match)
        let legacyCondition = match.isEmpty && previousRule?.matchText == nil ? previousRule?.scenario : nil
        guard text != nil || legacyCondition != nil else { return nil }
        let ruleAction: AgentAutomationRule.Action = action == .send ? .sendMessage : .notify
        let previousScenario = previousRule.flatMap { $0.matchText == text && $0.action == ruleAction ? $0.scenario : nil }
        return AgentAutomationRule(scenario: previousScenario ?? legacyCondition, action: ruleAction,
                                   message: action == .send ? message : "", matchText: text,
                                   pauseOnRapidRepeat: action != .send || pauseOnRapidRepeat)
    }

    private var duplicateText: Bool {
        guard let rule = draftRule else { return false }
        return rules.contains { $0.id == rule.id && $0.id != previousRule?.id }
    }

    private var canSave: Bool {
        guard canEdit else { return false }
        if action == .approve { return !approvalEnabled }
        return draftRule?.isValid == true && !duplicateText && draftRule != previousRule
    }

    private var saveButtonLabel: String {
        if editing != nil { return "Save Changes" }
        if action == .approve, approvalEnabled { return "Auto-Approve Enabled" }
        return action.enableLabel
    }

    @ViewBuilder private var actionChoices: some View {
        ForEach(Action.allCases, id: \.self) { option in
            Button {
                action = option
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: option.icon)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(action == option ? Color.accentColor : Color.secondary)
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(option.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(option.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Image(systemName: action == option ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(action == option ? Color.accentColor : Color.secondary.opacity(0.65))
                }
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(option.title). \(option.detail)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "bolt")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Automation").font(.title2.weight(.semibold))
                    Text(context.title).font(.body).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            Divider()
            HStack(spacing: 0) {
                ruleList.frame(width: 268)
                Divider()
                Form {
                    Section {
                        actionChoices
                    } header: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(editing == nil ? "New automation" : "Edit automation")
                                .font(.headline)
                            Text("Choose an action.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .textCase(nil)
                    }
                    if action != .approve {
                        Section("Trigger") {
                            terminalPreview
                            TextField("Match text", text: $match, prompt: Text("Exact line or phrase"))
                            if duplicateText {
                                Text("Already used by another automation.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        if action == .send {
                            Section("Message") {
                                TextField("Send", text: $message, prompt: Text("continue"))
                                Toggle("Pause on quick repeats", isOn: $pauseOnRapidRepeat)
                                    .help("Pause this rule when its condition returns within one minute of sending.")
                                Text("Only sends at an empty prompt.")
                                    .font(.callout).foregroundStyle(.secondary)
                                if AgentNudge.validatedMessage(message) == nil {
                                    Text("Enter one line of chat text, up to \(AgentNudge.maxMessageLength) characters.")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
            .disabled(!canEdit)
            Divider()
            HStack {
                Button("Global Defaults…") {
                    settingsTab = "automation"
                    openSettings()
                }
                if !canEdit { Text("Agent unavailable").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                if editing != nil { Button("Cancel Edit") { resetDraft() } }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saveButtonLabel) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .font(.body)
        .frame(width: 780, height: 620)
        .task(id: captureID) {
            capturing = true
            let captured = await model.captureAutomationPreview(for: context.ref, agent: context.identity)
            guard !Task.isCancelled else { return }
            preview = captured
            capturing = false
            if editing == nil, match.isEmpty { match = captured?.suggestedText ?? "" }
        }
    }

    private var ruleList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Enabled Automations").font(.headline)
                if approvalEnabled {
                    ruleRow("Auto-approve requests", detail: "Choose Yes (this request only) after 5 seconds",
                            edit: nil, remove: { removeApproval() })
                }
                ForEach(rules.filter(\.enabled)) { rule in recoveryRow(rule) }
                if !approvalEnabled, !rules.contains(where: \.enabled) {
                    VStack(alignment: .leading, spacing: 4) {
                        Image(systemName: "bolt.badge.plus").foregroundStyle(.secondary)
                        Text("No automations yet").font(.body.weight(.medium))
                        Text("Choose what AgentMux should do on the right.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }
                if rules.contains(where: { !$0.enabled }) {
                    Text("Paused Rules").font(.headline).padding(.top, 8)
                    ForEach(rules.filter { !$0.enabled }) { recoveryRow($0) }
                }
                if model.autoContinueEnabled, model.defaultPauseOnRapidRepeat,
                   retry.isPaused(AgentAutomations.defaultRuleID) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Default rule paused").font(.body.weight(.medium))
                        Text(AgentAutomations.rapidRepeatDetail).font(.callout).foregroundStyle(.secondary)
                        Button("Resume") { resume(AgentAutomations.defaultRuleID) }
                    }
                    .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
    }

    private var terminalPreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Current Terminal").font(.headline)
                Spacer()
                if let preview, !preview.screen.isEmpty {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(preview.screen, forType: .string)
                    }
                }
                Button("Capture Again") { captureID = UUID() }.disabled(capturing)
            }
            if capturing {
                ProgressView().controlSize(.small)
            } else if let preview, !preview.screen.isEmpty {
                ScrollView {
                    Text(preview.screen).font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 132)
                .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                if !preview.suggestedText.isEmpty, match != preview.suggestedText, action != .approve {
                    Button("Use Suggested Text") { match = preview.suggestedText }
                }
            } else {
                Text("Terminal preview unavailable. Paste the text you want to match below.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func ruleRow(_ title: String, detail: String, edit: (() -> Void)?, remove: @escaping () -> Void,
                         resume: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.body.weight(.medium)).lineLimit(2).help(title)
            Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(detail)
            if resume != nil {
                Text("Paused after a quick repeat").font(.callout).foregroundStyle(.secondary)
                    .help(AgentAutomations.rapidRepeatDetail)
            }
            HStack {
                if let edit { Button("Edit", action: edit) }
                if let resume { Button("Resume", action: resume) }
                Button("Delete", role: .destructive, action: remove)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
    }

    private func recoveryRow(_ rule: AgentAutomationRule) -> some View {
        let detail = rule.action == .sendMessage ? "Send “\(rule.message)”" : "Notify me"
        let paused = rule.enabled && rule.action == .sendMessage && rule.pauseOnRapidRepeat && retry.isPaused(rule.id)
        return ruleRow(rule.matchText ?? "Previous condition · \(rule.scenario?.rawValue ?? "unknown")", detail: detail, edit: {
            editing = .recovery(rule)
            match = rule.matchText ?? ""
            message = rule.action == .sendMessage ? rule.message : "continue"
            pauseOnRapidRepeat = rule.pauseOnRapidRepeat
            action = rule.action == .sendMessage ? .send : .notify
        }, remove: {
            model.removeRecoveryRule(rule.id, for: context.ref, agent: context.identity)
            if previousRule?.id == rule.id { resetDraft() }
        }, resume: paused ? { resume(rule.id) } : nil)
    }

    private func resume(_ ruleID: String) {
        model.resumeAutomaticSending(ruleID, for: context.ref, agent: context.identity)
    }

    private func removeApproval() {
        model.autoMode.setEnabled(false, for: context.ref, model: model)
    }

    private func resetDraft() {
        editing = nil
        action = .approve
        match = ""
        message = "continue"
        pauseOnRapidRepeat = true
    }

    private func save() {
        guard canSave else { return }
        if action == .approve {
            model.autoMode.setEnabled(true, for: context.ref, model: model)
            if let previousRule {
                model.removeRecoveryRule(previousRule.id, for: context.ref, agent: context.identity)
            }
        } else if let rule = draftRule {
            model.saveRecoveryRule(rule, replacing: previousRule?.id, for: context.ref, agent: context.identity)
        }
        resetDraft()
    }
}
