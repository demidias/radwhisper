import Foundation
import RadWhisperCore
import Security

public enum CloudAIError: LocalizedError {
    case disabled
    case noKey
    case insecureURL(String)
    case http(Int, String)
    case refused
    case truncated
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .disabled: return "IA externe désactivée (config.json : ia_externe.actif)."
        case .noKey: return "Aucune clé API : menu ▸ IA externe ▸ Clé API…"
        case .insecureURL(let u): return "URL refusée (https obligatoire) : \(u)"
        case .http(401, _): return "Clé API refusée (401) : vérifiez-la dans le menu IA externe."
        case .http(429, _): return "Trop de requêtes (429) : réessayez dans un instant."
        case .http(529, _), .http(503, _): return "Service de l'IA surchargé : réessayez."
        case .http(let c, let m): return "Erreur de l'IA externe (\(c)) : \(m)"
        case .refused: return "L'IA a refusé de traiter ce texte."
        case .truncated: return "Réponse de l'IA tronquée (trop longue)."
        case .badResponse(let m): return "Réponse de l'IA inattendue : \(m)"
        }
    }
}

/// Clé API rangée dans le Trousseau macOS (jamais dans config.json).
/// Repli : variable d'environnement ANTHROPIC_API_KEY (outil en ligne de commande).
///
/// L'app est signée « ad hoc » : sa signature change à chaque version, et un
/// élément du trousseau réservé à « l'app qui l'a créé » déclencherait une
/// demande de mot de passe à chaque mise à jour. Cette demande bloquerait le
/// fil principal, donc aussi l'interception du clavier (raccourci de dictée) :
/// plus aucune touche ne passerait. D'où :
/// - lecture sans aucune interface (jamais de demande) ;
/// - élément enregistré avec un accès sans confirmation, sous un nouveau nom de
///   compte (l'ancien élément, s'il existe, est simplement ignoré).
public enum APIKeyStore {
    private static let service = "fr.radwhisper.ia-externe"
    private static let account = "anthropic-v2"
    private static let label = "RadWhisper — clé API IA externe"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        // Jamais de fenêtre de mot de passe : en cas de refus, on considère la clé absente
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let d = item as? Data, let k = String(data: d, encoding: .utf8), !k.isEmpty {
            return k
        }
        if let env = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !env.isEmpty { return env }
        return nil
    }

    /// Présence de la clé, sans lire son contenu (aucune demande d'autorisation).
    public static var isConfigured: Bool {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let st = SecItemCopyMatching(query as CFDictionary, &item)
        if st == errSecSuccess || st == errSecInteractionNotAllowed { return true }
        return !(ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? "").isEmpty
    }

    @discardableResult
    public static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        delete()
        var attrs = baseQuery
        attrs[kSecAttrLabel as String] = label
        attrs[kSecValueData as String] = Data(trimmed.utf8)
        // Liste d'applications de confiance vide : lecture sans confirmation,
        // y compris par les versions suivantes de RadWhisper.
        var access: SecAccess?
        if SecAccessCreate(label as CFString, [] as CFArray, &access) == errSecSuccess, let access {
            attrs[kSecAttrAccess as String] = access
        }
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    public static func delete() {
        var q = baseQuery
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        SecItemDelete(q as CFDictionary)
    }
}

/// Client de l'API Messages d'Anthropic (HTTP direct : pas de SDK Swift officiel).
public struct CloudAIClient: Sendable {
    public let url: URL
    public let model: String
    public let timeout: TimeInterval
    private let apiKey: String

    public static let apiVersion = "2026-10-21"

    public init(settings: AppSettings.IAExterne) throws {
        guard settings.actif else { throw CloudAIError.disabled }
        guard let u = URL(string: settings.url), u.scheme?.lowercased() == "https" else {
            throw CloudAIError.insecureURL(settings.url)
        }
        guard let key = APIKeyStore.load() else { throw CloudAIError.noKey }
        url = u
        model = settings.modele
        timeout = settings.delaiS
        apiKey = key
    }

    public struct Reply: Sendable {
        public let text: String
        public let seconds: Double
        public let inputTokens: Int
        public let outputTokens: Int
    }

    public func run(_ task: CloudPrompts.Task, text: String = "", context: CloudPrompts.Context = .none) async throws -> Reply {
        let p = CloudPrompts.parameters(task, inputLength: text.count)
        return try await complete(system: CloudPrompts.system(task, context: context), user: CloudPrompts.user(task, text: text),
                                  maxTokens: p.maxTokens, effort: p.effort, thinking: p.thinking)
    }

    public func complete(system: String, user: String, maxTokens: Int, effort: String, thinking: Bool) async throws -> Reply {
        let start = Date()
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            // Consignes + contexte identiques d'un appel à l'autre : mis en cache
            // côté API (ignoré tant que le préfixe est trop court pour être caché).
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": user]],
            // Réflexion désactivable sur Haiku (effort ≤ high) ; sinon effort bas seulement
            "thinking": (!thinking && model.contains("haiku")) ? ["type": "disabled"] : ["type": "adaptive"],
            "output_config": ["effort": effort],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = URLSession(configuration: .ephemeral)
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let obj else {
            let message = ((obj?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
            throw CloudAIError.http(status, message)
        }
        switch obj["stop_reason"] as? String {
        case "refusal": throw CloudAIError.refused
        case "max_tokens": throw CloudAIError.truncated
        default: break
        }
        // Lire les blocs par type : une réponse peut commencer par un bloc de réflexion
        let blocks = obj["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw CloudAIError.badResponse("aucun texte") }
        let usage = obj["usage"] as? [String: Any]
        return Reply(text: text, seconds: Date().timeIntervalSince(start),
                     inputTokens: usage?["input_tokens"] as? Int ?? 0,
                     outputTokens: usage?["output_tokens"] as? Int ?? 0)
    }

    /// Correction + mise en forme d'un texte dicté, avec garde-fous.
    public func correct(_ text: String, style: String, guarded: Bool,
                        context: CloudPrompts.Context = .none) async throws -> TextRefiner.Outcome {
        let r = try await run(.correct(style: style), text: text, context: context)
        let cleaned = LLMGuard.cleanOutput(r.text).replacingOccurrences(of: "**", with: "")
        if guarded {
            let v = LLMGuard.validateFacts(original: text, candidate: cleaned)
            if !v.accepted { return TextRefiner.Outcome(text: text, accepted: false, reason: v.reason, seconds: r.seconds) }
        }
        return TextRefiner.Outcome(text: cleaned, accepted: true, reason: nil, seconds: r.seconds)
    }
}
