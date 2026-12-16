# OCR Test Images

These images are used exclusively for OCR-related unit tests in the test bundle.
They are not part of the app's runtime assets.

Naming convention:
- Prefix indicates language or content type (e.g., ocr-en, ocr-zh, ocr-ja, ocr-ru).
- Descriptors indicate scenario (e.g., text, poetry, paper, number).
- Numeric suffixes are test sample identifiers.

## Vision and smart merging

The test bundle includes one entry per PNG in [OCRTextSnapshots.json](../OCRTextSnapshots.json).
The current baseline was captured on macOS 27.2.1 with Xcode 27.2 using the accurate Vision request.
The system language order was `zh-Hans-CN`, `en-CN`. The app preferred Simplified Chinese and
English in that order. Both preferences influence the order of the languages passed to Vision.
Each entry records two outputs from one call to `AppleOCREngine.recognizeText`.

- `visionLines` contains the first candidate of each original observation in Vision order.
- `mergedLines` contains the final text split on line feeds, including empty lines between paragraphs.

The Default test plan turns off optional text normalization in the test process. Smart merging remains
active according to the normal language and text heuristics. The image cases run serially to avoid
contending for the accurate Vision slot.

When refreshing the baseline, use the sample's language and compare repeated runs on the same OS.
Check the image and any changed raw lines before accepting edits to the merged text. The recorded
outputs describe actual recognition, including errors, and are not manually corrected transcriptions.
