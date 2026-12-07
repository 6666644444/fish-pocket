# Workspace Word inspection: local evidence

V3 section 09. The existing `workspace_document` tool accepts DOCX files in ordinary workspace conversations. It returns a source hash and paged body paragraphs, including headings, table cells and link labels. Addresses are paragraph indexes within the current version. Long text can be continued by offset. It does not follow relationships or evaluate fields. The parser uses the existing bounded isolated Python worker, and refuses oversized, malformed or unsupported packages. This first route does not edit Word files or inspect headers, footers, comments, footnotes, drawings or external targets.

Windows regression: Node 24.20.0, 726 passed and 38 skipped; Python 3.13, 24 passed and three POSIX cases skipped. The parser read a Chinese heading and table from a separate python-docx 1.2.0 generated file. The iOS simulator smoke now checks the production Word reader against its generated DOCX; it has not been run here.
