# Share the storage implementation for workspace recovery records

Text and filesystem-operation recovery records use the same binary plist
lifecycle. Their two implementations independently validated regular files,
matched UUID filenames to decoded records, sorted the results, synchronized
directory creation, and quarantined an unreadable directory. A change to any
of these steps had to be made and reviewed twice.

Both stores now use `WorkspaceMutationRecoveryRecordStore` with their existing
record types. Each type supplies its existing Application Support subdirectory.
The text record still validates its UTF-8 payload on decode, and only its store
offers per-record quarantine. The app and its test doubles continue to use the
original persistence protocols. Existing files require no migration.

Combining both record types on disk would change startup recovery ordering
and introduce migration work. Sharing just filename helpers would leave the
validation and durability logic duplicated. The storage implementation is the
smallest boundary that owns both responsibilities.
