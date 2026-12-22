import Foundation
import NaturalLanguage

/// 逐段判断语言。界面文字大多只有一两个词，系统识别器常把 Cancel、Merge 判成加泰罗尼亚语、罗马尼亚语，
/// 所以先看文字本身，只有够长的字母文字才交给识别器区分语种。
public enum TextLanguage {

    /// 整张图的线索，用来判断只有汉字的短词是中文还是日文、简体还是繁体
    public struct Context: Sendable {
        let japanese: Bool
        let chinese: String

        public init(_ text: String) {
            let count = Count(text)
            japanese = count.isJapanese
            chinese = TextLanguage.recognize(text.filter(TextLayout.isCJK), among: [.simplifiedChinese, .traditionalChinese]) ?? "zh-Hans"
        }
    }

    /// 返回 zh-Hans / zh-Hant / en / ja / ko 等标识；没有可翻译的文字（纯数字、符号）时返回 nil
    public static func identify(_ text: String, in context: Context) -> String? {
        let count = Count(text)
        if count.hangul > 0, count.hangul >= max(count.han + count.kana, count.words) { return "ko" }
        let cjk = count.han + count.kana
        // 中英混排按字数和词数比较：「使用 SwiftUI 开发 macOS 应用」是中文
        if cjk > 0, cjk >= count.words {
            if count.isJapanese { return "ja" }
            if count.han >= 12 {
                return recognize(text.filter(TextLayout.isCJK), among: [.simplifiedChinese, .traditionalChinese, .japanese]) ?? context.chinese
            }
            return context.japanese ? "ja" : context.chinese
        }
        guard count.letters > 0 else { return nil }
        if count.letters < 25, count.onlyASCII { return "en" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first, best.key != .undetermined,
              best.value >= 0.6 else { return "en" }
        return Locale.Language(identifier: best.key.rawValue).languageCode?.identifier ?? "en"
    }

    /// 占比最大的语言，用来选默认目标语言
    public static func dominant(_ items: [(language: String?, text: String)]) -> String? {
        var weights: [String: Int] = [:]
        for case let (language?, text) in items {
            let count = Count(text)
            weights[language, default: 0] += count.han + count.kana + count.hangul + count.words * 2
        }
        return weights.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    private static func recognize(_ text: String, among languages: [NLLanguage]) -> String? {
        guard !text.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = languages
        recognizer.processString(text)
        return recognizer.dominantLanguage?.rawValue
    }

    private struct Count {
        var han = 0, kana = 0, hangul = 0, letters = 0, words = 0
        var onlyASCII = true
        /// 中文里偶尔出现的「の」不算日文
        var isJapanese: Bool { kana > 0 && kana * 8 >= han }

        init(_ text: String) {
            var inWord = false
            for c in text {
                guard let v = c.unicodeScalars.first?.value else { continue }
                var letter = false
                switch v {
                case 0x3041...0x3096, 0x30A1...0x30FA, 0xFF66...0xFF9D: kana += 1
                case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: han += 1
                case 0xAC00...0xD7AF: hangul += 1
                default: letter = c.isLetter
                }
                if letter {
                    letters += 1
                    if !inWord { words += 1 }
                    if !c.isASCII { onlyASCII = false }
                }
                inWord = letter || (inWord && (c == "'" || c == "’" || c.isNumber))
            }
        }
    }
}
