package enum Reviewer: String, CaseIterable, Codable, Sendable {
    case claude, agy, grok, codex

    package var title: String {
        switch self {
        case .claude: "Claude Code"
        case .agy: "Antigravity"
        case .grok: "Grok"
        case .codex: "Codex"
        }
    }
    package var models: [Model] { Model.allCases.filter { $0.reviewer == self } }
}

package enum Model: String, CaseIterable, Codable, Sendable {
    case haiku = "claude-haiku-5-5"
    case opus56 = "claude-opus-5-6"
    case sonnet56 = "claude-sonnet-5-6"
    case sonnet = "claude-sonnet-5"
    case legacy = "claude-haiku-4-5-20251001"

    // Reviewed model IDs from the supported App Server builds. Only options
    // advertised for the signed-in account are offered and sent. GPT-5.5
    // still advertises apply_patch and tool_search on durable threads.
    case astra63 = "gpt-6.3-astra", sol62 = "gpt-6.2-sol", astra62 = "gpt-6.2-astra"
    case terra61 = "gpt-6.1-terra", sol61 = "gpt-6.1-sol"
    case astra6 = "gpt-6-astra", sol6 = "gpt-6-sol", luna6 = "gpt-6-luna"
    case sol56 = "gpt-5.6-sol", terra56 = "gpt-5.6-terra", luna56 = "gpt-5.6-luna"

    case grok47 = "grok-4.7"
    case neon = "gemini-4-neon"
    case carbon = "gemini-4-carbon"
    case helium = "gemini-helium"
    case hydrogen = "gemini-4-hydrogen"

    package var reviewer: Reviewer {
        switch self {
        case .astra63, .sol62, .astra62, .terra61, .sol61, .astra6, .sol6, .luna6,
             .sol56, .terra56, .luna56: .codex
        case .grok47: .grok
        case .neon, .carbon, .helium, .hydrogen: .agy
        case .haiku, .opus56, .sonnet56, .sonnet, .legacy: .claude
        }
    }

    package var title: String {
        switch self {
        case .grok47: "Grok 4.7"
        case .neon: "Gemini Neon"
        case .carbon: "Gemini Carbon"
        case .helium: "Gemini Helium"
        case .hydrogen: "Gemini Hydrogen"
        case .haiku: "Haiku 5.5"
        case .opus56: "Opus 5.6"
        case .sonnet56: "Sonnet 5.6"
        case .sonnet: "Sonnet 5"
        case .legacy: "Haiku 4.5"
        default: rawValue
        }
    }
    package var efforts: [String] {
        switch self {
        case .legacy: []
        case .carbon: ["low", "medium", "high"]
        case .neon, .helium, .hydrogen, .grok47: ["low", "medium", "high", "xhigh"]
        default: ["low", "medium", "high", "xhigh", "max"]
        }
    }
}
