# iOS preview defers WebKit startup and uses an in-memory data store

## Decision

The iOS production composition creates `PreviewController` with its first page
load deferred. The controller activates when the preview pane is requested by
the shell. Source-only layouts do not ask for a preview host view, so they do
not start the bundled preview navigation or the initial readiness watchdog.

The iOS production preview uses `WKWebsiteDataStore.nonPersistent()`. Preview
content is bundled with the app and local assets are served through the
existing `asset` scheme handler. The preview does not need cookies, local
website state, or a persistent HTTP cache across launches, so WebKit website
data stays in memory and is not written to disk.

The default `PreviewController()` behavior remains eager for macOS and for
existing PreviewKit callers. The deferred mode keeps queued renders in the
controller and flushes them after the page reports readiness. Activation is
idempotent.

## Why

An idle live `WKWebView` can start WebKit helper processes even when the user
is editing source only. The retained page also creates a persistent WebKit
website-data footprint that is unnecessary for the bundled offline preview.
Deferring the first navigation removes that cost from the common source-only
startup path. The non-persistent data store removes durable preview website
cache growth while preserving the existing bridge, asset-reader, rendering,
and export behavior.

## Alternatives considered

- Removing the preview controller from the production composition entirely was
  rejected because the frozen `IOSPreviewControlling` contract, scene
  controller observation, and existing render queue all already support a
  retained provider.
- Reducing Mermaid cache capacity was deferred. It has no evidence of a large
  iOS footprint and would trade away preview reuse before the WebKit startup
  cost is addressed.
- Deleting bundled preview resources was rejected because the app must work
  offline and the resources are required for rendering and export.

## Verification

PreviewKit tests cover queued renders before activation, idempotent activation,
and non-persistent website data. Shell tests cover that the preview host is
requested only for a visible preview layout and that the cached native view is
reused after returning to preview.
