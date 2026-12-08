import tempfile
import unittest
import zipfile
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from profile_scratch import temporary_root

sys.path.insert(0, str(Path(__file__).parents[1] / "Sources/OfficeResume/Resources"))
from word_body import can_restore_original, part_signature, restore_strategy, verify_live

WORD = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
PKG = 'http://schemas.microsoft.com/office/2006/xmlPackage'
CT = 'http://schemas.openxmlformats.org/package/2006/content-types'
MIME = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml'


def main_xml(text, bold=False, terminal=False):
    mark = '<w:pPr><w:rPr><w:b/></w:rPr></w:pPr>' if terminal else ''
    fmt = '<w:rPr><w:b/></w:rPr>' if bold else ''
    return (f'<w:document xmlns:w="{WORD}"><w:body><w:p>{mark}<w:r>{fmt}<w:t>'
            f'{text}</w:t></w:r></w:p><w:sectPr/></w:body></w:document>')


class WordBodyTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(dir=temporary_root())
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)

    def package(self, name, document, style='same', explicit_types=False, style_xml=None):
        path = self.root / name
        with zipfile.ZipFile(path, 'w') as z:
            types = ('<Override PartName="/word/styles.xml" ContentType="application/xml"/>'
                     if explicit_types else '<Default Extension="xml" ContentType="application/xml"/>')
            z.writestr('[Content_Types].xml', f'<Types xmlns="{CT}">{types}'
                       f'<Override PartName="/word/document.xml" ContentType="{MIME}"/></Types>')
            z.writestr('word/document.xml', document)
            z.writestr('word/styles.xml', style_xml or f'<w:styles xmlns:w="{WORD}"><w:name w:val="{style}"/></w:styles>')
        return path

    def test_clean_and_formatted_edits(self):
        a = self.package('a.docx', main_xml('base'))
        b = self.package('b.docx', main_xml('base'), explicit_types=True)
        self.assertEqual(restore_strategy(a, b), 'clean')
        c = self.package('c.docx', main_xml('final', True, True), explicit_types=True)
        self.assertEqual(restore_strategy(a, c), 'attach')

    def test_background_word_proofing_preserves_clean_identity(self):
        base = self.package("original.docx", main_xml("text"))
        text = main_xml("text").replace("<w:r>", '<w:proofErr w:type="spellStart"/><w:r>')
        marked = self.package("live.docx", text)
        self.assertEqual(restore_strategy(base, marked), "clean")

    def test_custom_xml_text_after_child_is_preserved(self):
        a = self.package('a.docx', main_xml('base'))
        b = self.package('b.docx', main_xml('final'))
        for path, suffix in ((a, "paid"), (b, "overdue")):
            with zipfile.ZipFile(path, "a") as z:
                z.writestr("customXml/item1.xml", f"<invoice>status <label/> {suffix}</invoice>")
        self.assertFalse(can_restore_original(a, b))
        self.assertNotEqual(part_signature("customXml/item1.xml", b"<a><b>x</b> <c>y</c></a>"),
                            part_signature("customXml/item1.xml", b"<a><b>x</b><c>y</c></a>"))

    def test_part_or_object_changes_are_unresolved(self):
        a = self.package('a.docx', main_xml('base'))
        b = self.package('b.docx', main_xml('final'), style='new')
        c = self.package('c.docx', main_xml('final').replace('<w:r>', '<w:r><w:drawing/>'))
        self.assertFalse(can_restore_original(a, b))
        self.assertFalse(can_restore_original(a, c))

    def test_live_verifier_checks_run_and_terminal_mark_formatting(self):
        captured = self.package('final.docx', main_xml('North', True, True))
        reply = self.root / 'reply'
        for bold, terminal, should_pass in [(True, True, True), (True, False, False), (False, True, False)]:
            reply.write_text(f'VERIFY\n<pkg:package xmlns:pkg="{PKG}"><pkg:part pkg:name="/word/document.xml">'
                             f'<pkg:xmlData>{main_xml("North", bold, terminal)}</pkg:xmlData>'
                             '</pkg:part></pkg:package>')
            if should_pass:
                verify_live(captured, reply)
            else:
                with self.assertRaisesRegex(ValueError, 'differs'):
                    verify_live(captured, reply)


    def test_exported_docx_proof_requires_the_same_live_body(self):
        captured = self.package("captured.docx", main_xml("new", bold=True, terminal=True))
        proof = self.package("proof.docx", main_xml("new", bold=True, terminal=True))
        verify_live(captured, proof)
        for xml in (main_xml("old", bold=True, terminal=True), main_xml("new", terminal=True),
                    main_xml("new", bold=True)):
            proof = self.package("proof.docx", xml)
            with self.assertRaises(ValueError):
                verify_live(captured, proof)

    def test_ooxml_boolean_toggle_normalization(self):
        explicit_true = (f'<w:document xmlns:w="{WORD}"><w:body><w:p>'
                         '<w:pPr><w:rPr><w:b w:val="1"/><w:i w:val="0"/></w:rPr></w:pPr>'
                         '<w:r><w:rPr><w:b w:val="true"/><w:i w:val="false"/></w:rPr><w:t>Hi</w:t></w:r>'
                         '</w:p><w:sectPr/></w:body></w:document>')
        shorthand_true = main_xml("Hi", bold=True, terminal=True).replace('<w:b/>', '<w:b/><w:i w:val="off"/>')
        captured = self.package("cap_bool.docx", shorthand_true)
        proof = self.package("proof_bool.docx", explicit_true)
        verify_live(captured, proof)

    def test_explicit_off_differs_from_inherited_emphasis(self):
        styles = (f'<w:styles xmlns:w="{WORD}"><w:style w:type="paragraph" w:styleId="Emphasis">'
                  '<w:rPr><w:i/><w:b/></w:rPr></w:style></w:styles>')
        for toggle in ("b", "i"):
            off = f'<w:rPr><w:{toggle} w:val="0"/></w:rPr>'
            inherited = main_xml("Hi").replace("<w:p>", '<w:p><w:pPr><w:pStyle w:val="Emphasis"/></w:pPr>')
            proof = self.package("inherited.docx", inherited, style_xml=styles)
            for explicit in (inherited.replace("<w:r>", "<w:r>" + off),
                             inherited.replace("</w:pPr>", off + "</w:pPr>")):
                captured = self.package("explicit-off.docx", explicit, style_xml=styles)
                with self.assertRaisesRegex(ValueError, "differs"):
                    verify_live(captured, proof)

    def test_part_types_handles_percent_encoded_and_extensionless_parts(self):
        a = self.package("enc_a.docx", main_xml("base"))
        b = self.package("enc_b.docx", main_xml("final"))
        for path in (a, b):
            with zipfile.ZipFile(path, "a") as z:
                z.writestr("word/media/image 1.png", b"\x89PNG")
                z.writestr("word/media/blob", b"data")
            # Rewrite [Content_Types].xml with percent-encoded Override and Default for png.
            with zipfile.ZipFile(path, "r") as zin:
                items = {name: zin.read(name) for name in zin.namelist()}
            items["[Content_Types].xml"] = (
                f'<Types xmlns="{CT}">'
                '<Default Extension="xml" ContentType="application/xml"/>'
                '<Override PartName="/word/document.xml" ContentType="' + MIME + '"/>'
                '<Override PartName="/word/media/image%201.png" ContentType="image/png"/>'
                '</Types>'
            ).encode()
            with zipfile.ZipFile(path, "w") as zout:
                for name, data in items.items():
                    zout.writestr(name, data)
        self.assertEqual(restore_strategy(a, b), "attach")


if __name__ == '__main__':
    unittest.main()
