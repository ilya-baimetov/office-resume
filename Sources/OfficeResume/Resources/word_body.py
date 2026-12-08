"""Check lossless eligibility and verify native Word's restored paragraphs."""
import os
import sys
import zipfile
from pathlib import Path
from urllib.parse import unquote
from xml.etree import ElementTree as ET

W = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
PKG = "{http://schemas.microsoft.com/office/2006/xmlPackage}"
XML_SPACE = "{http://www.w3.org/XML/1998/namespace}space"
MC = "{http://schemas.openxmlformats.org/markup-compatibility/2006}Ignorable"
WORD14 = "{http://schemas.microsoft.com/office/word/2010/wordml}"
DOC = "word/document.xml"
IGNORED_ATTR = {WORD14 + "paraId", WORD14 + "textId", MC}
TOGGLE_PROPS = {W + "b", W + "bCs", W + "i", W + "iCs"}
MAX_EXPANDED = 512 * 1024 * 1024


def toggle_enabled(elem):
    val = elem.attrib.get(W + "val")
    if val is None:
        return True
    return val.lower() not in ("false", "0", "off")


def normalize_run_props(props):
    if props is None:
        return ()
    result = []
    for p in props:
        if p.tag not in {W + "b", W + "bCs", W + "i", W + "iCs", W + "lang", W + "noProof"} or len(p):
            raise ValueError("unsupported character formatting")
        if p.tag in TOGGLE_PROPS:
            result.append((p.tag, toggle_enabled(p)))
        elif p.tag == W + "noProof":
            if toggle_enabled(p):
                result.append((p.tag, ()))
        else:
            result.append((p.tag, tuple(sorted(p.attrib.items()))))
    return tuple(sorted(result))


def read_bounded(package, name, budget):
    with package.open(name) as stream:
        data = stream.read(budget + 1)
    if len(data) > budget:
        raise ValueError("document exceeds package verification limits")
    return data


def semantic(element):
    # Office can change namespace prefixes, indentation and revision bookkeeping on export.
    attrs = sorted((k, v) for k, v in element.attrib.items()
                   if k not in IGNORED_ATTR and not k.startswith(W + "rsid"))
    text = element.text or ""
    children = [c for c in element if c.tag != W + "proofErr"]
    mixed = bool(text.strip()) or any((child.tail or "").strip() for child in element)
    if list(element) and not mixed:
        text = ""
    # A child tail can carry user data in a custom XML part with mixed content.
    # Purely element-based Office XML can differ only in serialization indentation.
    return element.tag, attrs, text, [semantic(c) + ((c.tail or "") if mixed else "",) for c in children]


def simple_body(root):
    body = root.find(W + "body")
    if body is None or len(root) != 1:
        raise ValueError("document has an unsupported body")
    paragraphs = []
    paragraphs_props = []
    section = None
    for item in body:
        if item.tag == W + "sectPr" and item is body[-1]:
            section = semantic(item)
            continue
        if item.tag != W + "p":
            raise ValueError("only text paragraphs can attach to an original")
        paragraphs_props.append(None)
        runs = []
        for run in item:
            if run.tag == W + "pPr":
                normalized = []
                for child in run:
                    if child.tag == W + "rPr":
                        # Normalize toggle values in terminal paragraph mark properties.
                        items = []
                        for p in child:
                            if p.tag in TOGGLE_PROPS and not len(p):
                                items.append((p.tag, [(W + "val", str(toggle_enabled(p)))], "", []))
                            else:
                                items.append(semantic(p))
                        if items:
                            normalized.append((W + "rPr", [], "", sorted(items)))
                    else:
                        normalized.append(semantic(child))
                paragraphs_props[-1] = (run.tag, sorted((k, v) for k, v in run.attrib.items()
                                                        if k not in IGNORED_ATTR and not k.startswith(W + "rsid")),
                                        "", normalized) if normalized or run.attrib else None
                continue
            if run.tag == W + "proofErr":
                continue
            if run.tag != W + "r":
                raise ValueError("paragraph contains fields, references, revisions or other markup")
            props = run.find(W + "rPr")
            style = normalize_run_props(props)
            segment = ""
            for part in run:
                if part is props:
                    continue
                if part.tag != W + "t" or set(part.attrib) - {XML_SPACE} or len(part):
                    raise ValueError("unsupported paragraph content")
                segment += part.text or ""
            if segment:
                if runs and runs[-1][0] == style:
                    runs[-1] = style, runs[-1][1] + segment
                else:
                    runs.append((style, segment))
        paragraphs.append(runs)
    if not paragraphs:
        raise ValueError("document has no editable paragraphs")
    return paragraphs, paragraphs_props, section


def package_names(package):
    items = package.infolist()
    if len(items) > 8192 or sum(i.file_size for i in items) > MAX_EXPANDED:
        raise ValueError("document exceeds package verification limits")
    names = [i.filename for i in items if not i.is_dir()]
    if len(names) != len(set(names)):
        raise ValueError("duplicate package part")
    return set(names)


def part_signature(name, data):
    # Custom XML is user payload. Mixed text, spaces, comments and processing
    # instructions can be meaningful even when their surrounding markup is equal.
    if name.casefold().startswith("customxml/"):
        return ET.canonicalize(data, with_comments=True)
    root = ET.fromstring(data)
    if name == "docProps/core.xml":
        for child in list(root):
            if child.tag in {"{http://purl.org/dc/terms/}modified",
                             "{http://schemas.openxmlformats.org/package/2006/metadata/core-properties}revision",
                             "{http://schemas.openxmlformats.org/package/2006/metadata/core-properties}lastModifiedBy"}:
                root.remove(child)
    elif name == "docProps/app.xml":
        ns = "{http://schemas.openxmlformats.org/officeDocument/2006/extended-properties}"
        # Word generates a blank title index even for a document with no title.
        # Only this specific empty index is disposable. Keep real part titles.
        vt = "{http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes}"
        heading = root.find(ns + "HeadingPairs")
        titles = root.find(ns + "TitlesOfParts")
        if heading is not None and titles is not None:
            pairs = [(node.tag, node.text or "") for node in heading.iter() if not len(node)]
            entries = [(node.tag, node.text or "") for node in titles.iter() if not len(node)]
            if pairs == [(vt + "lpstr", "Title"), (vt + "i4", "1")] and entries == [(vt + "lpstr", "")]:
                root.remove(heading)
                root.remove(titles)
        for child in list(root):
            if child.tag in {ns + tag for tag in ("Pages", "Words", "Characters", "CharactersWithSpaces",
                                                   "Lines", "Paragraphs", "TotalTime")}:
                root.remove(child)
    elif name == "word/settings.xml":
        for child in list(root):
            if child.tag in {W + "rsids", W + "proofState", W + "zoom"}:
                root.remove(child)
    if name.endswith(".rels") or name == "[Content_Types].xml":
        root[:] = sorted(root, key=lambda e: tuple(sorted(e.attrib.items())))
    return semantic(root)


def part_types(package, names):
    ct = "{http://schemas.openxmlformats.org/package/2006/content-types}"
    root = ET.fromstring(read_bounded(package, "[Content_Types].xml", MAX_EXPANDED))
    defaults = {e.attrib["Extension"].lower(): e.attrib["ContentType"] for e in root.findall(ct + "Default")}
    overrides = {unquote(e.attrib["PartName"]).lstrip("/").casefold(): e.attrib["ContentType"]
                 for e in root.findall(ct + "Override")}
    result = {}
    for n in names - {"[Content_Types].xml"}:
        override = overrides.get(unquote(n).lstrip("/").casefold())
        if override is not None:
            result[n] = override
        elif "." in n.rsplit("/", 1)[-1]:
            result[n] = defaults[n.rsplit(".", 1)[-1].lower()]
        else:
            result[n] = defaults.get("", "")
    return result


def paragraph_formats_match(before, after):
    def mark_only(props):
        return props is None or (len(props[3]) == 1 and props[3][0][0] == W + "rPr" and
                                 all(x[0] in TOGGLE_PROPS for x in props[3][0][3]))
    return before == after or (all(mark_only(p) for p in before) and all(mark_only(p) for p in after))


def restore_strategy(original, captured):
    try:
        with zipfile.ZipFile(original) as base, zipfile.ZipFile(captured) as snapshot:
            names = package_names(base)
            if names != package_names(snapshot) or part_types(base, names) != part_types(snapshot, names):
                return None
            remaining = MAX_EXPANDED
            for name in names - {DOC, "[Content_Types].xml"}:
                a = read_bounded(base, name, remaining)
                remaining -= len(a)
                b = read_bounded(snapshot, name, MAX_EXPANDED)
                if a == b:
                    continue
                if not name.endswith((".xml", ".rels")) or part_signature(name, a) != part_signature(name, b):
                    return None
            base_doc = ET.fromstring(read_bounded(base, DOC, MAX_EXPANDED))
            snapshot_doc = ET.fromstring(read_bounded(snapshot, DOC, MAX_EXPANDED))
            if semantic(base_doc) == semantic(snapshot_doc):
                return "clean"
            before = simple_body(base_doc)
            after = simple_body(snapshot_doc)
            if "word/settings.xml" in names:
                tracking = ET.fromstring(base.read("word/settings.xml")).find(W + "trackRevisions")
                if tracking is not None and tracking.get(W + "val", "true") not in ("false", "0", "off"):
                    return None
            # Word transfers the formatted ranges and explicitly reapplies terminal mark
            # emphasis. The original already supplies the unchanged document-level parts.
            if before[2] == after[2] and paragraph_formats_match(before[1], after[1]):
                return "attach"
    except (ET.ParseError, KeyError, ValueError, zipfile.BadZipFile):
        pass
    return None


def can_restore_original(original, captured):
    return restore_strategy(original, captured) is not None


def verify_live(captured, reply):
    size = os.stat(reply).st_size
    if not 0 < size <= MAX_EXPANDED:
        raise ValueError("invalid Word restore response length")
    if zipfile.is_zipfile(reply):
        with zipfile.ZipFile(reply) as exported, zipfile.ZipFile(captured) as expected:
            package_names(exported)
            if simple_body(ET.fromstring(read_bounded(exported, DOC, MAX_EXPANDED))) != simple_body(ET.fromstring(read_bounded(expected, DOC, MAX_EXPANDED))):
                raise ValueError("live Word text, formatting or layout differs from the capture")
        return
    # Interrupted restores from earlier versions can carry a Flat OPC proof.
    with open(reply, "rb") as f:
        status = f.readline(512).rstrip(b"\r\n")
        if status != b"VERIFY":
            raise ValueError(status.decode(errors="replace") or "missing Word response")
        flat = ET.parse(f).getroot()
    parts = [part for part in flat.findall(PKG + "part")
             if part.get(PKG + "name") == "/" + DOC]
    if len(parts) != 1:
        raise ValueError("Word returned an ambiguous live main document")
    live = parts[0].find(PKG + "xmlData/" + W + "document")
    with zipfile.ZipFile(captured) as z:
        if live is None or simple_body(live) != simple_body(ET.fromstring(z.read(DOC))):
            raise ValueError("live Word text, formatting or layout differs from the capture")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "verify" and len(sys.argv) == 4:
            verify_live(Path(sys.argv[2]), Path(sys.argv[3]))
        elif sys.argv[1] == "eligible" and len(sys.argv) == 4:
            strategy = restore_strategy(Path(sys.argv[2]), Path(sys.argv[3]))
            if not strategy:
                raise ValueError("original has unsupported changes beyond simple formatted text")
            print(strategy)
        else:
            raise ValueError("unknown Word verification command")
    except Exception as e:
        sys.exit(str(e))
