# CI runs two hosted shards at a time on main

The 50 workflow runs sampled on December 2 included 25 CI runs and 25 CodeQL
runs. In the four completed, first-attempt full main passes at collection time,
the final hosted shard waited a median 748 seconds after GitHub created the job.
Each shard used about four minutes of runner time. Main now admits two shards
at once, and pull requests retain four. Every code push on main has its own
concurrency group. The `serial_hosted` dispatch still supports single-runner
diagnostics.

The Sparkle feed self-test needs the pinned Sparkle tools and disposable disk
images. It can run while Xcode builds the test bundles once package resolution
has finished. GNU Make waits for both processes and fails if either fails.
Every shard downloads the same verified products. CI builds omit the editor's
compiler index.

Cache inventory at collection was 10,348,921,746 bytes. Seven SwiftPM entries
of roughly 1.4 GB each dominated that inventory. Pull requests restore SwiftPM
and Xcode caches. Main and manual measurement runs can seed them. The npm
download cache stays with `setup-node`. The shipped license, XcodeGen input,
test manifests and retained evidence trigger validation. Changes confined to
README files or documentation prose can skip the test machines and CodeQL.
The required `build-and-test` check still reports on each pull request.
