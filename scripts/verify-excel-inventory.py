# /// script
# requires-python = ">=3.11"
# dependencies = ["openpyxl==3.1.5"]
# ///
"""Check workbook classification against native Excel using disposable fixtures."""
import argparse
from hashlib import sha256
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import time
from uuid import uuid4

from profile_scratch import temporary_root

from openpyxl import Workbook


def excel(source, *args):
    script = 'on run argv\ntell application id "com.microsoft.Excel"\n' + source + '\nend tell\nend run'
    return subprocess.run(["osascript", "-", *args], input=script, text=True,
                          capture_output=True, check=True, timeout=20).stdout.strip()


def check(binary, expected):
    output = subprocess.check_output([binary, "probe"], text=True, timeout=20)
    actual = next((line for line in output.splitlines() if line.startswith("Excel workbook")), "")
    if actual != "Excel workbooks: " + expected:
        raise RuntimeError(f"Expected {expected}. Probe reported {actual!r}")


def verify(binary, folder):
    running = subprocess.check_output(["osascript", "-e", 'application id "com.microsoft.Excel" is running'],
                                      text=True).strip()
    if running != "true" or excel("return count workbooks") != "0":
        raise SystemExit("Run the fixture with Excel open and no workbooks.")
    check(binary, "0 open")
    token = uuid4().hex
    original = folder / f"office-resume-{token}.xlsx"
    book = Workbook()
    book.active["A1"] = 5
    book.active["A2"] = "=A1*2"
    book.save(original)
    before = sha256(original.read_bytes()).digest()
    unnamed = None
    try:
        subprocess.run(["open", "-g", "-b", "com.microsoft.Excel", str(original)], check=True)
        for _ in range(50):
            if excel("return exists workbook (item 1 of argv)", original.name) == "true":
                break
            time.sleep(0.1)
        check(binary, "1 saved, 0 with unsaved changes, 0 never saved, 0 unresolved")
        unnamed = excel("set fixture to make new workbook\nreturn name of fixture")
        check(binary, "1 saved, 0 with unsaved changes, 1 never saved, 0 unresolved")
        excel('set value of range "A1" of worksheet 1 of workbook (item 1 of argv) to 42', original.name)
        excel('set formula of range "A1" of worksheet 1 of workbook (item 1 of argv) to "=7*6"', unnamed)
        check(binary, "0 saved, 1 with unsaved changes, 1 never saved, 0 unresolved")
        if excel('return value of range "A2" of worksheet 1 of workbook (item 1 of argv)', original.name) != "84.0":
            raise RuntimeError("The named workbook lost its in-memory formula or edit")
        if excel('return value of range "A1" of worksheet 1 of workbook (item 1 of argv)', unnamed) != "42.0":
            raise RuntimeError("The untitled workbook lost its in-memory formula")
        if sha256(original.read_bytes()).digest() != before:
            raise RuntimeError("The probe changed the named workbook on disk")
        print("PASS: Excel " + excel("return version") + " reported saved, edited and never-saved workbooks. "
              "In-memory formulas recalculated and the original file retained its checksum.")
    finally:
        for name in (unnamed, original.name):
            if name:
                excel("if exists workbook (item 1 of argv) then close workbook (item 1 of argv) saving no", name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory(dir=temporary_root(), prefix="office-resume-excel-") as directory:
        verify(args.binary.resolve(strict=True), Path(directory))
