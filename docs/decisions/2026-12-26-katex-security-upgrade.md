# Decision 2026-12-26 — Upgrade KaTeX to 0.19.2

## Decision

Pin the existing KaTeX dependency to 0.19.2 through the preview package override and regenerate the committed preview resources.

## Why

Dependabot reports the open KaTeX advisory GHSA-238p-pmpm-9mq7 against the previous 0.16.47 dependency. The current direct consumers constrain the older major range, so the override keeps those package declarations unchanged while ensuring the installed tree uses the patched release. CI already uses Node 22, which satisfies the upgraded KaTeX transitive commander package.

The upgrade changes internal KaTeX class names in rendered HTML. The affected Markdown and MDX snapshots are updated, and focused tests cover MathML, aliases, trust-disabled HTML commands, Mermaid’s offline math labels, and the committed CSS selectors.

## Alternatives considered

- Keep 0.16.47 and suppress the advisory. Rejected because the reported vulnerability would remain present.
- Upgrade the three direct consumers and KaTeX together. Deferred because it would broaden the dependency and rendering change without being required to address the advisory.
- Use a newer KaTeX release immediately. Rejected for this change because 0.19.2 is the patched version already verified against the current pipeline and generated resources.

## Verification

The focused compatibility suite, affected preview suite, TypeScript check, bundle-size check, font checks, offline Mermaid probe, and trust-policy assertions passed on the working branch. Native Release performance and visual WebKit checks remain separate release gates.
