# /// script
# requires-python = ">=3.11"
# dependencies = ["openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Generate fallback files through Swift and inspect them with independent Office readers."""
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from openpyxl import load_workbook
from pptx import Presentation


def verify(folder):
    workbook = load_workbook(folder / "fragment.xlsx")
    assert workbook.sheetnames == ["First & <1>", "Other", "Empty"]
    first, other, empty = workbook.worksheets
    assert first["Z5"].value == 2.5 and first["Z5"].data_type == "n"
    assert first["AA5"].value == "=SUM(A1:A3)" and first["AA5"].data_type == "s"
    assert first["Z6"].value is None and first["Z7"].value == "=Z5*2"
    assert first["AA7"].value is True and empty["A1"].value is None
    assert other["A1"].value == "  00042  " and other["B1"].value == "='First & <1>'!Z7"
    values = load_workbook(folder / "fragment.xlsx", data_only=True)
    assert values.worksheets[0]["Z7"].value == values.worksheets[1]["B1"].value == 5
    slides = Presentation(folder / "fragment.pptx").slides
    assert [[s.text for s in slide.shapes] for slide in slides] == [
        ["Heading & title", "Line <1>\nLine 2"], [], ["Last 📄", ""]
    ]


if __name__ == "__main__":
    repo = Path(__file__).resolve().parents[1]
    sys.path.insert(0, str(repo / "scripts"))
    from profile_scratch import temporary_root
    scratch = os.environ.get("OFFICE_RESUME_BUILD_DIR")
    options = ["--scratch-path", scratch] if scratch else []
    with TemporaryDirectory(dir=temporary_root()) as directory:
        subprocess.run(["swift", "test", *options, "--filter", "EditorSessionTests/testFallbackPackagesPreserveEditableContent"],
                       cwd=repo,
                       env={**os.environ, "OFFICE_RESUME_FRAGMENT_TEST_OUTPUT": directory}, check=True)
        verify(Path(directory))
    print("Decoded workbook cells, formulas, caches, worksheets, slides and editable text boxes match.")
