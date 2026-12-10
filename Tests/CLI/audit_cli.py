"""Run with Python 3.9+ on macOS: python3 audit_cli.py /absolute/path/to/OCRStudio.
Each case uses its own temporary directory. Only standard library modules are used.
"""
import json
import os
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile
import zlib
from pathlib import Path
from xml.etree import ElementTree

BINARY = Path(sys.argv.pop(1)).resolve()
SENTENCE = "Ordinary document text for a complete audit."


def pdf(rotation=0, boxes=((0, 0, 360, 180),), crop=None):
    # A small, conventional text PDF with a real cross-reference table.
    page_ids = [4 + 2 * i for i in range(len(boxes))]
    objects = [b"<< /Type /Catalog /Pages 2 0 R >>",
               ("<< /Type /Pages /Count %d /Kids [%s] >>" %
                (len(boxes), " ".join("%d 0 R" % n for n in page_ids))).encode(),
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    for n, (x, y, right, top) in zip(page_ids, boxes):
        box = f"{x} {y} {right} {top}"
        clip = f"/CropBox [{crop}]" if crop else ""
        objects.append((f"<< /Type /Page /Parent 2 0 R /MediaBox [{box}] /Rotate {rotation} {clip} "
                        f"/Resources << /Font << /F1 3 0 R >> >> /Contents {n+1} 0 R >>").encode())
        stream = f"BT /F1 10 Tf {x+20} {y+35} Td ({SENTENCE}) Tj ET\n".encode()
        if crop:
            stream += b"BT /F1 10 Tf 20 150 Td (OUTSIDE THE VISIBLE PAGE) Tj ET\n"
        objects.append(b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"endstream")
    buf = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for i, obj in enumerate(objects, 1):
        offsets.append(len(buf))
        buf.extend(b"%d 0 obj\n" % i + obj + b"\nendobj\n")
    start = len(buf)
    buf.extend(b"xref\n0 %d\n0000000000 65535 f \n" % len(offsets))
    for offset in offsets[1:]:
        buf.extend(b"%010d 00000 n \n" % offset)
    buf.extend(b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" %
               (len(offsets), start))
    return bytes(buf)


def white_png(w=128, h=96):
    def chunk(kind, value):
        return struct.pack(">I", len(value)) + kind + value + struct.pack(">I", zlib.crc32(kind + value))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", w, h, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress((b"\0" + b"\xff" * w) * h)) + chunk(b"IEND", b""))


def tiff(frames=2, dpi=(72, 72)):
    # Uncompressed, 8-bit grayscale TIFF. All directory offsets are little-endian.
    width, height = 128, 96
    result = bytearray(b"II" + struct.pack("<HI", 42, 8))
    for i in range(frames):
        base = len(result)
        extra = base + 2 + 12 * 12 + 4
        pixels = extra + 16
        end = pixels + width * height
        tags = [(256, 4, width), (257, 4, height), (258, 3, 8), (259, 3, 1),
                (262, 3, 1), (273, 4, pixels), (277, 3, 1), (278, 4, height),
                (279, 4, width * height), (282, 5, extra), (283, 5, extra + 8), (296, 3, 2)]
        result.extend(struct.pack("<H", len(tags)))
        for tag, kind, value in tags:
            result.extend(struct.pack("<HHII", tag, kind, 1, value))
        result.extend(struct.pack("<IIIII", end if i + 1 < frames else 0, dpi[0], 1, dpi[1], 1))
        result.extend(b"\xff" * width * height)
    return bytes(result)


class CLIAudit(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / "result.pdf"

    def file(self, name, content):
        path = self.root / name
        path.write_bytes(content)
        return path

    def cli(self, *args, expected):
        start = time.monotonic()
        proc = subprocess.run([str(BINARY), *map(str, args)], cwd=self.root, capture_output=True,
                              text=True, errors="replace", timeout=90)
        output = (proc.stderr + proc.stdout).replace(str(self.root), "<tmp>")
        print(f"  exit={proc.returncode} elapsed={time.monotonic()-start:.3f}s  {output.strip()}", flush=True)
        self.assertEqual(proc.returncode, expected, output)

    def ocr(self, *inputs, expected):
        self.cli("--ocr", *inputs, "--out", self.out, expected=expected)

    def pages(self):
        return json.loads(self.out.with_suffix(".json").read_text())

    def rejected(self, name, data):
        self.ocr(self.file(name, data), expected=1)
        self.assertFalse(any(self.root.glob("result.*")))

    def test_valid_pdf(self):
        self.ocr(self.file("input.pdf", pdf()), expected=0)
        self.assertEqual(self.out.with_suffix(".txt").read_text(), SENTENCE)
        self.assertEqual(len(self.pages()), 1)
        self.assertIn(b"%%EOF", self.out.read_bytes()[-100:])

    def test_two_pages(self):
        self.ocr(self.file("two.pdf", pdf(boxes=[(0, 0, 360, 180)] * 2)), expected=0)
        self.assertEqual(len(self.pages()), 2)

    def test_quarter_turns(self):
        for angle in (90, 270):
            with self.subTest(angle=angle):
                self.ocr(self.file("rotated.pdf", pdf(angle)), expected=0)
                p = self.pages()[0]
                print("  displayed pixels", p["imageWidth"], p["imageHeight"])
                self.assertAlmostEqual(p["imageWidth"]/p["imageHeight"], 0.5, places=2)

    def test_pdf_cropbox(self):
        self.ocr(self.file("trimmed.pdf", pdf(crop="0 0 360 90")), expected=0)
        p = self.pages()[0]
        txt = self.out.with_suffix(".txt").read_text()
        print("  displayed pixels", p["imageWidth"], p["imageHeight"], "outside text exported", "OUTSIDE" in txt)
        self.assertEqual(txt, SENTENCE)
        self.assertAlmostEqual(p["imageWidth"]/p["imageHeight"], 4, places=2)

    def test_valid_png(self):
        self.ocr(self.file("white.png", white_png()), expected=0)
        p = self.pages()[0]
        self.assertEqual((p["imageWidth"], p["imageHeight"]), (128, 96))

    def test_tiff_alternate_suffix(self):
        self.ocr(self.file("renamed.png", tiff()), expected=0)
        self.assertEqual(len(self.pages()), 2)

    def test_unequal_dpi(self):
        import re
        self.ocr(self.file("axis.tif", tiff(1, (144, 72))), expected=0)
        # Inspect the Core Graphics PDF writer's uncompressed page dictionary.
        match = re.search(rb"/MediaBox\s*\[\s*0\s+0\s+([.\d]+)\s+([.\d]+)", self.out.read_bytes())
        self.assertIsNotNone(match)
        size = tuple(map(float, match.groups()))
        print("  PDF media box in points", size)
        self.assertAlmostEqual(size[0], 64, places=2)
        self.assertAlmostEqual(size[1], 96, places=2)

    def test_mixed_batch(self):
        self.ocr(self.file("empty.png", b""), self.file("good.pdf", pdf()), expected=1)
        self.assertEqual(self.out.with_suffix(".txt").read_text(), SENTENCE)

    def test_empty(self):
        self.rejected("empty.png", b"")

    def test_truncated_png(self):
        self.rejected("header.png", white_png()[:12])

    def test_truncated_pdf(self):
        self.rejected("header.pdf", b"%PDF-1.4\n")

    def test_unexpected_bytes(self):
        self.rejected("note.jpg", b"ordinary plain text")

    def test_unsupported_suffix(self):
        self.rejected("image.txt", white_png())

    def test_missing_file(self):
        self.ocr("absent.png", expected=1)
        self.assertFalse(self.out.exists())

    def test_empty_cli(self):
        self.cli("--ocr", expected=64)
        self.assertFalse(self.out.exists())

    def test_oversized_page(self):
        self.rejected("poster.pdf", pdf(boxes=[(0, 0, 20000, 20000)]))

    def test_same_output(self):
        self.out.write_bytes(pdf())
        before = self.out.read_bytes()
        self.ocr(self.out, expected=1)
        self.assertEqual(self.out.read_bytes(), before)

    def test_mixed_commands(self):
        self.cli("--ocr", "absent.png", "--make-docx", "sample.docx", expected=64)
        self.assertFalse((self.root / "sample.docx").exists())

    def test_docx(self):
        self.cli("--make-docx", "sample.docx", expected=0)
        with zipfile.ZipFile(self.root / "sample.docx") as archive:
            self.assertIsNone(archive.testzip())
            for name in archive.namelist():
                ElementTree.fromstring(archive.read(name))


if __name__ == "__main__":
    unittest.main(verbosity=2)
