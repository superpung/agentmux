/// One saved response to literal terminal text. Older rules may also be scoped
/// to a specific, positively identified transient fault.
public struct AgentAutomationRule: Codable, Equatable, Identifiable, Sendable {
    public enum Action: String, Codable, Sendable {
        case notify
        case sendMessage
    }

    public var scenario: AgentFault.Scenario?
    public var action: Action
    public var message: String
    public var enabled: Bool
    public var matchText: String?
    // Rules saved before rapid-repeat protection have no override.
    private var rapidRepeatProtection: Bool?
    public var pauseOnRapidRepeat: Bool { rapidRepeatProtection ?? true }
    public var id: String { matchText.map { "text:\($0)" } ?? "stop:\(scenario?.rawValue ?? "unknown")" }

    public init(scenario: AgentFault.Scenario? = nil, action: Action, message: String = "",
                enabled: Bool = true, matchText: String? = nil, pauseOnRapidRepeat: Bool = true) {
        self.scenario = scenario
        self.action = action
        self.message = message
        self.enabled = enabled
        self.matchText = matchText
        self.rapidRepeatProtection = pauseOnRapidRepeat ? nil : false
    }

    public var isValid: Bool {
        guard matchText != nil || scenario != nil else { return false }
        if let matchText, TerminalRuleProbe.matchText(matchText) != matchText { return false }
        guard action == .sendMessage else { return true }
        guard AgentNudge.validatedMessage(message) != nil else { return false }
        // Literal text is the user-selected condition. Legacy rules without
        // text retain their narrower connection/service-error policy.
        return matchText != nil || scenario?.allowsMessage == true
    }

    public func messageToSend(after fault: AgentFault?) -> String? {
        guard enabled, action == .sendMessage, isValid else { return nil }
        if matchText == nil {
            guard let fault, fault.isRetryable, fault.scenario.allowsMessage,
                  scenario == fault.scenario else { return nil }
        }
        return AgentNudge.validatedMessage(message)
    }
}
