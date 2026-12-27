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

    // Vision 可能连同两个号码之间的空格一起去掉。只允许重复完整的 3-3-4 格式。
    private static let northAmericanNumbers = #"(?:(?:\([0-9]{3}\)\s?|[0-9]{3}-)[0-9]{3}-[0-9]{4})+"#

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
        Rule(.email, #"[A-Z0-9.．_%+-]+@[A-Z0-9-]+(?:[.．][A-Z0-9-]+)+"#),
        // 中国大陆手机、座机，带国家码的号码，北美写法
        Rule(.phone, #"(?<![0-9.])(?:\+?86[\s-]?)?1[3-9][0-9][\s-]?[0-9]{4}[\s-]?[0-9]{4}(?![0-9])"#),
        Rule(.phone, #"(?<![0-9-])0[0-9]{2,3}[-\s][0-9]{7,8}(?![0-9])"#),
        Rule(.phone, #"(?<![0-9-])\+1[\s-]?\#(northAmericanNumbers)(?![0-9-])"#),
        Rule(.phone, #"(?<![0-9])\+[0-9]{1,3}[\s-]?\(?[0-9]{1,4}\)?(?:[\s-]?[0-9]{2,4}){2,4}(?![0-9])"#),
        Rule(.phone, #"(?<![0-9-])\#(northAmericanNumbers)(?![0-9-])"#),
        // 允许从每组数字重新尝试，避免从电话的后四位开始匹配后错过真正的卡号。
        Rule(.bankCard, #"(?<![0-9])(?=([0-9]{4}(?:[\s-]?[0-9]{4}){2,3}(?:[\s-]?[0-9]{1,3})?)(?![0-9]))"#, group: 1, accepts: isBankCard),
    ]

    /// 只折叠字母、数字和号码、邮箱等用到的符号，等长替换以保留原文的 UTF-16 范围。
    /// 中文标点要继续分隔字段，否则前一个值会吞下分组电话的开头，剩余数字反而漏遮。
    /// 全角点只在邮箱规则内视作点，避免把列表序号后面的电话误当小数。
    private static func halfWidth(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0xFF01...0xFF5E).contains($0.value) }) else { return text }
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "０"..."９", "Ａ"..."Ｚ", "ａ"..."ｚ", "＠", "＋", "－", "＿", "％", "（", "）", "＝", "＂", "＇":
                result.unicodeScalars.append(Unicode.Scalar(scalar.value - 0xFEE0)!)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // 验证码后直接跟分组号码时，通用规则会吞下后一个号码的开头。只有确认后面是独立号码才断开。
    private static let separatedCode = try! NSRegularExpression(pattern: #"验证码\s*[:：=][¦\s]*["']?([0-9]{4,8})[,;:!?|/]"#)
    private static let dateField = try! NSRegularExpression(pattern: #"^(?:19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])\s$"#)

    public static func matches(in text: String) -> [Match] {
        var found: [Match] = []
        let normalized = halfWidth(text)
        let whole = NSRange(text.startIndex..., in: text)
        for result in separatedCode.matches(in: normalized, range: whole) {
            let start = NSMaxRange(result.range)
            let rest = NSRange(location: start, length: whole.length - start)
            guard let range = Range(result.range(at: 1), in: text), rules.contains(where: { rule in
                guard rule.kind == .phone || rule.kind == .idCard || rule.kind == .bankCard,
                      let next = rule.regex.firstMatch(in: normalized, options: .anchored, range: rest),
                      let value = Range(next.range(at: rule.group), in: normalized) else { return false }
                return rule.accepts(String(normalized[value]))
            }) else { continue }
            found.append(Match(kind: .secret, range: range))
        }
        for rule in rules {
            var results = rule.regex.matches(in: normalized, range: whole)
            var separatedDates: [Range<String.Index>] = []
            if rule.kind == .bankCard, results.count > 1 {
                // 先选与已识别的电话分开的卡号，再考虑卡号中恰好包含座机的情况。
                let phones = found.filter { $0.kind == .phone }.map { NSRange($0.range, in: text) }
                func touchesPhone(_ result: NSTextCheckingResult) -> Bool {
                    phones.contains { NSIntersectionRange($0, result.range(at: rule.group)).length > 0 }
                }
                if !phones.isEmpty { results = results.filter { !touchesPhone($0) } + results.filter(touchesPhone) }
            }
            for result in results {
                var span = result.range(at: rule.group)
                // 同一个 OCR 框里的连续字段没有片段边界。长号码若吞进了下一项已经
                // 确认的号码，在空格处截断后重新走完整规则，避免把有效前缀一起丢掉。
                if rule.kind == .phone || rule.kind == .bankCard, let full = Range(span, in: text),
                   let stop = found.lazy.filter({ $0.kind == .idCard || $0.kind == .phone })
                    .map({ $0.range.lowerBound }).filter({ $0 > full.lowerBound && $0 < full.upperBound }).min(),
                   text[text.index(before: stop)].isWhitespace,
                   let shorter = rule.regex.firstMatch(in: normalized, options: .anchored, range: NSRange(full.lowerBound..<stop, in: text)),
                   let value = Range(shorter.range(at: rule.group), in: normalized), rule.accepts(String(normalized[value])) {
                    span = shorter.range(at: rule.group)
                }
                guard let range = Range(span, in: text), !range.isEmpty, let candidate = Range(span, in: normalized),
                      rule.accepts(String(normalized[candidate])) else { continue }
                if rule.kind == .bankCard {
                    let overlaps = found.filter { $0.range.overlaps(range) }
                    guard overlaps.allSatisfy({ $0.kind == .phone || $0.kind == .bankCard }),
                          !separatedDates.contains(where: { $0.overlaps(range) }) else { continue }
                    if let previous = overlaps.first(where: { $0.kind == .bankCard }) {
                        // 不跨电话拼卡号。其余候选按起点遍历，遇到日期接完整卡号时保留卡号，
                        // 分组边界不明确时取并集，不能因为开头已遮住就丢掉另一端。
                        guard !overlaps.contains(where: { $0.kind == .phone && $0.range.upperBound >= range.upperBound }),
                              previous.range.lowerBound < range.lowerBound,
                              previous.range.upperBound < range.upperBound else { continue }
                        let prefix = previous.range.lowerBound..<range.lowerBound
                        var start = previous.range.lowerBound
                        if dateField.firstMatch(in: normalized, range: NSRange(prefix, in: text)) != nil {
                            // 后续再尝试包含电话的候选时，也不能把日期拼到电话尾部。
                            separatedDates.append(prefix)
                            start = range.lowerBound
                        }
                        found.removeAll { $0 == previous }
                        found.append(Match(kind: .bankCard, range: start..<range.upperBound))
                        continue
                    }
                    // 分组卡号的后半截有时恰好也像座机。不能让较短的电话匹配留下明文前缀。
                    found.removeAll { $0.kind == .phone && range.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= range.upperBound }
                } else if found.contains(where: { $0.range.overlaps(range) }) {
                    continue
                }
                found.append(Match(kind: rule.kind, range: range))
            }
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// 先按空格分隔的原行匹配，再补上跨越 OCR 断点的号码和邮箱。返回原行的字符位置。
    private static func spans(in text: String, joining joins: Set<Int>) -> [(kind: Kind, range: Range<Int>)] {
        func offsets(_ match: Match, in line: String) -> Range<Int> {
            let lower = line.distance(from: line.startIndex, to: match.range.lowerBound)
            let upper = line.distance(from: line.startIndex, to: match.range.upperBound)
            return lower..<upper
        }
        var found = matches(in: text).map { (kind: $0.kind, range: offsets($0, in: text)) }
        guard !joins.isEmpty else { return found }
        var compact = "", positions: [Int] = []
        for (index, character) in text.enumerated() where !joins.contains(index) {
            compact.append(character)
            positions.append(index)
        }
        guard compact.count == positions.count else { return found }
        for match in matches(in: compact) {
            let span = offsets(match, in: compact)
            let range = positions[span.lowerBound]..<(positions[span.upperBound - 1] + 1)
            // 原行已完整识别一张通过校验的卡，连读后只多出单独一列四位标签时，
            // 避免把标签也遮掉。若前四组同样通过校验，保留完整范围。
            if match.kind == .bankCard, let existing = found.first(where: {
                $0.kind == .bankCard && $0.range.upperBound == range.upperBound && joins.contains($0.range.lowerBound - 1)
            }), let start = positions[span].firstIndex(of: existing.range.lowerBound) {
                let digits = compact[match.range].filter(\.isNumber)
                if start - span.lowerBound == 5, digits.count == 20, isBankCard(String(digits.suffix(16))),
                   !isBankCard(String(digits.prefix(16))) { continue }
            }
            // 只有新匹配能覆盖原来的全部字符时才替换。两次识别各自只覆盖了部分号码时，
            // 要同时保留两个范围，例如卡号后面的手机前五位被当作了卡号的末组。
            // 验证码等的标签本身也可能被拆开，连读后才识别出值，但值内并无断点。
            // 分框把前一个国际电话拆开后，第一遍可能吞掉下一个电话的区号。
            // 连读时第二个电话自身没跨框，也要补齐被截断的另一端。
            let completesPhone = match.kind == .phone && found.contains {
                $0.kind == .phone && $0.range.overlaps(range) && $0.range.upperBound < range.upperBound
            }
            guard range.count > span.count || match.kind == .bankCard || match.kind == .secret || completesPhone else { continue }
            if found.contains(where: { $0.range.overlaps(range) && $0.range.clamped(to: range) != $0.range }) {
                if !found.contains(where: { $0.range.clamped(to: range) == range }) {
                    found.append((match.kind, range))
                }
                continue
            }
            found.removeAll { $0.range.overlaps(range) }
            found.append((match.kind, range))
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// 把识别片段按行拼起来再查找，返回命中的片段和字符范围
    public static func hits(in fragments: [TextFragment]) -> [Hit] {
        var result: [Hit] = []
        for order in TextLayout.groupIndices(fragments) {
            let line = order.map { fragments[$0] }
            let hasEmail = line.contains { $0.text.contains("@") || $0.text.contains("＠") }
            var joins = Set<Int>()
            var text = "", owners: [(fragment: Int, character: Int)?] = []
            for (i, fragment) in line.enumerated() {
                if i > 0 {
                    let previous = line[i - 1]
                    let gap = fragment.minX - previous.maxX, height = min(previous.height, fragment.height)
                    // 首遍保留片段边界，避免国际电话或卡号跨进下一个字段后整段被丢弃。
                    // 若原文已有空格，连读时只去掉新加的分隔，仍能还原 "(415) " + "555-..."。
                    if gap < 1.5 * height, let a = previous.text.last, let b = fragment.text.first {
                        let punctuation = "@.+_%-＠．＋＿％－"
                        if a.isWhitespace || b.isWhitespace || gap <= height * 0.1 ||
                            hasEmail && gap < height * 0.5 && (punctuation.contains(a) || punctuation.contains(b)) {
                            joins.insert(owners.count)
                        }
                    }
                    text.append(gap < 1.5 * height ? " " : gapMark)
                    owners.append(nil)
                }
                for (n, character) in fragment.text.enumerated() {
                    text.append(character)
                    owners.append((order[i], n))
                }
            }
            // 拼接可能让组合字符合并，长度对不上时宁可跳过，也不要打错位置
            guard text.count == owners.count else { continue }
            for match in spans(in: text, joining: joins) {
                var pieces: [Piece] = []
                for owner in owners[match.range].compactMap({ $0 }) {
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
