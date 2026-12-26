# Use one patched KaTeX build for preview and export

## Decision on 2026-12-26

Pin KaTeX 0.19.2 with the npm override in preview-src. Keep the lockfile, offline
CSS, JavaScript, Mermaid and iOS acceptance hashes in sync.

## Rationale

The lockfile selected KaTeX 0.16.47. The first patched release listed for
GHSA-238p-pmpm-9mq7 is 0.18.2. Three packages constrain KaTeX to the 0.16 line.
Mermaid renders diagram labels, rehype-katex renders Markdown and MDX, and
micromark-extension-math also depends on KaTeX. One exact override keeps both
offline scripts and the stylesheet on the same version. The accompanying
commander update requires Node 22.12 or later. jsdom 29 accepts the 22 line from
22.13 and skips 23, so preview-src declares `^22.13.0 || >=24.0.0`. CI uses the
Node 22 line.

## Alternatives and checks

Waiting for all three packages to change their version ranges would keep the
affected release in the app. Updating every parent at once would change the
Markdown and diagram pipelines beyond the renderer. Revisit the override when
the parent ranges admit a shared patched version.

The new renderer prefixes several internal layout classes with katex-. The
Markdown and MDX fixture outputs agree with the old snapshots after accounting
for those class names. The compatibility tests exercise MathML, layout styles,
trust-disabled commands and Mermaid labels in the offline script. The bundle
test verifies the font set and the one-million-byte startup limit.
