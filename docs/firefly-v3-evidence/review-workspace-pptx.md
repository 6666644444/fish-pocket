# Workspace PowerPoint inspection: local evidence

V3 section 09. The deferred workspace document tool reads PPTX slide text and table paragraphs in presentation order. It labels hidden slides and supports exact slide addresses and continuation. The worker validates slide IDs, the package manifest and selected relationships before reading slide XML. It does not follow links, execute fields, extract notes or decode media. This capability does not determine visual layout or edit presentations.

Fixtures verified slide ordering independent of ZIP filenames, hidden slides, Unicode continuation and refusals for external, traversal and duplicate slide targets. A separate python-pptx 1.0.2 generated presentation proved editable Chinese text and table content could be read, without exposing its speaker notes. The iOS smoke includes a check against the generated PowerPoint file; it was not run from Windows.
