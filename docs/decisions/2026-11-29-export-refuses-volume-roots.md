# Export refuses a volume's root before Foundation stages, instead of leaving folders there

Owner decision on 2026-11-29, after the 2026-11-28 real-panel export smoke
(`docs/export-gates.md` E6). Exporting to the root of an external APFS volume (a disk image
that macOS reports as external) never succeeded. For any volume except the one holding the
app's container, Foundation's item-replacement directory is
`<volume root>/.TemporaryItems/folders.<uid>/TemporaryItems/…`. When the chosen folder is
that root, asking Foundation for the directory creates `.TemporaryItems/` and
`folders.<uid>/` in the chosen folder, under the sandbox too:

- The first export to a fresh volume root ended `indeterminate`. Nothing was published, and
  the notice listed both folders as not proven removed.
- Every later export to that root was refused (`stagingDirectoryInsideDestinationFolder`),
  because the staging directory now lay inside the chosen folder outside the app-private
  root.

The user was left with two folders they had not asked for and a notice that told them to
choose "a folder on your Mac or in iCloud Drive", although a folder on the same drive works.

What changed:

- `ExportArtifactWriter` gains `volumeRootDestination`. After the leaf preflight and before
  Foundation is asked, the writer reads `URLResourceKey.isVolumeKey` from the chosen
  folder's literal URL. This is a metadata read, never an open or an enumeration. When the
  folder is a volume root, and the app-private root cannot be shown to be a directory on the
  same device, the export ends `notCommitted(.volumeRootDestination)` and nothing is
  created.
- A volume root on the private root's device keeps staging under the private root (D5 rule
  (b)). An unreadable answer leaves the decision to the existing checks after Foundation's
  answer, so the change only adds a refusal.
- The notice says: "Nothing was written. Plainsong can't export to the top level of a drive.
  Choose a folder on the drive instead." It stays in the `unsupportedLocation` group.
- Tests: `ExportArtifactWriterVolumeRootTests` covers the refusal before Foundation (new and
  replace), an unprovable private root, a root on the private root's device, and the unknown
  and non-root answers. An opt-in test (`PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE=1`) mounts a
  real 32 MB APFS image below the test folder:
  - Its root is refused and gains no entry.
  - A folder on it commits.
  - Without the new check, the same test ends `indeterminate` with `.TemporaryItems` at the
    root, reproducing the smoke.

Alternatives:

- Accept the behavior and document it as a limitation: rejected. It breaks E6's leaf-grant
  rule ("never gives it a new entry other than the leaf") and leaves folders the user did
  not ask for.
- Stage somewhere else for a volume root: rejected. A leaf-only grant authorizes no other
  folder on that volume, and staging on another device would need a copy, which D5 forbids.
- Remove the scaffolding folders after a refusal: rejected. They are shared Foundation
  folders that may already have existed and may be in use; the writer never removes a shared
  ancestor.
