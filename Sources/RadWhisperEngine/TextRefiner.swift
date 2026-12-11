import Foundation
import RadWhisperCore

public enum RefinerError: LocalizedError {
    case notLocal(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .notLocal(let u): return "URL du LLM refusée (pas sur cette machine) : \(u)"
        case .badResponse(let m): return "Réponse du LLM inattendue : \(m)"
        }
    }
}

/// Niveau 2 : nettoyage par un LLM local exposant l'API « chat completions »
/// d'OpenAI (mlx_lm.server, LM Studio, Ollama…).
///
/// Confidentialité : seules les adresses de boucle locale sont acceptées, le
/// texte ne peut donc jamais quitter la machine.
public struct TextRefiner: Sendable {
    public let url: URL
    public let model: String
    public let timeout: TimeInterval

    public init(urlString: String, model: String, timeout: TimeInterval) throws {
        guard let u = URL(string: urlString), let host = u.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        else { throw RefinerError.notLocal(urlString) }
        url = u
        self.model = model
        self.timeout = timeout
    }

    public struct Outcome: Sendable {
        public let text: String
        public let accepted: Bool
        public let reason: String?
        public let seconds: Double
    }

    /// Renvoie le texte nettoyé, ou le texte d'origine si le garde-fou le rejette.
    public func refine(_ text: String, style: String, guarded: Bool) async throws -> Outcome {
        let start = Date()
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "max_tokens": max(64, text.count),
            "stream": false,
            "messages": [
                ["role": "system", "content": LLMGuard.systemPrompt(style: style)],
                ["role": "user", "content": text],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = URLSession(configuration: .ephemeral)
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw RefinerError.badResponse("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else { throw RefinerError.badResponse("format") }

        let cleaned = LLMGuard.cleanOutput(content)
        let elapsed = Date().timeIntervalSince(start)
        if guarded {
            let v = LLMGuard.validate(original: text, candidate: cleaned)
            if !v.accepted { return Outcome(text: text, accepted: false, reason: v.reason, seconds: elapsed) }
        }
        return Outcome(text: cleaned, accepted: true, reason: nil, seconds: elapsed)
    }
}
