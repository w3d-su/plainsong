# Validate captured and restored recovery bookmarks in one place

Creation, relocation, and Trash recovery all need to resolve a bookmark and
check the identity it names. If the bookmark is stale, both its initial
resolution and its refreshed resolution must pass that check. The shared
resolver takes the identity check from the caller. A parent bookmark validates
the parent directory and retains the literal child name. An item bookmark
validates the item itself.

Capture propagates bookmark service errors to the mutation caller. Restoration
returns an unavailable location on failure and requests journal writeback after
a successful refresh or a change in the resolved display URL. The record types
and their on-disk representation stay the same.

Sharing only the relocation parent helpers would leave capture and restoration
with separate implementations of the stale-bookmark checks.
