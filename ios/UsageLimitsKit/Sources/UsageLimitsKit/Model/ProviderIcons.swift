import Foundation

public struct ProviderIconChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let assetName: String
}

public enum ProviderIconCatalog {
    public static func choices(for provider: ProviderID) -> [ProviderIconChoice] {
        switch provider {
        case .claude: return [
            ProviderIconChoice(id: "claudecode-color", label: "Claude Code · Color", assetName: "ProviderIconClaudecodeColor"),
            ProviderIconChoice(id: "claudecode", label: "Claude Code · Monochrome", assetName: "ProviderIconClaudecode"),
            ProviderIconChoice(id: "claudecode-text", label: "Claude Code · Wordmark", assetName: "ProviderIconClaudecodeText"),
            ProviderIconChoice(id: "claude-color", label: "Claude · Color", assetName: "ProviderIconClaudeColor"),
            ProviderIconChoice(id: "claude", label: "Claude · Monochrome", assetName: "ProviderIconClaude"),
            ProviderIconChoice(id: "claude-text", label: "Claude · Wordmark", assetName: "ProviderIconClaudeText"),
        ]
        case .codex: return [
            ProviderIconChoice(id: "openai", label: "OpenAI", assetName: "ProviderIconOpenai"),
            ProviderIconChoice(id: "openai-text", label: "OpenAI · Wordmark", assetName: "ProviderIconOpenaiText"),
        ]
        case .xai: return [
            ProviderIconChoice(id: "grok", label: "Grok", assetName: "ProviderIconGrok"),
            ProviderIconChoice(id: "grok-text", label: "Grok · Wordmark", assetName: "ProviderIconGrokText"),
        ]
        case .antigravity: return [
            ProviderIconChoice(id: "gemini-color", label: "Gemini · Color", assetName: "ProviderIconGeminiColor"),
            ProviderIconChoice(id: "antigravity-color", label: "Antigravity · Color", assetName: "ProviderIconAntigravityColor"),
            ProviderIconChoice(id: "gemini", label: "Gemini · Monochrome", assetName: "ProviderIconGemini"),
            ProviderIconChoice(id: "antigravity", label: "Antigravity · Monochrome", assetName: "ProviderIconAntigravity"),
            ProviderIconChoice(id: "gemini-text", label: "Gemini · Wordmark", assetName: "ProviderIconGeminiText"),
            ProviderIconChoice(id: "antigravity-text", label: "Antigravity · Wordmark", assetName: "ProviderIconAntigravityText"),
        ]
        case .kimi: return [
            ProviderIconChoice(id: "kimi-color", label: "Kimi · Color", assetName: "ProviderIconKimiColor"),
            ProviderIconChoice(id: "kimi", label: "Kimi · Monochrome", assetName: "ProviderIconKimi"),
            ProviderIconChoice(id: "kimi-text", label: "Kimi · Wordmark", assetName: "ProviderIconKimiText"),
        ]
        case .devin: return [
            ProviderIconChoice(id: "devin-color", label: "Devin · Color", assetName: "ProviderIconDevinColor"),
            ProviderIconChoice(id: "devin", label: "Devin · Monochrome", assetName: "ProviderIconDevin"),
        ]
        case .meta: return [
            ProviderIconChoice(id: "meta-color", label: "Meta Muse · Color", assetName: "ProviderIconMetaColor"),
            ProviderIconChoice(id: "meta", label: "Meta Muse · Monochrome", assetName: "ProviderIconMeta"),
        ]
        case .zai: return [
            ProviderIconChoice(id: "zai", label: "Z.ai · Monochrome", assetName: "ProviderIconZai"),
            ProviderIconChoice(id: "zai-text", label: "Z.ai · Wordmark", assetName: "ProviderIconZaiText"),
            ProviderIconChoice(id: "chatglm-color", label: "ChatGLM · Color", assetName: "ProviderIconChatglmColor"),
        ]
        case .opencode: return [
            ProviderIconChoice(id: "opencode", label: "OpenCode · Monochrome", assetName: "ProviderIconOpencode"),
            ProviderIconChoice(id: "opencode-text", label: "OpenCode · Wordmark", assetName: "ProviderIconOpencodeText"),
        ]
        case .ollama: return [
            ProviderIconChoice(id: "ollama", label: "Ollama · Monochrome", assetName: "ProviderIconOllama"),
        ]
        case .minimax: return [
            ProviderIconChoice(id: "minimax-color", label: "MiniMax · Color", assetName: "ProviderIconMinimaxColor"),
            ProviderIconChoice(id: "minimax", label: "MiniMax · Monochrome", assetName: "ProviderIconMinimax"),
        ]
        case .ccode: return [
            ProviderIconChoice(id: "ccode-color", label: "CCode · Color", assetName: "ProviderIconCcodeColor"),
            ProviderIconChoice(id: "ccode", label: "CCode · Monochrome", assetName: "ProviderIconCcode"),
        ]
        }
    }

    public static func selected(for provider: ProviderID, id: String?) -> ProviderIconChoice {
        let options = choices(for: provider)
        return options.first { $0.id == id } ?? options[0]
    }
}
