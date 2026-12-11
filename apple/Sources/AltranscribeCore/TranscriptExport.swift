import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case text = "txt", markdown = "md", html = "html", subtitles = "srt", webVTT = "vtt"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .text: L("Plain text (TXT)")
        case .markdown: "Markdown"
        case .html: L("Web page (HTML)")
        case .subtitles: L("Subtitles (SRT)")
        case .webVTT: L("Subtitles (WebVTT)")
        }
    }
}

public enum TranscriptExport {
    public static func render(_ record: TranscriptRecord, as format: ExportFormat, language: InterfaceLanguage = .current) -> String {
        let summaryHeading = Localization.text("Summary", language: language)
        let transcriptHeading = Localization.text("Transcript", language: language)
        let generatedBy = Localization.text("Exported from Altranscribe", language: language)
        switch format {
        case .text:
            return ([record.title, record.summary ?? ""] + record.segments.map {
                "[\($0.estimated ? "≈" : "")\(timestamp($0.start))] \($0.text)" + ($0.translation.map { "\n\($0)" } ?? "")
            }).filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .markdown:
            return (["# \(record.title)", record.summary.map { "## \(summaryHeading)\n\n\($0)" } ?? "", "## \(transcriptHeading)"] + record.segments.map {
                "**\($0.estimated ? "≈" : "")\(timestamp($0.start))**  \n\($0.text)" + ($0.translation.map { "\n\n> \($0.replacingOccurrences(of: "\n", with: "\n> "))" } ?? "")
            }).filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .html:
            let lines = record.segments.map {
                "<article><time>\($0.estimated ? "≈" : "")\(timestamp($0.start))</time><p>\(escape($0.text))</p>" +
                ($0.translation.map { "<p class=translation\(languageAttribute(record.targetLanguage))>\(escape($0))</p>" } ?? "") + "</article>"
            }.joined(separator: "\n")
            return """
            <!doctype html><html lang="\(language.resolved().rawValue)"><meta charset="utf-8">
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <title>\(escape(record.title))</title><style>
            :root{color-scheme:light dark}body{font:17px/1.6 system-ui;margin:48px auto;padding:0 24px;max-width:780px}
            article{padding:16px 0;border-bottom:1px solid #8884}time,.translation{color:light-dark(#555,#bbb)}
            p{white-space:pre-wrap;margin:8px 0}h1{line-height:1.2}aside{padding:20px;background:#8881;border-radius:12px}
            </style><h1>\(escape(record.title))</h1>
            \(record.summary.map { "<aside><h2>\(escape(summaryHeading))</h2><p\(languageAttribute(record.summaryLanguage))>\(escape($0))</p></aside>" } ?? "")
            <h2>\(escape(transcriptHeading))</h2><main\(languageAttribute(record.language))>\(lines)</main><footer><p>\(escape(generatedBy))</p></footer></html>
            """
        case .subtitles:
            return cues(record).enumerated().map { index, cue in
                "\(index + 1)\n\(cueTime(cue.start)) --> \(cueTime(cue.end))\n\(cue.lines.joined(separator: "\n"))\n"
            }.joined(separator: "\n")
        case .webVTT:
            // WebVTT reads markup in cue text, so its three special characters are escaped, and an arrow
            // would end a cue's timing line early.
            return (["WEBVTT\n"] + cues(record).enumerated().map { index, cue in
                let lines = cue.lines.map { escapeCue($0).replacingOccurrences(of: "--&gt;", with: "→") }
                return "\(index + 1)\n\(cueTime(cue.start, separator: ".")) --> \(cueTime(cue.end, separator: "."))\n\(lines.joined(separator: "\n"))\n"
            }).joined(separator: "\n")
        }
    }
    /// One subtitle cue for each line, the translation under the original. A cue ends when its line does,
    /// or when the next line starts if that is sooner; a line whose end is unknown stays for two seconds.
    static func cues(_ record: TranscriptRecord) -> [(start: Double, end: Double, lines: [String])] {
        record.segments.enumerated().map { index, line in
            let next = index + 1 < record.segments.count ? record.segments[index + 1].start : .infinity
            let end = line.end > line.start ? line.end : line.start + 2
            let lines = ([line.text] + (line.translation.map { [$0] } ?? []))
                .flatMap { $0.split(whereSeparator: \.isNewline) }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return (line.start, max(line.start + 0.1, min(end, next)), lines)
        }
    }
    /// Hours, minutes, seconds and milliseconds: 00:01:02,345 as SubRip writes them, 00:01:02.345 for WebVTT.
    static func cueTime(_ seconds: Double, separator: String = ",") -> String {
        let milliseconds = Int((max(0, seconds.isFinite ? seconds : 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60, milliseconds / 1000 % 60,
                      separator, milliseconds % 1000)
    }
    private static func escapeCue(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func languageAttribute(_ language: String?) -> String {
        guard let language, !language.isEmpty, language != "auto" else { return "" }
        return " lang=\"\(escape(language))\""
    }
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
