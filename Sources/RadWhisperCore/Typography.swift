import Foundation

/// Typographie française : espaces autour de la ponctuation, doublons, majuscules.
public enum Typography {
    /// Espaces horizontaux (y compris insécables), jamais les retours à la ligne.
    static let S = "[ \\t\\u00A0\\u202F]"

    static let spacesAroundNewline = Rx("\(S)*\\n\(S)*")
    static let threeDots = Rx("\\.{3}")
    static let dupComma = Rx(",(?:\(S)*,)+")
    static let commaThenStop = Rx(",\(S)*([.;:!?…])")
    static let stopThenComma = Rx("([.;:!?…])\(S)*,")
    static let dupPeriod = Rx("\\.(?:\(S)*\\.)+")
    static let stopThenPeriod = Rx("([!?…])\(S)*\\.")
    static let spaceBeforeLow = Rx("\(S)+([,.…)])")
    static let spaceAfterComma1 = Rx("(?<!\\d)([,.])(?=[^\\s,.;:!?…)»\\]\\u00A0\\u202F])")
    static let spaceAfterComma2 = Rx("([,.])(?=[^\\s\\d,.;:!?…)»\\]\\u00A0\\u202F])")
    static let spaceAfterHigh = Rx("([;:!?…)])(?=[^\\s\\d,.;:!?…)»\\]\\u00A0\\u202F])")
    static let highPunct = Rx("\(S)*([;:!?»])")
    static let openQuote = Rx("«\(S)*")
    static let afterOpenParen = Rx("\\(\(S)+")
    static let beforeOpenParen = Rx("(?<=[\\w,.;:!?»])\\(")
    static let multiSpace = Rx(" {2,}")
    static let spaceNbsp = Rx(" ?([\\u00A0\\u202F]) ?")
    static let edgeSpaces = Rx("^[ \\t]+|[ \\t]+$")

    /// Normalise espaces et ponctuation. `highSpace` : espace avant ; : ! ? » (et après «).
    public static func fixSpacing(_ text: String, highSpace: String) -> String {
        var t = text.replacingOccurrences(of: "\r\n", with: "\n")
        t = threeDots.replace(t, "…")
        t = spacesAroundNewline.replace(t, "\n")
        // Doublons de ponctuation (souvent : virgule dictée + virgule de Whisper)
        t = dupComma.replace(t, ",")
        t = commaThenStop.replace(t, "$1")
        t = stopThenComma.replace(t, "$1")
        t = dupPeriod.replace(t, ".")
        t = stopThenPeriod.replace(t, "$1")
        // Pas d'espace avant , . … )
        t = spaceBeforeLow.replace(t, "$1")
        // Une espace après la ponctuation (sauf décimales 2,5 / 3.5 et heures 10:30)
        t = spaceAfterComma1.replace(t, "$1 ")
        t = spaceAfterComma2.replace(t, "$1 ")
        t = spaceAfterHigh.replace(t, "$1 ")
        // Espace (insécable) avant ; : ! ? »
        t = highPunct.replace(t) { m, ns in
            let p = m.group(1, in: ns)!
            let loc = m.range.location
            let end = loc + m.range.length
            let prev: Character? = loc > 0 ? Character(ns.substring(with: NSRange(location: loc - 1, length: 1))) : nil
            let next: Character? = end < ns.length ? Character(ns.substring(with: NSRange(location: end, length: 1))) : nil
            if prev == nil || prev == "\n" { return p }               // début de ligne
            if p == ":" && prev!.isNumber && next?.isNumber == true { return p }  // 10:30
            if let pv = prev, "!?".contains(pv) { return p }           // « ?! »
            return highSpace + p
        }
        t = openQuote.replace(t, "«" + NSRegularExpression.escapedTemplate(for: highSpace))
        // Parenthèses
        t = afterOpenParen.replace(t, "(")
        t = beforeOpenParen.replace(t, " (")
        // Espaces multiples
        t = multiSpace.replace(t, " ")
        t = spaceNbsp.replace(t, "$1")
        // Espaces en début / fin de ligne (les retours à la ligne sont conservés)
        t = t.components(separatedBy: "\n").map { edgeSpaces.replace($0, "") }.joined(separator: "\n")
        return t
    }

    static let sentenceStart = Rx("(^|[.!?]\(S)+|\\n\(S)*(?:[-–•]\(S)+)?)(\\p{Ll})")

    /// Majuscule en début de texte, après . ! ? et en début de ligne / de puce.
    public static func capitalizeSentences(_ text: String) -> String {
        sentenceStart.replace(text) { m, ns in
            m.group(1, in: ns)! + m.group(2, in: ns)!.uppercased()
        }
    }
}
