import Foundation

enum XMLSupport {
    static func escape(_ text: String) -> String {
        var out = text
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        return out
    }

    static func unescape(_ text: String) -> String {
        var out = text
        // Numeric character references first.
        if let regex = try? NSRegularExpression(pattern: "&#(x?)([0-9A-Fa-f]+);") {
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let hexFlag = ns.substring(with: match.range(at: 1))
                let digits = ns.substring(with: match.range(at: 2))
                let radix = hexFlag.isEmpty ? 10 : 16
                if let value = UInt32(digits, radix: radix), let scalar = UnicodeScalar(value) {
                    out = (out as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        out = out.replacingOccurrences(of: "&lt;", with: "<")
        out = out.replacingOccurrences(of: "&gt;", with: ">")
        out = out.replacingOccurrences(of: "&quot;", with: "\"")
        out = out.replacingOccurrences(of: "&apos;", with: "'")
        out = out.replacingOccurrences(of: "&amp;", with: "&")
        return out
    }

    static func attributes(inTag tag: String) -> [String: String] {
        var result: [String: String] = [:]
        guard let regex = try? NSRegularExpression(pattern: "([A-Za-z_:][A-Za-z0-9_:.-]*)\\s*=\\s*\"([^\"]*)\"") else { return result }
        let ns = tag as NSString
        for match in regex.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1))
            let value = unescape(ns.substring(with: match.range(at: 2)))
            result[key] = value
        }
        return result
    }

    static func firstCapture(pattern: String, in text: String, options: NSRegularExpression.Options = [.dotMatchesLineSeparators]) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), match.numberOfRanges > 1 else {
            return nil
        }
        let range = match.range(at: 1)
        guard range.location != NSNotFound else { return nil }
        return ns.substring(with: range)
    }

    static func allCaptures(pattern: String, in text: String, options: NSRegularExpression.Options = [.dotMatchesLineSeparators]) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            let range = match.range(at: 1)
            guard range.location != NSNotFound else { return nil }
            return ns.substring(with: range)
        }
    }
}

/// Extracts and rewrites text inside OOXML paragraph containers (`<w:p>` for Word, `<a:p>` for PowerPoint).
///
/// Text replacement works run-by-run first. If a match spans multiple runs, the whole
/// paragraph's text is collapsed into its first text node, preserving paragraph-level
/// formatting but not intra-paragraph run formatting. This trade-off is documented in
/// docs/architecture.md.
enum OOXMLParagraphEditor {
    struct TextNode {
        let fullRange: NSRange
        let openRange: NSRange
        let contentRange: NSRange
        let openTag: String
        let content: String
        let unescaped: String
    }

    static func paragraphRanges(in xml: String, paragraphTag: String) -> [NSRange] {
        let escaped = NSRegularExpression.escapedPattern(for: paragraphTag)
        let pattern = "<\(escaped)(?:\\s[^>]*)?>[\\s\\S]*?</\(escaped)>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = xml as NSString
        return regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)).map { $0.range }
    }

    static func textNodes(in block: String, textTag: String) -> [TextNode] {
        let escaped = NSRegularExpression.escapedPattern(for: textTag)
        let pattern = "(<\(escaped)(?:\\s[^>]*)?>)([\\s\\S]*?)(</\(escaped)>)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = block as NSString
        return regex.matches(in: block, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let full = match.range
            let open = match.range(at: 1)
            let contentRange = match.range(at: 2)
            let openTag = ns.substring(with: open)
            let content = ns.substring(with: contentRange)
            return TextNode(fullRange: full,
                            openRange: open,
                            contentRange: contentRange,
                            openTag: openTag,
                            content: content,
                            unescaped: XMLSupport.unescape(content))
        }
    }

    static func paragraphText(of block: String, textTag: String) -> String {
        textNodes(in: block, textTag: textTag).map(\.unescaped).joined()
    }

    static func extractText(from xml: String, paragraphTag: String, textTag: String) -> String {
        let ns = xml as NSString
        var lines: [String] = []
        for range in paragraphRanges(in: xml, paragraphTag: paragraphTag) {
            let block = ns.substring(with: range)
            lines.append(paragraphText(of: block, textTag: textTag))
        }
        return lines.joined(separator: "\n")
    }

    struct Replacement {
        var oldText: String
        var newText: String
        var replaceAll: Bool
        var done: Bool = false
    }

    static func applyReplacements(to block: String, textTag: String, replacements: inout [Replacement]) -> (block: String, applied: Int) {
        var applied = 0
        let closingTag = "</\(textTag)>"
        let ns = block as NSString
        let nodes = textNodes(in: block, textTag: textTag)

        // Pass 1: replace within individual text nodes.
        var pass1 = ""
        var cursor = 0
        for node in nodes {
            let prefixRange = NSRange(location: cursor, length: node.fullRange.location - cursor)
            pass1 += ns.substring(with: prefixRange)

            var text = node.unescaped
            var changed = false
            for index in replacements.indices where !replacements[index].done && !replacements[index].oldText.isEmpty {
                let old = replacements[index].oldText
                guard text.contains(old) else { continue }
                let new = replacements[index].newText
                if replacements[index].replaceAll {
                    var searchStart = text.startIndex
                    while let range = text.range(of: old, range: searchStart..<text.endIndex) {
                        text.replaceSubrange(range, with: new)
                        applied += 1
                        searchStart = text.index(range.lowerBound, offsetBy: new.count)
                        if searchStart > text.endIndex || old.isEmpty { break }
                    }
                    changed = true
                } else if let range = text.range(of: old) {
                    text.replaceSubrange(range, with: new)
                    applied += 1
                    replacements[index].done = true
                    changed = true
                }
            }

            if changed {
                let openTag = ensurePreserveSpace(node.openTag)
                pass1 += openTag + XMLSupport.escape(text) + closingTag
            } else {
                pass1 += ns.substring(with: node.fullRange)
            }
            cursor = node.fullRange.location + node.fullRange.length
        }
        pass1 += ns.substring(from: cursor)

        // Pass 2: matches that span multiple runs. Collapse the paragraph text into the first text node.
        let ns2 = pass1 as NSString
        let nodes2 = textNodes(in: pass1, textTag: textTag)
        var paragraphText = nodes2.map(\.unescaped).joined()
        var collapseNeeded = false
        for index in replacements.indices where !replacements[index].done && !replacements[index].oldText.isEmpty {
            let old = replacements[index].oldText
            guard paragraphText.contains(old) else { continue }
            let new = replacements[index].newText
            if replacements[index].replaceAll {
                var searchStart = paragraphText.startIndex
                while let range = paragraphText.range(of: old, range: searchStart..<paragraphText.endIndex) {
                    paragraphText.replaceSubrange(range, with: new)
                    applied += 1
                    searchStart = paragraphText.index(range.lowerBound, offsetBy: new.count)
                    if searchStart > paragraphText.endIndex || old.isEmpty { break }
                }
                replacements[index].done = true
                collapseNeeded = true
            } else if let range = paragraphText.range(of: old) {
                paragraphText.replaceSubrange(range, with: new)
                applied += 1
                replacements[index].done = true
                collapseNeeded = true
            }
        }

        guard collapseNeeded, !nodes2.isEmpty else {
            return (pass1, applied)
        }

        var pass2 = ""
        var cursor2 = 0
        for (idx, node) in nodes2.enumerated() {
            let prefixRange = NSRange(location: cursor2, length: node.fullRange.location - cursor2)
            pass2 += ns2.substring(with: prefixRange)
            let openTag = ensurePreserveSpace(node.openTag)
            let content = idx == 0 ? XMLSupport.escape(paragraphText) : ""
            pass2 += openTag + content + closingTag
            cursor2 = node.fullRange.location + node.fullRange.length
        }
        pass2 += ns2.substring(from: cursor2)
        return (pass2, applied)
    }

    static func replace(in xml: String, paragraphTag: String, textTag: String, replacements: [TextReplacement]) -> (xml: String, applied: Int) {
        guard !replacements.isEmpty else { return (xml, 0) }
        var pending = replacements.map { Replacement(oldText: $0.oldText, newText: $0.newText, replaceAll: $0.replaceAll) }
        let ns = xml as NSString
        let ranges = paragraphRanges(in: xml, paragraphTag: paragraphTag)
        var output = ""
        var cursor = 0
        var applied = 0
        for range in ranges {
            if range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            let block = ns.substring(with: range)
            let (newBlock, count) = applyReplacements(to: block, textTag: textTag, replacements: &pending)
            output += newBlock
            applied += count
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return (applied > 0 ? output : xml, applied)
    }

    private static func ensurePreserveSpace(_ openTag: String) -> String {
        guard openTag.hasSuffix(">") else { return openTag }
        if openTag.contains("xml:space=") { return openTag }
        return String(openTag.dropLast()) + " xml:space=\"preserve\">"
    }
}