# Image placement records folder identities instead of keeping folders open

Each document that stayed in memory kept its folder chain open for image placement, at least three
descriptors per document. The App now records the identity of every folder on the way to the
document. For each check it walks the path again from the workspace root, without following a
symlink, and requires the same identities. It closes the folders after the check. A replaced folder
still cannot take over the authority.

`testWarmSessionsRetainZeroPermanentOpenFileDescriptorsInImageAuthority` checks that 16 prepared
documents add no more than two open descriptors.

Alternatives: keep the descriptor chain open. Rejected because the number of open files then grows
with the number of documents in memory.

Supersedes: the retained-descriptor wording for the document and Save Copy authority in the PR #82
archive rows of 2026-07-15 and 2026-07-16.
