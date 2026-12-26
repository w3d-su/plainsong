# A replaced file takes its ownership records with it

App keeps the proof of which file a document came from in maps keyed by the session's
`ObjectIdentifier`, which is its address, and Save takes the target file from that proof. An entry
that outlives its session is inherited by the next session allocated at the same address.

With two windows on one folder this overwrote the wrong file. In a hosted test on the code before
this change, Save and the autosave flush each wrote the text of `b.md` into `a.md`, left `b.md` as it
was, marked the document as saved and showed no error. The steps:

1. Window 2 has folder F open. Window 1 shows the standalone file `a.md`, with no editor installed.
2. Window 1 opens F and then a file in it. The proof of `a.md` stays behind.
3. Window 1 opens the standalone file `b.md`. Leaving a folder that another window still uses clears
   no old entries, so when the document of `b.md` gets the old address, it keeps the proof of `a.md`.

The test only opened files and never wrote a proof itself, and the address was reused on the first
attempt. Release builds cannot reach this yet, because a second window may not open files there.
Windows PR D2 allows it, so this change has to land before D2.

With one window no such write was found. Opening a file or a folder there first clears the entries of
sessions that are gone, and 1,500 opens in a row never met a stale one. That clean-up does not run for
a blank document: with an inherited proof it offers Save, which then does nothing, and D2 would not
treat its window as empty.

`releaseUnreferencedSessionOwnership(for:)` only released an `.unavailable` proof. Opening a file
closes the workspace first, and that keeps the records of the document still on screen. With an
editor installed the document is retired, and its cleanup removes them. With no editor, for example
before the window appears or while it is closed, only the switch itself could release them, and it
skipped a `.proven` proof.

Now the function releases the proof, the workspace file binding and the image authority of any
session that nothing references. Every other condition stays: a window, the warm cache, retirement,
an editor, recovery, a running read, an uncertain write and a quarantine each keep all three.

Two more changes make that reachable when a read still holds the replaced document:

- The end of an external inspection or reload calls the same function. Nothing looks at the document
  again after that.
- A reload is not restarted for a document that is no longer addressable. It was: each read found the
  document gone and started the next one. In two test runs the replaced file was read about 640 and
  1,270 times in the first second. It went on until something else was opened.

`cleanDetachedSessionRecords` is not released here. No path was found on which an inherited entry
does harm.

Alternatives: key the maps by a session ID that is never reused. It removes the whole class of bug,
but changes every map and the gates that inspect them, so it is not a fix for this one. Replace an
inherited proof when a file is opened. It protects that path only, and hides an entry that should not
exist.

Supersedes: the statement in the archive row 2026-10-18 "Release any unreferenced session's
unavailable ownership proof" that no unreferenced path reaches a `.proven` proof.
