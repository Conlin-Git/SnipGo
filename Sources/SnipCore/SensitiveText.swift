import Foundation

/// 在识别出的文字里查找不宜公开的内容，用于自动打码。只做本地规则匹配。
public enum SensitiveText {
    public enum Kind: String, CaseIterable, Sendable {
        case idCard, secret, email, phone, bankCard

        public var title: String {
            switch self {
            case .idCard: return "证件号"
            case .secret: return "密码或密钥"
            case .email: return "邮箱"
            case .phone: return "电话"
            case .bankCard: return "银行卡号"
            }
        }
    }

    public struct Match: Equatable, Sendable {
        public let kind: Kind
        public let range: Range<String.Index>
    }

    /// 一处敏感内容落在哪些识别片段上；一个号码可能被拆成好几个片段
    public struct Hit: Equatable, Sendable {
        public let kind: Kind
        public let pieces: [Piece]
    }

    public struct Piece: Equatable, Sendable {
        /// 片段在传入数组中的下标
        public let fragment: Int
        /// 片段文字里的字符范围
        public let characters: Range<Int>
    }

    /// 同一行里相距较远的片段之间的分隔，避免把表格里相邻的几列数字当成一个号码
    static let gapMark: Character = "¦"

    private struct Rule {
        let kind: Kind
        let regex: NSRegularExpression
        /// 需要打码的捕获组
        var group = 0
        var accepts: (String) -> Bool = { _ in true }

        init(_ kind: Kind, _ pattern: String, group: Int = 0, accepts: @escaping (String) -> Bool = { _ in true }) {
            self.kind = kind
            regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            self.group = group
            self.accepts = accepts
        }
    }

    private static let secretName = #"(?:密码|口令|密钥|验证码|password|passwd|\bpwd|secret(?:[ _-]?key)?|\#(countedToken)token|api[ _-]?key|access[ _-]?key)"#
    /// max_token: 4096 这类是数量。要整个词相符、值又是纯数字才算，ADMIN_TOKEN、INPUT_TOKEN=abc 照样遮
    private static let countedToken = #"(?!(?<=(?:^|[^a-z])(?:max|min|total|input|output|prompt|completion)[ _-]?)token\s*[:：=][¦\s]*[0-9]+(?![^\s,;)}\]¦]))"#
    private static let empties: Set<String> = ["null", "none", "true", "false", "undefined"]
    private static let placeholders: Set<String> = ["null", "none", "true", "false", "undefined", "string", "number", "boolean", "required", "optional", "password", "token", "secret"]

    /// 按顺序匹配，先命中的优先（身份证号也满足银行卡的位数）
    nonisolated(unsafe) private static let rules: [Rule] = [
        // 居民身份证：地区码 + 出生日期 + 顺序码
        Rule(.idCard, #"(?<![0-9])[1-9][0-9]{5}\s?(?:18|19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])\s?[0-9]{3}[0-9X](?![0-9])"#),
        Rule(.idCard, #"(?<![0-9-])[0-9]{3}-[0-9]{2}-[0-9]{4}(?![0-9-])"#),   // 美国社会安全号
        // 常见平台的密钥前缀
        Rule(.secret, #"\b(?:sk|pk|rk)[-_][A-Z0-9_-]{16,}"#, accepts: isCredential),
        Rule(.secret, #"\bgh[pousr]_[A-Z0-9]{20,}|\bgithub_pat_[A-Z0-9_]{20,}|\bglpat-[A-Z0-9_-]{16,}|\bxox[abeprs]-[A-Z0-9-]{10,}|\bAKIA[0-9A-Z]{16}\b|\bAIza[A-Z0-9_-]{30,}|\beyJ[A-Z0-9_-]{10,}\.[A-Z0-9_-]{5,}(?:\.[A-Z0-9_-]+)?"#),
        // 「密码：xxx」只打值；值里有汉字多半是说明文字
        Rule(.secret, secretName + #"\s*[:：=]\s*[¦\s]*["']?([^\s¦"'\u3000-\u303F\u4E00-\u9FFF\uFF00-\uFFEF]{4,})"#, group: 1, accepts: { !empties.contains($0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;)}]"))) }),
        // JSON 等带引号的键，值也要带引号；null、数字和占位的类型名不算
        Rule(.secret, secretName + #"["'“”‘’]\s*[:：=]\s*[¦\s]*["'“”‘’]([^\s¦"'“”‘’\u3000-\u303F\u4E00-\u9FFF\uFF00-\uFFEF]{4,})(?=["'“”‘’]|\s*$)"#, group: 1, accepts: { !placeholders.contains($0.lowercased()) }),
        Rule(.secret, #"\bauthorization["'“”‘’]?\s*[:：=]\s*["'“”‘’]?(?:bearer|basic|token)[¦\s]+([A-Z0-9._~+/=-]{8,})"#, group: 1, accepts: isCredential),
        Rule(.email, #"[A-Z0-9._%+-]+@[A-Z0-9-]+(?:\.[A-Z0-9-]+)+"#),
        // 中国大陆手机、座机，带国家码的号码，北美写法
        Rule(.phone, #"(?<![0-9.])(?:\+?86[\s-]?)?1[3-9][0-9][\s-]?[0-9]{4}[\s-]?[0-9]{4}(?![0-9])"#),
        Rule(.phone, #"(?<![0-9-])0[0-9]{2,3}[-\s][0-9]{7,8}(?![0-9])"#),
        Rule(.phone, #"(?<![0-9])\+[0-9]{1,3}[\s-]?\(?[0-9]{1,4}\)?(?:[\s-]?[0-9]{2,4}){2,4}(?![0-9])"#),
        Rule(.phone, #"(?<![0-9-])(?:\([0-9]{3}\)\s?|[0-9]{3}-)[0-9]{3}-[0-9]{4}(?![0-9-])"#),
        Rule(.bankCard, #"(?<![0-9])[0-9]{4}(?:[\s-]?[0-9]{4}){2,3}(?:[\s-]?[0-9]{1,3})?(?![0-9])"#, accepts: isBankCard),
    ]

    public static func matches(in text: String) -> [Match] {
        var found: [Match] = []
        let whole = NSRange(text.startIndex..., in: text)
        for rule in rules {
            for result in rule.regex.matches(in: text, range: whole) {
                guard let range = Range(result.range(at: rule.group), in: text), !range.isEmpty,
                      rule.accepts(String(text[range])), !found.contains(where: { $0.range.overlaps(range) }) else { continue }
                found.append(Match(kind: rule.kind, range: range))
            }
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// 把识别片段按行拼起来再查找，返回命中的片段和字符范围
    public static func hits(in fragments: [TextFragment]) -> [Hit] {
        var result: [Hit] = []
        for order in TextLayout.groupIndices(fragments) {
            let line = order.map { fragments[$0] }
            var text = "", owners: [(fragment: Int, character: Int)?] = []
            for (i, fragment) in line.enumerated() {
                if i > 0 {
                    let previous = line[i - 1]
                    let near = fragment.minX - previous.maxX < 1.5 * min(previous.height, fragment.height)
                    text.append(near ? " " : gapMark)
                    owners.append(nil)
                }
                for (n, character) in fragment.text.enumerated() {
                    text.append(character)
                    owners.append((order[i], n))
                }
            }
            // 拼接可能让组合字符合并，长度对不上时宁可跳过，也不要打错位置
            guard text.count == owners.count else { continue }
            for match in matches(in: text) {
                let start = text.distance(from: text.startIndex, to: match.range.lowerBound)
                let end = text.distance(from: text.startIndex, to: match.range.upperBound)
                var pieces: [Piece] = []
                for owner in owners[start..<end].compactMap({ $0 }) {
                    if let last = pieces.last, last.fragment == owner.fragment {
                        pieces[pieces.count - 1] = Piece(fragment: last.fragment, characters: last.characters.lowerBound..<(owner.character + 1))
                    } else {
                        pieces.append(Piece(fragment: owner.fragment, characters: owner.character..<(owner.character + 1)))
                    }
                }
                if !pieces.isEmpty { result.append(Hit(kind: match.kind, pieces: pieces)) }
            }
        }
        return result
    }

    /// 凭据总带数字或大小写混排，普通单词、pk_user_subscription_id 这类字段名和 YOUR_TOKEN 这类占位不算
    static func isCredential(_ text: String) -> Bool {
        text.count >= 32 || text.contains(where: \.isNumber) || text.contains(where: \.isLowercase) && text.dropFirst().contains(where: \.isUppercase)
    }

    /// 连写的号码要通过 Luhn 校验；按四位分组书写的，识别错一位也照样打码
    static func isBankCard(_ text: String) -> Bool {
        let digits = text.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count), Set(digits).count > 1 else { return false }
        if digits.count >= 16, text.contains(where: { !$0.isNumber }) { return true }
        var sum = 0
        for (i, digit) in digits.reversed().enumerated() {
            let value = i % 2 == 1 ? digit * 2 : digit
            sum += value > 9 ? value - 9 : value
        }
        return sum % 10 == 0
    }
}
