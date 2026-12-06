import Foundation

private struct FragmentSheet: Decodable {
    let sheetName: String
    let firstRow, firstColumn: Int
    let cellRows: [[Cell]]

    struct Cell: Decodable {
        let cellText, cellFormula: String?
        let cellNumber: Double?
        let cellFlag: Bool?

        func xml(at address: String) -> String {
            let formula = cellFormula.map { "<f>" + xmlText(String($0.dropFirst())) + "</f>" } ?? ""
            if let cellNumber {
                return "<c r=\"\(address)\">\(formula)<v>\(cellNumber)</v></c>"
            }
            if let cellFlag {
                return "<c r=\"\(address)\" t=\"b\">\(formula)<v>\(cellFlag ? 1 : 0)</v></c>"
            }
            let text = xmlText(cellText ?? "")
            if !formula.isEmpty {
                return "<c r=\"\(address)\" t=\"str\">\(formula)<v>\(text)</v></c>"
            }
            guard !text.isEmpty else { return "" }
            return "<c r=\"\(address)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(text)</t></is></c>"
        }
    }

    func worksheetXML() throws -> String {
        guard (1...1_048_576).contains(firstRow), (1...16_384).contains(firstColumn),
              cellRows.count <= 1_048_577 - firstRow else { throw Failure("Invalid Excel fragment origin") }
        var data = ""
        for (offset, row) in cellRows.enumerated() {
            guard row.count <= 16_385 - firstColumn else { throw Failure("Invalid Excel fragment width") }
            let index = firstRow + offset
            let cells = row.enumerated().map { col, cell in
                cell.xml(at: columnLetters(firstColumn + col) + String(index))
            }.joined()
            if !cells.isEmpty { data += "<row r=\"\(index)\">\(cells)</row>" }
        }
        return "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>\(data)</sheetData></worksheet>"
    }
}

private func columnLetters(_ column: Int) -> String {
    var index = column, letters = ""
    while index > 0 {
        index -= 1
        letters = String(UnicodeScalar(65 + index % 26)!) + letters
        index /= 26
    }
    return letters
}

private func xmlText(_ value: String) -> String {
    let scalars = value.unicodeScalars.filter {
        $0.value == 9 || $0.value == 10 || $0.value == 13 ||
        ($0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff)
    }
    return String(String.UnicodeScalarView(scalars)).replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\r", with: "&#13;")
}

/// Expand a single seed worksheet/slide reference and retain unrelated package metadata.
private func expandReference(_ file: URL, xpath: String, attributes: [[String: String]]) throws {
    let document = try XMLDocument(contentsOf: file)
    let matches = try document.nodes(forXPath: xpath)
    guard matches.count == 1, let original = matches.first as? XMLElement,
          let parent = original.parent as? XMLElement else { throw Failure("Unexpected fragment seed in \(file.lastPathComponent)") }
    for values in attributes {
        let element = original.copy() as! XMLElement
        for (key, value) in values {
            guard let attribute = element.attributes?.first(where: { $0.name == key }) else {
                throw Failure("Missing fragment seed attribute \(key)")
            }
            attribute.stringValue = value
        }
        parent.addChild(element)
    }
    original.detach()
    try document.xmlData.write(to: file)
}

private func writeSheets(_ sheets: [FragmentSheet], to dir: URL) throws {
    guard !sheets.isEmpty else { throw Failure("No worksheets were exposed") }
    let numbers = sheets.indices.map { $0 + 1 }
    for (sheet, i) in zip(sheets, numbers) {
        let file = dir.appendingPathComponent("xl/worksheets/sheet\(i).xml")
        try Data(sheet.worksheetXML().utf8).write(to: file)
    }
    try expandReference(dir.appendingPathComponent("xl/workbook.xml"), xpath: "//*[local-name()='sheets']/*",
                        attributes: zip(sheets, numbers).map { ["name": $0.sheetName, "sheetId": String($1), "r:id": "sheet\($1)"] })
    try expandReference(dir.appendingPathComponent("xl/_rels/workbook.xml.rels"),
                        xpath: "//*[@Target='/xl/worksheets/sheet1.xml']",
                        attributes: numbers.map { ["Id": "sheet\($0)", "Target": "worksheets/sheet\($0).xml"] })
    try expandReference(dir.appendingPathComponent("[Content_Types].xml"),
                        xpath: "//*[@PartName='/xl/worksheets/sheet1.xml']",
                        attributes: numbers.map { ["PartName": "/xl/worksheets/sheet\($0).xml"] })
}

private func writeSlides(_ slides: [[String]], to dir: URL) throws {
    guard !slides.isEmpty else { throw Failure("No slides were exposed") }
    let first = dir.appendingPathComponent("ppt/slides/slide1.xml")
    let seed = try String(contentsOf: first, encoding: .utf8)
    guard let start = seed.range(of: "<p:sp>"), let end = seed.range(of: "</p:sp>", range: start.upperBound..<seed.endIndex) else {
        throw Failure("Missing text box in recovery slide")
    }
    let shapeRange = start.lowerBound..<end.upperBound
    let relationships = try Data(contentsOf: dir.appendingPathComponent("ppt/slides/_rels/slide1.xml.rels"))
    let numbers = slides.indices.map { $0 + 1 }
    for (texts, i) in zip(slides, numbers) {
        let band = 5_943_600 / max(1, texts.count)
        let shapes = texts.enumerated().map { index, text in
            let paragraphs = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n").map { line in
                    let runs = line.components(separatedBy: "\u{b}").map { "<a:r><a:t>" + xmlText($0) + "</a:t></a:r>" }
                    return "<a:p>" + runs.joined(separator: "<a:br/>") + "</a:p>"
                }.joined()
            return """
            <p:sp><p:nvSpPr><p:cNvPr id="\(index + 2)" name="TextBox \(index + 1)"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
            <p:spPr><a:xfrm><a:off x="365760" y="\(365760 + index * band)"/><a:ext cx="8229600" cy="\(band)"/></a:xfrm>
            <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
            <p:txBody><a:bodyPr/><a:lstStyle/>\(paragraphs)</p:txBody></p:sp>
            """
        }.joined()
        try Data(seed.replacingCharacters(in: shapeRange, with: shapes).utf8)
            .write(to: dir.appendingPathComponent("ppt/slides/slide\(i).xml"))
        if i > 1 { try relationships.write(to: dir.appendingPathComponent("ppt/slides/_rels/slide\(i).xml.rels")) }
    }
    try expandReference(dir.appendingPathComponent("ppt/presentation.xml"), xpath: "//*[local-name()='sldIdLst']/*",
                        attributes: numbers.map { ["id": String(255 + $0), "r:id": "slide\($0)"] })
    try expandReference(dir.appendingPathComponent("ppt/_rels/presentation.xml.rels"),
                        xpath: "//*[@Target='slides/slide1.xml']",
                        attributes: numbers.map { ["Id": "slide\($0)", "Target": "slides/slide\($0).xml"] })
    try expandReference(dir.appendingPathComponent("[Content_Types].xml"), xpath: "//*[@PartName='/ppt/slides/slide1.xml']",
                        attributes: numbers.map { ["PartName": "/ppt/slides/slide\($0).xml"] })
}

/// Package only the content exposed by the fallback. Previously written Office files open as before.
func editorFragmentPackage(_ app: Office, payload: Data, seed: URL, output: URL) throws {
    let source: URL
    if app == .powerpoint {
        guard let layout = Bundle.module.url(forResource: "fallback", withExtension: "pptx", subdirectory: "EditorSeeds") else {
            throw Failure("Missing recovery slide")
        }
        source = layout
    } else { source = seed }
    let fm = FileManager.default
    let temp = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
    let dir = temp.appendingPathComponent("package")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: temp) }
    _ = try editorTool("/usr/bin/unzip", ["-q", source.path, "-d", dir.path])
    switch app {
    case .excel: try writeSheets(JSONDecoder().decode([FragmentSheet].self, from: payload), to: dir)
    case .powerpoint: try writeSlides(JSONDecoder().decode([[String]].self, from: payload), to: dir)
    case .word:
        let rows = try JSONDecoder().decode([[String]].self, from: payload)
        guard rows.joined().contains(where: { !$0.isEmpty }) else { throw Failure("No editable text was exposed") }
        let lines = rows.flatMap { $0 }.flatMap { $0.components(separatedBy: .newlines) }
        let paragraphs = lines.map { "<w:p><w:r><w:t xml:space=\"preserve\">" + xmlText($0) + "</w:t></w:r></w:p>" }.joined()
        let member = dir.appendingPathComponent("word/document.xml")
        let xml = try String(contentsOf: member, encoding: .utf8)
        guard xml.contains("<w:body>") else { throw Failure("Unexpected recovery document layout") }
        try Data(xml.replacingOccurrences(of: "<w:body>", with: "<w:body>" + paragraphs).utf8).write(to: member)
    case .outlook: throw Failure("Expected a document editor")
    }
    let archive = temp.appendingPathComponent("editable.zip")
    _ = try editorTool("/usr/bin/zip", ["-q", "-r", archive.path, "."], work: dir)
    try Data(contentsOf: archive, options: .mappedIfSafe).write(to: output, options: .atomic)
}
