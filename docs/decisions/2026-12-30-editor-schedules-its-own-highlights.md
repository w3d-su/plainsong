# The editor schedules its own highlights

## Decision

`MarkdownTextViewCoordinator` requests, runs and applies syntax highlighting itself. A key no longer
changes SwiftUI state in `MarkdownEditorView`, so it no longer updates the representable.

Three things that used to follow from that update now have their own trigger:

- **Visible range:** `MarkdownSTTextView.layout()` calls `layoutHandler`. If the visible range changed,
  the coordinator reports it in a new main-actor task, never during layout.
- **End of an edit:** `scheduleUserEditingReset()` clears `isUserEditing` after the current turn.
- **One request per edit:** the callback that synchronizes the text into the session schedules the
  highlight. Later callbacks for the same edit do not, unless no visible range is known yet; then the
  request follows the caret and has to be renewed.

`measureHostedUpdate` in `PerformanceTests` used to require a representable update for every key. It now
requires that the text changed and that no such update ran.

## Why

On main one key bumps `@State highlightRevision`, which rebuilds the editor's SwiftUI view twice: once
for the request and once for its result. The update costs time while typing, and unrelated work came to
depend on it. The visible range did: with the update gone, a file opened before its first layout kept a
range that was too short, and the lines below it stayed plain.

## Risk

Other work may still depend on an update that no longer happens, and package tests did not show the
visible range problem. New per-edit work belongs in the coordinator with its own trigger, and needs a
test that opens a file or types without any further input.
