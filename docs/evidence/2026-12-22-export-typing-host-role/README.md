# Evidence for typing around a short PDF export in two host roles

The [performance entry](../../perf/2026-12-22-export-typing-host-role.md) gives the results and
their limits. The files here repeat its calculations and, with a new build, the measurement.

- `focal` means that `watch.c`, running outside the app, held the test host in the macOS scheduling
  role of the app in front (`PRIO_DARWIN_ROLE` 1).
- `asis` means that the host kept the role XCTest leaves it in (4).
- `main` and `pdf` are the two builds. `pdf` is the #396 candidate. Its build is also used for the
  HTML export.

## Recalculate

From the repository root, with Python 3.11 or later. No app is launched. The five parts take about
a minute together. `report.py` reads the pinned parser from commit `d3eb8a82`, which is on the
branch of [#394](https://github.com/w3d-su/plainsong/pull/394), so fetch that first if it is missing.

```sh
e=docs/evidence/2026-12-22-export-typing-host-role
(cd "$e" && shasum -a 256 -c plan.sha256)
for part in formal exploratory followup archive e9; do
  python3 -B "$e/report.py" $part | diff - "$e/$part.txt" && echo "$part matches"
done
```

| File | Contents |
| --- | --- |
| `plan.txt`, `order.txt` | Question, checks, margins and launch order, written before the first counted launch. The plan says that its 18% and 5% come from seven launches. They come from 60 draws each of the older candidate's four `focal` launches against themselves, and that script is not archived |
| `plan.sha256` | Hashes of the plan, the order and the three programs below, taken at the same time |
| `run.py`, `watch.c`, `judge.py` | Launcher, role holder and the locked calculation of the checks |
| `launches.jsonl.gz` | All 80 launches: arm, role, load, role changes and the test's timing rows. None was rejected. The local folder in each `host` row was replaced by `/products` |
| `products.json` | Commits, tools and hashes of both products and of the 38 test sources they share. As in the December comparisons, the `main` build has one added property that nothing uses, so that the shared tests compile |
| `formal.txt` | Output of the locked calculation |
| `followup.txt` | Calculations chosen after the results were known. They explain the result and are not checks |
| `exploratory.jsonl.gz`, `exploratory.txt` | 13 earlier launches that led to the plan, with the same edit to the `host` rows. They compare `ca95c8b4` merged with `main` at `7746177f` to that `main`, and they are not in the 80. Check 3 failed there in both roles, because one first Return in each took about 18 ms. Launch 13 has no partner and is not in the pairs |
| `archive.txt` | Counts from the [December 21 records](../2026-12-21-export-diagrams-and-input/) that the entry cites |
| `typing/` | Records and receipts of the two Release E9 typing runs on the merged candidate, one per role |
| `e9.txt` | Audit of those two runs with the [December 21 checker](../2026-12-21-export-diagrams-and-input/audit-typing.py) |
| `report.py` | Prints the five outputs |
| `build.py` | Builds both products. Its usage line has its original name, `buildnew.py` |

## Measure again

Use a Mac with Xcode 27, at least 5 GB free and no other build or test running. The build installs
the preview packages offline and runs XcodeGen. `make bootstrap` in a checkout of `a102dcd3` provides
XcodeGen and fills npm's cache. The build also reads pinned test files from three other pull requests,
and the candidate is on #396:

```sh
git fetch origin refs/pull/384/head refs/pull/390/head refs/pull/394/head refs/pull/396/head
```

The build and every launch take the shared Xcode lock. The 80 launches open test windows. They took
27 minutes here, not counting waits for the load limit. `packages` is a folder of resolved Swift
packages from an earlier Xcode build of the project.

```sh
e=$PWD/docs/evidence/2026-12-22-export-typing-host-role
packages=/path/to/SourcePackages
work=$(mktemp -d)
cp "$e"/{build.py,run.py,judge.py,watch.c} "$work"
gunzip -c docs/evidence/2026-12-21-export-diagrams-and-input/comparison2/generated_merge.py.gz \
  > "$work/generated_merge.py"
clang -O2 -o "$work/watch" "$work/watch.c"
python3 "$work/build.py" "$PWD" "$work/new" a102dcd3 64243444 "$packages"
cp "$work"/new/{analyze,replay,inputs}.py "$work"
cd "$work"
ROLEX_PRODUCTS=new/work python3 run.py formal short 14 $(cat "$e/order.txt")
python3 judge.py formal --check
```

`run.py` resumes after an interruption and stops after two failed launches. `judge.py` exits with
status 1 if a check fails.

For E9, merge `a102dcd3` into `64243444` in a separate checkout. Only the generated preview bundle
conflicts. Run `npm ci` in `preview-src`, rebuild the bundle with `make preview-bundle`, commit, and
run `Scripts/run-export-html-e9.sh --typing Release`. For the `focal` run, first start `watch` with
the absolute path of the Plainsong executable that the script built, role 1 and a time limit in
seconds.

`PRIO_DARWIN_ROLE` is not in the public SDK, so a later macOS may change it. `watch.c` logs every role
change it sees, and `judge.py` rejects a launch that did not end in the requested role.

The test logs contain local paths. They, the built products and the two trial launches made before
the plan was fixed are not in the repository. Neither is the one-time reading of other apps' roles
that the entry mentions.
