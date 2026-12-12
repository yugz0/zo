import AppKit
import QuickLookUI
import SwiftUI

/// Visionneuses de l'encoche : un fichier rendu par une tâche s'y lit sans ouvrir d'app.
/// Markdown rendu ici (titres, listes, code, tableaux), CSV et TSV en grille, Excel et Numbers par Aperçu (Quick Look).
enum Viewer {
    enum Kind: Equatable { case markdown, table(separator: Character), quickLook, none }

    enum Block: Equatable {
        case heading(Int, String)
        case paragraph(String)
        case item(marker: String, text: String)
        case code(String)
        case table([[String]])
        case rule
    }

    static func kind(_ url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "md", "markdown", "txt": return .markdown
        case "csv": return .table(separator: ",")
        case "tsv": return .table(separator: "\t")
        case "xlsx", "xls", "numbers": return .quickLook
        default: return .none
        }
    }

    /// Texte du fichier, 512 Ko au plus (au-delà, l'app du Mac fait mieux).
    static func text(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), data.count <= 512 * 1024 else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Découpe un Markdown en blocs (fonction pure, testée).
    static func blocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]?
        var rows: [[String]] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
            if !rows.isEmpty { blocks.append(.table(rows)); rows = [] }
        }
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code?.append(raw); continue }
            if line.hasPrefix("|") {
                if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
                var cells = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if cells.first == "" { cells.removeFirst() }
                if cells.last == "" { cells.removeLast() }
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { rows.append(cells) }
                continue
            }
            if !rows.isEmpty { blocks.append(.table(rows)); rows = [] }
            if line.isEmpty { flush(); continue }
            if let hashes = line.firstIndex(where: { $0 != "#" }), hashes != line.startIndex, hashes.utf16Offset(in: line) <= 6,
               line[hashes] == " " {
                flush()
                blocks.append(.heading(hashes.utf16Offset(in: line), String(line[hashes...]).trimmingCharacters(in: .whitespaces)))
            } else if ["---", "***", "___"].contains(line) {
                flush(); blocks.append(.rule)
            } else if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
                flush(); blocks.append(.item(marker: "•", text: String(line.dropFirst(2))))
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), dot != line.startIndex,
                      line[line.index(after: dot)...].first == " " {
                flush(); blocks.append(.item(marker: String(line[...dot]), text: String(line[line.index(dot, offsetBy: 2)...])))
            } else {
                paragraph.append(line)
            }
        }
        if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    /// Lignes d'un CSV ou TSV, guillemets compris (fonction pure, testée).
    static func table(_ text: String, separator: Character) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], cell = ""
        var quoted = false
        var characters = Array(text)[...]
        while let c = characters.popFirst() {
            if quoted {
                if c == "\"" { if characters.first == "\"" { cell.append("\""); characters.removeFirst() } else { quoted = false } }
                else { cell.append(c) }
            } else if c == "\"" && cell.isEmpty { quoted = true }
            else if c == separator { row.append(cell); cell = "" }
            else if c == "\n" || c == "\r\n" || c == "\r" { row.append(cell); rows.append(row); row = []; cell = "" }
            else { cell.append(c) }
        }
        if !cell.isEmpty || !row.isEmpty { row.append(cell); rows.append(row) }
        return rows.filter { !($0.count == 1 && $0[0].isEmpty) }
    }
}

/// Onglet de l'encoche qui montre un fichier.
struct NotchViewerTab: View {
    @ObservedObject var model: NotchModel
    let url: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TabHeader(title: url.lastPathComponent, back: .home, model: model) {
                ZoLink(title: "Ouvrir dans l'app") { NSWorkspace.shared.open(url) }
            }
            switch Viewer.kind(url) {
            case .markdown:
                ScrollView { MarkdownView(blocks: Viewer.blocks(Viewer.text(url) ?? "Fichier trop gros ou illisible ici.")) }
            case .table(let separator):
                TableGrid(rows: Viewer.table(Viewer.text(url) ?? "", separator: separator))
            case .quickLook:
                QuickLookView(url: url).clipShape(RoundedRectangle(cornerRadius: 12))
            case .none:
                Text("Ce fichier s'ouvre dans son app.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            }
        }
    }
}

private struct MarkdownView: View {
    let blocks: [Viewer.Block]

    private func inline(_ text: String) -> Text {
        let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return Text(parsed ?? AttributedString(text))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .heading(let level, let text):
                    inline(text).font(.system(size: level == 1 ? 17 : level == 2 ? 15 : 13, weight: .semibold)).foregroundStyle(.white)
                        .padding(.top, index == 0 ? 0 : 4)
                case .paragraph(let text):
                    inline(text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                case .item(let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker).font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                        inline(text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                    }
                case .code(let text):
                    Text(text).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                case .table(let rows):
                    TableGrid(rows: rows)
                case .rule:
                    Divider().overlay(Color.white.opacity(0.15))
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Grille d'un tableau : première ligne en en-tête, 200 lignes et 30 colonnes au plus.
private struct TableGrid: View {
    let rows: [[String]]

    var body: some View {
        let shown = Array(rows.prefix(200)).map { Array($0.prefix(30)) }
        ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                ForEach(shown.indices, id: \.self) { index in
                    GridRow {
                        ForEach(shown[index].indices, id: \.self) { column in
                            Text(shown[index][column]).font(.system(size: 11, weight: index == 0 ? .semibold : .regular))
                                .foregroundStyle(.white.opacity(index == 0 ? 1 : 0.8)).lineLimit(2).frame(maxWidth: 220, alignment: .leading)
                        }
                    }
                    if index == 0 { Divider().overlay(Color.white.opacity(0.15)) }
                }
            }
            .textSelection(.enabled)
            .padding(8)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
        .overlay(alignment: .bottomTrailing) {
            if rows.count > 200 { Text("\(rows.count) lignes, 200 montrées").font(.system(size: 10)).foregroundStyle(.white.opacity(0.4)).padding(6) }
        }
    }
}

/// Aperçu de macOS pour ce qu'on ne rend pas soi-même (Excel, Numbers).
private struct QuickLookView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .compact)!
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) { view.previewItem = url as NSURL }
}
