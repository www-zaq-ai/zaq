# Office image conversion fixtures

These genuine Office packages come from
[crawler-ingest PR #14](https://github.com/www-zaq-ai/crawler-ingest/pull/14),
revision `e108e43ca7f63bf0b9a9ca702267e77172d83265`, under
`tests/fixtures/office/`. The source generator and image assets live there.

Each package contains three unique raster images with repeated occurrences.
DOCX includes paragraph, heading and table images. PPTX includes grouped pictures
and an image-only slide. XLSX includes worksheet drawings with one-cell,
two-cell and absolute anchors, plus an image-only worksheet.

Tests run the bundled converters against a local OpenAI-compatible HTTP stub.
They require the Python dependencies declared by the pinned crawler revision.
