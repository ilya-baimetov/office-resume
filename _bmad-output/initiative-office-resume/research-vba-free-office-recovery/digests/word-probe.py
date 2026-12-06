# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0"]
# ///
"""Native Word research fixture. Only the two disposable document cases are touched."""
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4
from hashlib import sha256
import subprocess
from docx import Document


def script(body, *args):
    return subprocess.run(["osascript", "-", *map(str, args)], input=body, text=True,
                          capture_output=True, timeout=25, check=True).stdout.strip()


def word(body, *args):
    return script('on run argv\ntell application "Microsoft Word"\n' + body + '\nend tell\nend run', *args)


def open_doc(p):
    subprocess.run(["open", "-g", "-b", "com.microsoft.Word", str(p)], check=True)
    word("""repeat 60 times
        if exists document (item 1 of argv) then return
        delay 0.1
    end repeat
    error "Fixture unavailable" """, p.name)


def clean_document(name, folder, token):
    word("""if exists document (item 1 of argv) then
        set d to document (item 1 of argv)
        if path of d is "" then
            if (content of text object of d as text) contains (item 3 of argv) then close d saving no
        else if (POSIX path of ((full name of d) as alias)) starts with (item 2 of argv) then
            close d saving no
        end if
    end if""", name, str(folder) + "/", token)


def probe(folder, untitled):
    token = uuid4().hex
    orig, stage = (folder / (token + suffix) for suffix in ("-original.docx", "-private.docx"))
    seed = Document()
    seed.add_paragraph("base-" + token)
    seed.sections[0].header.paragraphs[0].text = "header-" + token
    seed.save(orig)
    original_hash = sha256(orig.read_bytes()).digest()
    Document().save(stage)
    names = [orig.name, stage.name]
    try:
        open_doc(stage)
        clean_document(stage.name, folder, token)
        open_doc(orig)
        source = orig.name
        if untitled:
            source = word("set d to create new document attached template (item 1 of argv)\nreturn name of d", orig)
            names.append(source)
            clean_document(orig.name, folder, token)
        if untitled:
            assert word('return path of document (item 1 of argv) is ""', source) == "true"
        else:
            assert word('return POSIX path of ((full name of document (item 1 of argv)) as alias)', source) == str(orig)
        word("""set d to document (item 1 of argv)
            set content of text object of d to (item 2 of argv)
            set bold of font object of text object of d to true
            if saved of d then error "Expected unsaved changes"
            save as d file name (item 3 of argv) file format format document add to recent files false
        """, source, "before-" + token, stage)
        actual = word("return POSIX path of ((full name of document (item 1 of argv)) as alias)", stage.name)
        assert actual == str(stage)
        assert Document(stage).paragraphs[0].text == "before-" + token
        assert Document(stage).sections[0].header.paragraphs[0].text == "header-" + token
        word("""set d to document (item 1 of argv)
            set content of text object of d to (item 2 of argv)
            set bold of font object of text object of d to true
        """, stage.name, "late-" + token)
        assert Document(stage).paragraphs[0].text == "before-" + token
        word("""set d to document (item 1 of argv)
            if (POSIX path of ((full name of d) as alias)) is not (item 2 of argv) then error "Wrong document"
            close d saving yes""", stage.name, stage)
        result = Document(stage)
        assert result.paragraphs[0].text == "late-" + token and result.paragraphs[0].runs[0].bold
        assert result.sections[0].header.paragraphs[0].text == "header-" + token
        assert sha256(orig.read_bytes()).digest() == original_hash
        assert word("return exists document (item 1 of argv)", stage.name) == "false"
        print(("Untitled" if untitled else "Named") + ": live window rebound to private DOCX; close saved late bold text and header; original hash unchanged.", flush=True)
    finally:
        for name in reversed(names):
            clean_document(name, folder, token)


def probe_direct_close(folder):
    token = uuid4().hex
    original = folder / (token + "-direct.docx")
    target = folder / (token + "-requested.docx")
    def make(path, text):
        d = Document()
        d.add_paragraph(text)
        d.save(path)
    make(original, "original-" + token)
    make(target, "unused-" + token)
    try:
        open_doc(target)
        clean_document(target.name, folder, token)
        open_doc(original)
        word('set content of text object of document (item 1 of argv) to (item 2 of argv)',
             original.name, "late-" + token)
        # Resolve the destination before entering Word's terminology context.
        script('''on run argv
            set exactFile to (POSIX file (item 2 of argv)) as alias
            tell application "Microsoft Word"
                set d to document (item 1 of argv)
                close d saving yes saving in exactFile
            end tell
        end run''', original.name, target)
        print("Direct close of a named document: late edit in original =", Document(original).paragraphs[0].text == "late-" + token,
              "; requested destination retained sentinel =", Document(target).paragraphs[0].text == "unused-" + token, flush=True)
    finally:
        for p in (original, target):
            clean_document(p.name, folder, token)


if __name__ == "__main__":
    was_open = script('application id "com.microsoft.Word" is running') == "true"
    if was_open and word("return count documents") != "0":
        raise SystemExit("Word has open documents; skipped native experiment.")
    temp = Path.home() / ".OfficeResume/Temp"
    temp.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        with TemporaryDirectory(dir=temp) as run:
            for untitled in (False, True):
                probe(Path(run), untitled)
            probe_direct_close(Path(run))
    finally:
        if not was_open and script('application id "com.microsoft.Word" is running') == "true":
            word("if (count documents) is 0 then quit saving ask")
