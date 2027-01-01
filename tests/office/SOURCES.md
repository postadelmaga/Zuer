# Office test documents

Real documents made by Microsoft Office, LibreOffice and other programs, unmodified. Used by
`scripts/office-check.sh` on Linux, Windows and macOS.

| File | Origin | License |
|---|---|---|
| `footnotes.docx`, `table_footnotes.docx`, `Headers.docx`, `TestDocument.docx`, `protected_sample.docx`, `ExternalEntityInText.docx`, `bug65649.docx`, `clusterfuzz-testcase-minimized-POIFuzzer-6709287337197568.docx` | Apache POI, `test-data/document/` | Apache-2.0 |
| `54084 - Greek - beyond BMP.xlsx`, `Booleans.xlsx`, `formula-eval.xlsx`, `InlineString.xlsx`, `unicodeSheetName.xlsx`, `deep-data.xlsx`, `crash-9bf3cd4bd6f50a8a9339d363c2c7af14b536865c.xlsx` | Apache POI, `test-data/spreadsheet/` | Apache-2.0 |
| `table_test.pptx`, `text-highlight.pptx`, `clusterfuzz-testcase-minimized-POIXSLFFuzzer-4838644450394112.pptx` | Apache POI, `test-data/slideshow/` | Apache-2.0 |
| `MadeByLO7.odt`, `tdf145871.odt` | LibreOffice core, `sw/qa/extras/odfexport/data/` | MPL-2.0 |
| `formula-across-sheets.ods`, `named-ranges-hidden.ods` | LibreOffice core, `sc/qa/unit/data/ods/` | MPL-2.0 |
| `Magick++_tutorial.odt` | ImageMagick, Magick++ documentation | ImageMagick License |

Downloaded on 2026-11-07 from `https://github.com/apache/poi/tree/trunk/test-data` and
`https://github.com/LibreOffice/core`.

Special cases, with the message `scripts/office-check.sh` expects:

- `clusterfuzz-*`: corrupt archives found by the POI fuzzers → errore "Archivio ZIP non valido".
- `deep-data.xlsx`: ZIP without a central directory (Python refuses it too) → same error.
- `crash-9bf3….xlsx`: encrypted OLE container, not a ZIP → "protetto da password o in formato binario".
- `InlineString.xlsx`: SpreadsheetML with the `x:` prefix and inline strings in several runs,
  with a character outside the BMP.
- `ExternalEntityInText.docx`: external XML entity (XXE) in the text; Zuer doesn't resolve DTDs.
- `Headers.docx`: text only in the page headers, which Zuer doesn't extract → "non contiene testo".
