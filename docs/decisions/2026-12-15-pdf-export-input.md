# Isolate cold PDF rendering from the editor

The [December 16 follow-up](2026-12-16-export-renderer-boundaries.md)
extends the one-use renderer to HTML and updates the transfer, process
lifetime and signing rules. This note describes the initial PDF change.

## Decision

On macOS, File → Export as PDF starts a one-use renderer after the save sheet
returns and the app inspects the destination. The renderer is an executable in
the app's `Contents/MacOS` directory. It inherits the app sandbox. It has no
login item, listening port, persistent process or separate update channel.
The app supplies only its sandbox home and temporary directory in the helper
environment. With no home path, WebKit could not open its content rule store.
HTML and Print retain their existing controller lifetimes.

The app sends a frozen source revision, file kind and URL, canonical asset root,
relative document directory, resolved theme and line-break preference over
anonymous pipes. The app resolves the root and relative path together while
it holds the directory grant. The app keeps
the panel URL, overwrite identity, document session and workspace access.
The renderer uses the existing PreviewKit factory, blocked network rules and
nonpersistent data store, waits for the exact render and the matching HTML
barrier, then captures PDF bytes. A failed MDX render or capture retains its
typed result. The response includes image omissions and shrunk pages for the
existing notices.

Local images can depend on a workspace grant held by the app. The renderer
uses PreviewKit's injected reader for both scheme loads and export resolution.
The app derives the root from its own snapshot, checks containment again and
serves only bounded image reads on a background queue. It returns the resolved
URL with each read so validation uses the actual image type. No bookmarks or
temporary source documents cross the process boundary. PreviewKit still
checks the returned asset and enforces its export budgets.

The app requires a complete response and a successful child exit. Cancellation,
supersession and workspace or window changes stop the outstanding process.
The app checks ownership and source revision again after the response and
immediately before its synchronous one-shot write. The renderer cannot commit
the destination. A broken stream or renderer failure leaves that file alone.

## Why

The [startup measurements](../evidence/2026-12-15-pdf-export-input/startup.json)
place both 40 ms Return deadlines inside synchronous WebKit startup. In those
two launches, controller construction returned after 207.080 and 94.805 ms.
Both 120 ms Backspaces waited for the previous edit. Destination inspection
took less than 0.4 ms in each launch. The first input was already late before
pagination began.

## Alternatives and costs

- Moving the page planner or file-name calculation to another executor leaves
  `WKWebView` creation and page loading on the editor's main thread.
- Starting WebKit during app launch would charge source-only sessions for a
  feature they may never use. Waiting until a gap in typing would shift the
  stall to a later keystroke.
- A sandboxed XPC prototype reached the controller factory but its WebContent
  process failed to launch on the test Mac. The inherited helper works with
  the app's existing permissions and the offline export policy.
- A separate process adds executable size, cold-start time and transient memory.
  It also means a subsequent HTML export may still pay its own WebKit startup.
  Compare both products and include total export duration in performance reviews.

Hosted tests that inspect the DOM or inject a capture fault explicitly retain
an in-process controller. The normal command, parity checks and input replay
use the bundled renderer. The physical typing and real save-panel acceptance
criteria in [the export specification](../export-gates.md) remain separate.

Xcode's test action adds test-manager and file-system exceptions to sandboxed
executables. An inheriting helper with those additional sandbox entitlements
failed during system initialization before `main`. For local ad hoc test
builds the embed phase detects the test-manager entitlement and restores the
renderer copy's two checked-in entitlements before Xcode signs the host.
It skips distribution identities, hardened builds, stripped builds and helpers
without XCTest exceptions. The release script verifies the final helper.
