import Foundation

/// 章节定位工具：按段落文本列出章节，并支持把「朗读分段索引」反查为章节序号与标题。
/// 供主界面播放条（跨书续播显示章节）与阅读页左上角提示共用。
enum ChapterLocator {
    /// 章节检测：短段落且以「第X章/回/卷/节」开头（与 ReadingView.detectChapters 同规则）。
    static func detect(in paragraphs: [String]) -> [(index: Int, title: String)] {
        guard let re = try? NSRegularExpression(pattern: "^第[一二三四五六七八九十百千0-9]+[章回卷节]") else { return [] }
        var out: [(Int, String)] = []
        for (idx, p) in paragraphs.enumerated() {
            guard p.count <= 40 else { continue }
            if re.firstMatch(in: p, range: NSRange(location: 0, length: (p as NSString).length)) != nil {
                out.append((idx, p))
            }
        }
        return out
    }

    /// 把正文切成阅读段落（与 ReadingView 的 paragraphs 口径一致）。
    static func paragraphs(of text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 按朗读分段文本反查其所在阅读段落。
    static func paragraphIndex(forSegmentText segText: String, paragraphs: [String]) -> Int? {
        let key = String(segText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(12))
        guard !key.isEmpty else { return nil }
        return paragraphs.firstIndex { $0.contains(key) }
    }

    /// 章节序号（1-based）：根据阅读段落索引，取 <= 该段落的最后一章。
    static func chapterNumber(paragraphIndex para: Int?, chapters: [(index: Int, title: String)]) -> Int? {
        guard let para = para, !chapters.isEmpty else { return nil }
        if let i = chapters.lastIndex(where: { $0.index <= para }) { return i + 1 }
        return nil
    }

    /// 一步到位：给定朗读分段文本与全文，返回「第N章 标题」；无章节返回 nil。
    static func describe(segmentText: String?, fullText: String) -> String? {
        guard let seg = segmentText, !seg.isEmpty else { return nil }
        let paras = paragraphs(of: fullText)
        let chapters = detect(in: paras)
        guard !chapters.isEmpty else { return nil }
        let para = paragraphIndex(forSegmentText: seg, paragraphs: paras)
        guard let n = chapterNumber(paragraphIndex: para, chapters: chapters) else { return nil }
        let title = chapters[n - 1].title
        return "第\(n)章 \(title)"
    }
}
