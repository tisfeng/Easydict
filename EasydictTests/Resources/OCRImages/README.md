# OCR Test Images

These images are used exclusively for OCR tests in the test bundle.
They are not part of the app's runtime assets.

Naming convention:
- Prefix indicates language or content type (e.g., ocr-en, ocr-zh, ocr-ja, ocr-ru).
- Descriptors indicate scenario (e.g., text, poetry, paper, number).
- Numeric suffixes are test sample identifiers.

## Live Vision integration

`OCRImageTests.recognize` runs each sample through the app with its configured language.
Missing inputs, recognition errors and blank raw or merged text fail the test. Requests run
serially to limit contention for the accurate Vision slot. System versions, compute devices
and language preferences can all affect the recognized text.

## Recognition quality

`OCRImageTests.reportCharacterErrorRate` runs the subset with image transcriptions in
[OCRReferenceTexts.json](../OCRReferenceTexts.json). Check new transcriptions against the
original PNG in reading order. Preserve visible typos and punctuation. Never regenerate
references from Vision output.

Look for `Vision CER` in the test log. The report joins the first candidates in observation
order before smart merging, applies Unicode NFKC and ignores whitespace on both sides.
Each inserted, deleted or substituted character counts once. The total divides all edits by
all reference characters. A missing decimal point counts as an error. Scores are diagnostic
and have no pass threshold. Compare runs with the same samples and record the OS, device
selection, recognition level and language preferences.

## Smart merging

`OCRTextProcessorTests` replays fixed observations, geometry and language data from
[OCRMergeCases.json](../OCRMergeCases.json) without running Vision. Expected paragraphs,
including line breaks, must match exactly. Review changes against the merging rules.
