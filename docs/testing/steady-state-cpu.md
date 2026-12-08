# Steady-state CPU regression harness

`MainWindowPerformanceTests.testSteadyStateAtInstalledScale` builds an isolated
home with 830 synthetic desktop records and transcripts, 30 synthetic live process
records and 50 agents. Process identity is injected; System Health and recovery
still read the host process table. Live transcripts carry retained tool and loop evidence. The shipping
Command Centre runs in a 1440 × 900 offscreen test window with visible scheduling,
System Health revealed, and the real health sampler enabled at its visible rate.
The test asserts that the health module has visible content and receives samples.
Recovery is enabled and its real tick runs throughout the measurement.

Cold indexing, fixture creation, recovery initialization, metadata reconciliation
and UI warmup are outside the CPU window. The offscreen window receives explicit
layout/display servicing before timing begins and a scoped foreground activity
assertion prevents App Nap during the measurement (idle system sleep remains allowed). The same 80 working nodes are
asserted before and after measurement. During measurement, one transcript receives an in-progress tool append each second,
refresh requests run twice per second, session HTTP reads run once per second,
and recovery runs every ten seconds. A consuming SSE subscriber stays connected.
The harness prefers loopback HTTP with the shipping SSE handler. When an OS
sandbox denies bind with EPERM/EACCES, it explicitly reports `sse=in-process` and
uses a consuming broadcaster stream and the same cached session read boundary;
that result excludes socket transport costs.

The process metric uses `getrusage(RUSAGE_SELF)` user + system CPU across all
threads, without dividing by core count. The main metric uses Mach thread CPU.
The extended run measures 30 seconds and enforces process CPU below 5% and main
thread CPU below 2%. The normal short suite uses broader bounds to accommodate
unoptimized builds and shared hosts. Transcript counters also reject full file
sweeps during steady-state recovery. A focused regression test covers unchanged
recovery ticks, a single changed transcript, and metadata reconciliation.

Run the acceptance measurement from `macos/Pulsar` with two build jobs:

```sh
PULSAR_PERF_TEST=1 swift test -c release --build-system native --disable-sandbox \
  --jobs 2 --filter MainWindowPerformanceTests/testSteadyStateAtInstalledScale
```

`PULSAR_PERF_BASELINE=1` retains measurement and fixture checks while suppressing
CPU acceptance limits, for measuring the previous implementation with this same
harness. It does not select an alternate implementation in the application.

The transport maintains two caches: the complete HTTP/reconnect envelope and
individual encoded rows keyed by session ID and version. A single changed row
invalidates the envelope but reuses all unchanged row encodings, including their
ISO dates. SSE emits only changed rows and removed IDs at most once per second,
only with connected subscribers. Session ordering, tree depths and process
ownership are derived with the snapshot; inbox attention is derived with the
inbox content version. Session elapsed clocks do not invalidate every row.
System Health subscribes to distinct process-owner maps rather than transcript
and recovery-evidence changes. Recovery checks seat protection only after a
witnessed mid-turn process death makes the crash path relevant. Healthy filesystem
watchers keep the changed-file index authoritative across metadata reconciliation;
only unavailable or incomplete watchers require periodic full validation. System
Health constructs scroll content lazily and caches disk, battery and power-source
metadata for 30 seconds, while CPU, memory, GPU and process readings retain their
five-second visible cadence. UI evidence stripping reuses the snapshot hierarchy.

Ordinary same-tool progress is coalesced to one native UI update per three seconds.
Session identity, process identity, lifecycle, tool/state transitions, errors and
attention changes bypass that queue. SSE has an independent one-second maximum
rate and remains current while the UI coalesces ordinary progress. Permission
attention tests cover immediate delivery while progress is queued. UI streams
omit internal evidence; recovery reads the full actor snapshot.

Optional diagnostics: `PULSAR_PERF_LOG=1` prints stage CPU totals;
`PULSAR_PERF_STACKS=1` uses the existing in-process main-thread stack capture.
Those diagnostic runs perturb CPU and are separate from acceptance measurements.

## Idle floor and concurrent writers

`testIdleAtInstalledScale` keeps the same 830/30/50 window open without writers or
manual refresh requests. Recovery stays on, Health stays visible, and real CLI
identity discovery is measured alongside deterministic fixture ownership. Its
extended window is 65 seconds, crossing the old one-minute revalidation boundary.
It requires total process CPU below 1%, zero refreshes, zero changed publications
and zero transcript bytes read after warmup.

`testManyConcurrentWriters` retains 912 records, twelve external writers appending
every 200 ms, three 16 MiB histories, the visible Health module and consuming SSE
subscriber. Its 30-second extended window requires total CPU below 5% and verifies
that every appended byte is consumed without replaying historical prefixes.

```sh
PULSAR_PERF_TEST=1 swift test -c release --build-system native --disable-sandbox \
  --jobs 2 --filter 'MainWindowPerformanceTests/(testIdleAtInstalledScale|testManyConcurrentWriters)'
```

The live layer coalesces identity, routing, map, recovery and visible Health
sampling onto one one-second clock. Session identity scans run at ten seconds
idle and two seconds only with live CLI ownership and a visible window. Kernel
executable-name selection is shared across consumers; new PIDs are checked on the
next scan, with a ten-second full-name deadline for exec/PID-reuse discovery.
Identity and usage counters are read fresh. Recovery owner checks bypass the name
cache, and signals always revalidate PID/start identity. Hidden Health does not
sample; visible Health samples every five seconds.

`PULSAR_LIVE_LAYER_AUDIT=1` enables minute summaries of refresh reasons, input
counts, metadata cycles, deadline work and changed publications in release builds.
Keep it separate from acceptance measurements. The filesystem harness drains vnode
registration and its startup reconciliation before timing steady work; it retains
the original event-delivery and CPU assertions. Host FSEvents tests are also
required: the restricted fallback cannot establish host notification behavior.

Harness numbers do not establish installed-app acceptance. The build session must
measure the installed app with its real window open: idle median below 2%, idle
p95 below 5%, and real-load median below 5%. Record minute audit output separately.

## Measured comparison

On the development Mac, release builds, 30-second CPU windows, identical settled
830/30/50 fixture and an in-progress transcript append roughly once per second:

| Implementation | Process CPU, all threads | Main-thread CPU |
| --- | ---: | ---: |
| Original hotfix, preserving the pending stall changes | 9.65% | 2.19% |
| CPU hotfix, run 1 | 2.84% | 0.78% |
| CPU hotfix, repeat | 3.24% | 0.78% |

All runs used recovery ON, the visible System Health sampler, a scoped foreground
activity assertion and a consuming in-process SSE subscriber. The managed sandbox
denied loopback binding (EPERM), so socket transport costs are excluded. Both fixed
runs passed the strict limits without diagnostic profiling enabled. They processed
58 and 56 changed-file notifications respectively (append/close notifications may
be separate), with 17 health samples each; no full transcript sweep occurred in
the CPU windows.

Validation on the final sources: full debug and release suites each passed 687
tests with 39 conditional skips and zero failures; the standalone lifecycle suite
passed all 79 tests; integration parity passed. The release build and release test
compilation used two jobs and the 300 ms expression-check warning threshold, with
zero slow-expression diagnostics. The existing map frame gate also passed its
unchanged 16.7 ms p95 limit: 9.58 ms in debug and 7.48 ms in release.
