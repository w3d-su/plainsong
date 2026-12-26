# Typing around a short PDF export, with the test host in two scheduling roles

- Date: 2026-12-22
- Commit: candidate `64243444` (draft #396) merged with `main` at `a102dcd3` as tree `416a12c9`. The
  baseline is that `main`
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro, 16 GB, hosted native arm64
  Release with testability
- Fixture: a 1,048,600-byte document in the editor. Each launch types 26 warm-up keys and records the
  last 24, then types 32 keys with no export. It then types while the app exports the first 132,076
  bytes of `Fixtures/large-1mb.md` to PDF, and again while it exports the whole file to HTML. Return
  and Backspace alternate every 80 ms, from 40 ms after an export starts
- Procedure: 80 fresh launches in 40 adjacent pairs, following a
  [plan](../evidence/2026-12-22-export-typing-host-role/plan.txt) fixed before the first one.
  One-minute load at launch was 3.4–14.0. The
  [commands](../evidence/2026-12-22-export-typing-host-role/README.md#measure-again) are with the
  evidence
- Result: with the test host held in the role of the app in front, all three checks passed, two of
  which allow up to 1 ms over `main`. The median of 30 keys was 5.668 ms on `main` and 5.661 ms on the
  candidate, and keys at or above the [16 ms budget](../release-performance.md) fell from 34 to 5 of
  960. Just after an export, some figures there are 0.3 to 0.6 ms higher on the candidate. With the
  host left alone, keys due 160–600 ms after the export are still slower than on `main`, at a median
  12.874 against 9.163 ms. A December 21 experiment with an earlier candidate traced that slowdown to
  moving the rendering out of the app. In both roles a Return key can wait while the new export
  process exits, up to 37.5 ms here. The checks do not catch that wait

Draft #396 moves PDF and HTML export out of the app into a helper process, called the renderer here.
It starts for one export and then exits. The [December 21
entry](2026-12-21-export-diagrams-and-input.md) found slower typing after a short PDF export and
traced it to rendering outside the app. It did not establish why that slows typing. This entry
changes no product or test code. The
[evidence](../evidence/2026-12-22-export-typing-host-role/) recomputes the timing figures of this run
and most of those from December 21. The records of the December 21 experiments on where the page is
rendered, a 30 ms query and a delayed exit are not in the repository.

## Result

"Held" means that a small program outside the app kept the host in the scheduling role macOS gives
the app in front. "Left alone" is the role XCTest leaves it in, as in the December 21 comparison.
Except in the rows with no export, the keys are the 32 scheduled from the start of the short PDF
export, up to 2,520 ms. Every row except row 3 leaves out the first two keys, and so does the list
below. Times are in ms, from a key's scheduled deadline to the end of the hosted display request.

| Host and keys | Main median | Candidate median | Difference (95% interval) | p95 | At or above 16 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Held, 32 pairs** | | | | | |
| 1. The 30 keys from the third on | 5.668 | 5.661 | −0.006 (−0.132 to +0.110) | 12.780 → 10.579 | 34 → 5 of 960 |
| 2. Those due after both builds' exports ended | 8.425 | 7.939 | −0.487 (−0.804 to −0.012) | 11.901 → 11.774 | 2 → 3 of 308 |
| 3. The first two keys | 104.985 | 5.504 | | 215.478 → 8.684 | 63 → 0 of 64 |
| While both builds were exporting | 5.348 | 5.429 | +0.081 (−0.055 to +0.254) | 16.174 → 9.014 | 30 → 2 of 590 |
| 160–600 ms after each build's export | 7.991 | 8.085 | +0.094 (−0.417 to +0.559) | 11.967 → 11.991 | 1 of 164 → 2 of 172 |
| Typing with no export | 9.090 | 9.108 | +0.017 (−0.184 to +0.234) | 12.403 → 12.368 | 9 → 2 of 960 |
| **Left alone, 8 pairs** | | | | | |
| The 30 keys from the third on | 6.209 | 6.128 | −0.081 (−0.571 to +0.347) | 20.217 → 17.114 | 27 → 15 of 240 |
| Those due after both builds' exports ended | 10.526 | 12.229 | +1.703 (−0.859 to +2.685) | 19.405 → 20.109 | 11 → 15 of 73 |
| 160–600 ms after each build's export | 9.163 | 12.874 | +3.711 (+2.108 to +4.801) | 14.759 → 22.493 | 0 → 9 of 43 |
| Typing with no export | 13.780 | 13.657 | −0.122 (−1.316 to +0.738) | 20.092 → 20.573 | 80 → 69 of 240 |

The numbered rows are the checks fixed in advance. In 1 and 2 the upper end of the interval may reach
+1 ms, and the share of keys at or above 16 ms may exceed main's by one percentage point. In 3 the
candidate's p95 must stay below 16 ms. The intervals come from 10,000 resamples of whole launch pairs.

A pass does not mean that the no-regression rule is met. The margins come from the [E9
proposal](../decisions/2026-12-20-export-render-and-typing.md#proposed-e9-acceptance-for-revision-cancellation).
It applies them to the insertion alone, and to typing during an export against typing without one in
the same build. The release policy gives no tolerance for a slowdown against `main`, and the
[December 21
decision](../decisions/2026-12-21-export-diagrams-and-input.md#measure-the-end-of-the-operation) says
that neither an interval nor a favorable aggregate exempts one. The plan does not count the left-alone
rows as a check. Check 2 would fail there, and the December 21 entry recorded the same condition as
failing the rule.

Several figures in the held host lean against the candidate:

- In the first 600 ms after each build's own export, the window the December 21 decision asks for, the
  median went from 6.305 to 6.688 ms (+0.383, −0.289 to +1.318), the mean from 7.074 to 7.386 ms
  (+0.312, +0.019 to +0.626) and late keys from 1 to 3.
- After both builds' HTML exports had ended, the median of 57 keys per build was 5.561 ms against
  4.948 ms on `main` (+0.613, +0.153 to +0.988).
- While both builds were exporting the PDF, the median was higher in 23 of 32 pairs, by 0.081 ms over
  all those keys.
- It was also higher for the Backspace keys of check 1 (+0.100 ms), in the first 160 ms after the PDF
  export (+0.148 ms, p95 7.935 → 10.359 ms) and for the keys both builds typed from the start of the
  HTML export (+0.074 ms).
- Its exports with typing ended later, at a median 1,714 against 1,592 ms for the short PDF and 2,388
  against 1,989 ms for HTML. The second short PDF export of each launch, with no typing, ended at
  1,604 against 1,193 ms.

The mean in the first item and the median in the second have intervals above zero. That mean and the
HTML comparison were chosen after the results were known, among many figures, so they do not
establish a slowdown in the held host. They do not rule one out either: the intervals in the first two
items end between +0.6 and +1.3 ms. For an app that really was in front there is only the [December 21
app probe](2026-12-21-export-diagrams-and-input.md#the-same-short-pdf-with-a-foreground-editor-window)
of an earlier candidate. In the first 600 ms after the export its median was 5.844 ms on `main` and
5.993 ms on the candidate, and from 160 to 600 ms it was 6.198 and 6.211 ms, with 8 launches each.

Check 2 favors the candidate. Its export ends later, so at the same deadlines its keys are a median
429 ms past its own export, against 534 ms on `main`. Typing slows with that time on both builds, so
the lower median in row 2 does not show faster typing. The 160–600 ms rows do not have this bias.

## Why the candidate is slower with the host left alone

XCTest does not bring its host app to the front. The host started in role 4 in all 80 launches. In one
reading on this Mac, not archived, the app in front had role 1 and 14 other regular apps had role 4.
Apple's published [scheduler source for macOS
26](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/kern/task_policy.c#L836-L840)
gives apps in role 1 urgent scheduling for user interface work.

- **The slowdown comes from moving the rendering out of the app.** On December 21, with an earlier
  candidate and the host left alone, [one binary switched only where it
  renders](2026-12-21-export-diagrams-and-input.md#keeping-the-binary-constant-while-changing-the-render-location).
  The median over the first 600 ms after the export was 12.258 ms with the separate process and
  6.423 ms in the app.
- **Changing only the host's role changes the outcome.** The binaries, input and schedule were the
  same. From 160 to 600 ms after the export the candidate's median was 3.711 ms above main's with the
  host left alone and 0.094 ms above it with the host held. The gap between those two is 3.617 ms
  (1.976 to 4.884). On check 2's keys it is 2.189 ms, and that interval includes zero (−0.431 to
  +3.201). Both comparisons between roles were chosen after the results were known.
- **With the host left alone, more keys run on the slower cores.** The warm-up keys have per-core
  counters. With the host held, 68 of 1,536 ran mostly on efficiency cores. With it left alone, 194 of
  384 did, for the same 46–47 million instructions, and median CPU time went from 7.40 to 12.08 ms.
  The two builds agree within each role.
- **After an export this reaches the candidate sooner.** Keys after an export have no counters in this
  run. The [December 21 app
  probe](2026-12-21-export-diagrams-and-input.md#the-same-short-pdf-with-a-foreground-editor-window)
  had them, with an earlier candidate and a different test program. It counted 24–25 million
  instructions per key on both builds. With the app behind others, keys that ran mostly on efficiency
  cores went from 22 of 46 on `main` to 37 of 43 on the candidate 160–600 ms after the export, and
  from 2 to 12 of 16 in the first part of that window, up to 320 ms. With the app in front they went
  from 16 to 14 of 45 over the whole window.
- **Most of the extra time is CPU time.** With the host left alone, median CPU time per key
  160–600 ms after the export went from 6.749 to 10.593 ms, the wait before a key started from 1.077
  to 1.210 ms and time off the CPU from 0.327 to 0.879 ms. By means, CPU time is 2.9 of the 4.2 ms.
- **Main stays fast for longer.** With the host left alone, both builds are fast in the first 160 ms
  after the export, at medians of 5.400 and 6.021 ms. From 160 to 320 ms `main` is still at 5.131 ms
  and the candidate at 11.739 ms. From 480 ms on they are at 13.679 and 12.769 ms, about the same as
  typing with no export.
- **The candidate falls back to its usual speed, not below it.** The keys with the same numbers in the
  schedule as those in the 160–600 ms row took 13.886 ms on the candidate when typed with no export,
  against 12.874 ms after one (−1.011, −2.717 to +0.633). Its p95 is higher after an export, though,
  at 22.5 against 20.3 ms.

Why main's host stays fast for longer is not established. Main does more export work on the app's
main thread, but [putting a 30 ms query back
there](2026-12-21-export-diagrams-and-input.md#first-destination-lookup-versus-the-later-slowdown) did
not keep the candidate's host fast.

## A key can wait when the renderer exits

This cost is new in #396, and the three checks do not catch it. `STTextView` hides the pointer on each
key press, and that call can [wait for the window system while the renderer
exits](2026-12-21-export-diagrams-and-input.md#cursor-and-window-events). These launches did not time
the call itself. The December 21 diagnostic builds did. The probe's Return goes through that call. Its
Backspace runs the delete command directly and never waited more than 5 ms in the scheduled typing of
these 80 launches. In the app nearly every key goes through the call, so letters and a real Backspace
should be exposed too. The probe did not type them.

The table counts Return keys due within 40 ms of the end of an export. "Blocked" is time inside the
key handler without CPU. The last column counts keys that would have been below 16 ms without it.
"This run" includes both host roles. The December 21 rows are two comparisons of earlier candidates
with the host left alone.

| Records and build | Returns | Blocked for 4 ms or more | Longest (ms) | At or above 16 ms | Only because it was blocked |
| --- | ---: | ---: | ---: | ---: | ---: |
| This run, PDF, main | 12 | 1 | 4.93 | 3 | 0 |
| This run, PDF, candidate | 13 | 3 | 18.59 | 1 | 1 |
| This run, HTML, main | 28 | 0 | 3.61 | 19 | 0 |
| This run, HTML, candidate | 19 | 10 | 37.53 | 7 | 7 |
| December 21, PDF, main | 30 | 1 | 5.80 | 18 | 0 |
| December 21, PDF, candidate | 38 | 14 | 20.56 | 11 | 11 |
| December 21, HTML, main | 41 | 2 | 5.24 | 17 | 0 |
| December 21, HTML, candidate | 36 | 5 | 10.20 | 0 | 0 |

- Main was late more often at this moment, 57 of 111 Returns against 19 of 106. All 57 were late
  only because they had to wait for the main thread, which does the end of the export on `main`. The
  candidate replaces that with a different and rarer delay.
- The two sets disagree by format. This build had a late Return in 7 of 40 HTML exports and 1 of 40
  PDF exports. The earlier candidates had 0 of 64 and 11 of 64. Whether the build or the day makes the
  difference is not known.
- Those 19 late keys came from 208 exports with a Return every 160 ms. By the same rate, someone
  typing 5 to 8 keys a second would see a late key in 7 to 12% of exports. For this build's HTML
  exports alone it would be 14 to 22%. Both are extrapolations.
- Holding the host's role does not remove the wait. Late Returns came in 6 of 64 exports with the host
  held and 2 of 16 with it left alone.
- Among the scheduled keys, eleven waits in this run reached 10 ms, all on the candidate. Eight belong
  to the end of an export. Two came about 0.4 s before an export ended and one with no export running.
  Those three are unexplained. The longest on `main` was 8.93 ms.
- Long waits with no export also happen on `main`, but mostly right after launch. Of its 480 warm-up
  Returns, 31 waited 10 ms or more (41 of 480 on the candidate). All 31 were among the first five
  recorded Returns of a launch, and none of main's later Returns with no export waited that long in
  this run. Two scheduled Returns did on December 21.

Earlier experiments [ended the renderer in other
ways](2026-12-21-export-diagrams-and-input.md#independent-exit-controls) and [released its page
sooner](2026-12-21-export-diagrams-and-input.md#lifetime-of-the-actual-renderers-page). They mainly
polled the window system, and the slow queries remained. Delaying the exit by 260 ms only moved them
in one experiment. In another they became rarer, in 5 instead of 16 of 24 exports, but pointer calls
of 1 ms or more did not (20 and 18). Keys at or above 16 ms were too rare there to compare (0 of 335
and 3 of 298).

Skipping the call would mean bypassing `STTextView`'s key handling, which also groups typing into undo
steps. #396 leaves key handling alone. A change in `STTextView` itself is possible as separate work.

## What these checks cannot show

- **Check 1 is insensitive to a slowdown after the export.** It still passes with 4 ms added to
  every candidate key after its export. Main's 34 late keys also leave room for 43 on the candidate.
- **Check 2 sees a lasting slowdown from a little over 1 ms, and a brief one only from 3 to 4 ms.**
  With 1 ms added to every later key the upper bound is +0.988 ms and it passes. With 1.5 ms it is
  +1.488 ms and it fails. In the left-alone host the slowdown lasts from about 160 to 480 ms after the
  export. With a delay only there, check 2 passes at 3 ms (+0.762) and fails at 4 ms (+1.276). The
  160–600 ms row is the closer evidence for the held host. Its upper bound is +0.559 ms. For the whole
  first 600 ms it is +1.318 ms, more than the 1 ms the checks allow.
- **Typing after an HTML export is barely covered.** The keys stop soon after it ends, on the
  candidate within 0.3 s, so this run cannot show whether the slowdown also follows an HTML export.
- **A held role is not an active app.** The window is not key and AppKit stays inactive. Typing with
  no export took a median 9.1 ms here and 8.7–9.0 ms in the December 21 app that really was in
  front. From 160 to 600 ms after an export it took 8.0–8.1 ms here and 6.2 ms there, on both builds.
- **These are not keystroke-to-screen times.** They end at the hosted display request, and the probe
  calls the editor directly. A real key also arrives through the window system. No physical
  measurement of #396 has been recorded.
- **An older candidate failed check 3.** In 13 earlier launches, 2 of its 7 first Returns took about
  18 ms, 11 to 12 ms of it blocked in the key handler. In this run none of 40 reached 16 ms.
- **The left-alone rows rest on 8 pairs**, and all of it on one Mac.

## The E9 typing gate

The [E9 typing gate](../export-gates.md#e9--accessibility-performance-security-and-regression) ran
twice on the same merge, with 16 paired rounds and its default load limit of 6, which it checks only
before the start. The December 21 record had no Release run of the current workload, which also checks
the three positions after a cancelling edit. [G0, G1 and
G2](../decisions/2026-12-20-export-render-and-typing.md#proposed-e9-acceptance-for-revision-cancellation)
passed for PDF and HTML, both when an edit to the exported document cancels its export and when a
second document is edited, with the host left alone and with it held. G0 asks for the right outcome
and enough keys during exports. G1 allows a median 1 ms above typing with no export, at the upper end
of the 95% interval. G2 requires a p95 below 16 ms for the first key and for the three after a
cancelling edit, and at most one percentage point more keys at or above 16 ms than with no export.

A pass says little about a slowdown against `main`, which was not run, and neither was #396 on its
own. E9 compares with typing with no export, and that was slower in both roles. The left-alone run
would still pass if every key around an export took 4 ms longer, and the held run if each took 1 ms
longer.

E9 times each insertion up to the hosted update and leaves out the wait before a key starts. With the
host left alone, none of 1,222 keys typed during an export reached 16 ms, and the longest took
11.69 ms. With it held, one of 1,246 did. It took 125.82 ms, 19.94 ms of that on the CPU, in a round
with a one-minute load of 55. The load reached 65 during that run, against 19 in the other. The record
does not show why, or what held up that key. Counted from the deadline, as in the rest of this entry,
four keys of that run reached 16 ms: this one at 140 ms, the two it held up at 121 and 60 ms, and one
at 16.07 ms.

E9 inserts text without going through the key handler, and its checks leave out keys due after a
completed export. They therefore see neither the slower typing after an export nor the wait at the
renderer's exit.

## What stays open

The #396 item in the export gates stays unchecked. The no-regression rule makes no exception for a
host that is not in front, and this entry does not claim one. The maintainer decides:

- whether the slowdown found in such a host, and the smaller differences in the held one, block the PR
- whether the wait at the renderer's exit is acceptable
- whether to accept the proposed E9 workload whose runs are reported above
- whether the later end of short PDF and HTML exports is acceptable
- how physical typing is accepted
