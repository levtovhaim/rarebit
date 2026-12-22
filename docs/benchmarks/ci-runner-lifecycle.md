# Incredibuild runners from the outside: the wait, the machine and the cache

> History: every CI job runs on GitHub-hosted runners since 2026-12-22 ([how it used to work](../legacy/incredibuild-runners.md)).

[`e2e-runners.md`](e2e-runners.md) found that the wait for a machine is the Incredibuild fleet's main cost, and that no macOS job ever got one. This page looks for the causes from the outside: what happens between a job being queued and its first step, what the machine is like when it comes, and what our pipeline does when it doesn't.

- It covers one account on a free trial: ten days of CI jobs and one afternoon of probes.
- What GitHub's API and our own jobs show is measured. What the vendor's service does behind that is inferred, and each such line says so.

## In short

- **The wait isn't the machine.** A machine has been up 6–7 s when its job's first step runs. A slow start is spent before the machine exists, and since 2026-12-02 it is the normal start plus 300 s, sometimes 600 or 900 (findings 1 and 2).
- **Runners are registered that never run anything:** two for every 300 s a job waits, and 43% of all registrations (finding 3).
- **A runner takes whichever job is waiting.** One that comes late waits for the next job, which then starts in a second (finding 4).
- **Every job got a new machine** (finding 5). A Windows machine's clock is 13–15 s slow for its first minute (finding 6).
- **A cache volume comes with every Linux machine,** and Go and npm use it unasked. It is why the `validator` check's targets run 3.5× faster here than on GitHub's runner and not 2.2×, and why 143 of CI's 168 `validator` jobs here reported their unit tests from the cache without running them. It comes in copies that aren't merged, and it carries files from pull requests' jobs to `main`'s (finding 8).
- **A macOS label gets no runner registration at all,** like a label that doesn't exist (finding 10).
- **A runner killed under its job** is found by GitHub after 10 minutes, as a failed job. Nothing starts the job again (finding 12).

**Sources:**
- **The history.** Every job of every workflow run in this repository that was queued before 16:25 UTC on 2026-12-06, read from the Actions API: 480 runs and 5,941 jobs that weren't skipped. 582 of the jobs asked for an Incredibuild label (a re-run's copies of earlier jobs counted once):
  - 553 ran on the organization-level runners the vendor has registered since 2026-11-27;
  - 15 ran on 2026-11-23 on repository-level runners, which have their own ids;
  - 14 were cancelled before a runner took them.

  The 553 and the 14 are the rows of [`data/ci-runner-lifecycle-jobs.csv`](data/ci-runner-lifecycle-jobs.csv).
- **The probes.** A workflow started by hand on 2026-12-06 between 12:55 and 16:35 UTC, from the branch `probe/ib-lifecycle` (it isn't on `main`: one scenario kills its own runner). A probe job prints what it finds on its machine and leaves markers for a later job to find. GitHub-hosted runners ran the same probes as a control. There are 34 probe jobs: 20 on Incredibuild runners, 9 on GitHub-hosted ones and 5 that no runner took. Each is a row in [`data/ci-runner-lifecycle-probes.csv`](data/ci-runner-lifecycle-probes.csv).
- **The vendor's records.** Its read-only API for the account: the list of builds and their count, read at 16:51 UTC.

**Queue** is a job's wait for a machine (created → started), from GitHub's own timestamps. Medians are nearest-rank, so each is a measured value.

**Runner ids.** Incredibuild registers a one-job runner in the organization for each job and names it `Incredibuild-run-<job id>`. GitHub numbers an organization's runners in the order they are registered, and reports the number with every job. So:
- a job's **own runner** is the one named for it;
- an id that no job ran on is a runner that was registered and never took a job.

The organization's runner list would show the unused ones directly. Reading it needs an organization-admin token, which these measurements didn't use, so what each unused id was is inferred.

## The probes

| Scenario | What it runs | Runs |
|---|---|---|
| `label` | One probe job on one label; a second job cancels the run if no runner takes it | Incredibuild Linux [47659768555](https://github.com/levtovhaim/rarebit/actions/runs/47659768555), [47662255232](https://github.com/levtovhaim/rarebit/actions/runs/47662255232), [47663669912](https://github.com/levtovhaim/rarebit/actions/runs/47663669912); a macOS label [47663794778](https://github.com/levtovhaim/rarebit/actions/runs/47663794778); a made-up label [47660159046](https://github.com/levtovhaim/rarebit/actions/runs/47660159046), [47663798154](https://github.com/levtovhaim/rarebit/actions/runs/47663798154); GitHub [47652023392](https://github.com/levtovhaim/rarebit/actions/runs/47652023392), [47652026774](https://github.com/levtovhaim/rarebit/actions/runs/47652026774), [47653935368](https://github.com/levtovhaim/rarebit/actions/runs/47653935368), [47653947887](https://github.com/levtovhaim/rarebit/actions/runs/47653947887) |
| `sequence` | Five Linux and three Windows probes, 5–6 minutes apart, with a macOS-label job held in the queue for the last 19 minutes | [47654494846](https://github.com/levtovhaim/rarebit/actions/runs/47654494846) |
| `pair` | Two probes, one after the other, each compiling Go's standard library | Incredibuild [47659326125](https://github.com/levtovhaim/rarebit/actions/runs/47659326125), GitHub [47655721349](https://github.com/levtovhaim/rarebit/actions/runs/47655721349) |
| `cache-ab` | The `validator` check's own `make` targets, twice at once: with the image's Go settings, and with empty, job-local Go caches | Incredibuild [47671062942](https://github.com/levtovhaim/rarebit/actions/runs/47671062942), GitHub [47663888458](https://github.com/levtovhaim/rarebit/actions/runs/47663888458) |
| `burst` | Five probes at once | [47672303839](https://github.com/levtovhaim/rarebit/actions/runs/47672303839) |
| `kill-runner` | A job that kills its own runner processes, and a second job that watches what GitHub records | Incredibuild [47672740642](https://github.com/levtovhaim/rarebit/actions/runs/47672740642), GitHub [47663917075](https://github.com/levtovhaim/rarebit/actions/runs/47663917075) |

A probe reads the clock against an outside time source, the uptime, the image, the tool versions and the cache folders. From the environment it takes the image's version and the names of the cache and toolchain variables, and it looks at the folders those point to. It reads process names but not their arguments, and no system logs or instance metadata service. The data files leave out host names. Its markers go in the home, temporary, tool-cache and work folders, in a Docker volume and in each cache folder.

## The wait

1. **The machine isn't what a job waits for.**
   - A new Linux machine had been up 6–7 s at its job's first step, in 12 of 12 probes, whether the job had waited 10 s or 355 s. A new Windows machine had been up 3–4 s, in 3 of 3.
   - So starting the machine, registering its runner and taking the job fit in the normal start (finding 2). A 5-minute wait is spent before the machine is started.
   - GitHub's runners wait in a pool instead: theirs had been up 15–39 s on Linux and 4–7 minutes on Windows.
2. **Since 2026-12-02, a slow start is the normal start plus 300 s.** Jobs that ran on the runner named for them:

   | | Normal start, whole history | Starts of 250 s or more since 2026-12-02 12:00 UTC |
   |---|---|---|
   | Linux | 9–57 s, median 12 s (164 jobs) | 22 jobs: sixteen at 312–319 s, one at 938 s, five at 463–524 s |
   | Windows | 21–40 s, median 26 s (26 jobs) | 6 jobs: 321, 322, 323 and 328 s; 633 s; 952 s |

   - That's the normal start plus 300, 600 or 900 s for 17 of the 22 Linux jobs and all 6 Windows ones. None of the other five had the queue to itself (findings 3 and 4 have what happens then).
   - A wait that is a round number on top of the normal start is a timer, not a queue for a busy machine: an attempt that produces no runner, and the next attempt a fixed time later (inferred).
   - **It began on 2026-12-02 between 11:53 and 12:39 UTC.** A job that has the queue to itself (no other Incredibuild job of ours queued within 400 s) shows the fleet's own behaviour. The seven such jobs up to 11:53 that day all started in 11–41 s. The next one, queued at 12:39, waited 938 s, and of the eleven since, three started in under a minute. No commit touched our workflows or `ci/` between 10:26 and 14:00 UTC that day.
   - **All starts, not only the clean ones:** since 2026-12-02 12:00 UTC, 37 of 119 Linux starts and 9 of 23 Windows starts waited 290 s or more. Before, 13 of 353 and 2 of 58 did, each in a burst, with other jobs queued in the same two minutes.
   - **Idle time doesn't explain it.** Since 2026-12-02 the share of Linux jobs that started in under a minute was about the same whether the fleet had been idle for under 2 minutes (10 of 14), 2–10 minutes (23 of 34) or 10–60 minutes (33 of 48). After more than an hour it was 5 of 12. Of the 11 jobs queued while another job of ours was still running, 2 did.
   - **It hits groups of jobs.** Two jobs queued in the same second both started after 312 s (run [47671062942](https://github.com/levtovhaim/rarebit/actions/runs/47671062942)), and three Windows jobs of three runs, queued within 3 s on 2026-12-06, after 321–323 s.
   - **A wait can pass the first 300 s too.** A Linux probe queued alone had no runner after 488 s, when its run was cancelled ([47662255232](https://github.com/levtovhaim/rarebit/actions/runs/47662255232)). One queued 6 minutes after that started in 11 s.
3. **While a job waits, runners are registered for it that never run anything.**
   - The 19 jobs that had the queue to themselves show it cleanly:

     | Start | Jobs | Unused runner ids just before the job's runner |
     |---|---|---|
     | 11–41 s | 10 | 0 each |
     | 312–317 s | 6 | 2 each |
     | 938 s | 1 | 6 |
     | 397 s and 2,467 s, both in the evening of 2026-12-02, on runners named for other jobs | 2 | 1 and 5 |

   - So each 300 s of waiting uses up two registrations. The two probe jobs that started together after 312 s came after four.
   - **The same runner name is registered again while its job waits.** 18 names appear under more than one runner id, one of them under three, and each of those runners ran a job. Job 146099611221 (run [47655060670](https://github.com/levtovhaim/rarebit/actions/runs/47655060670)) waited 524 s: runners 917, 923 and 930 all carried its name, and took jobs 175, 344 and 524 s after it was queued. The third one ran it.
   - **Another job's arrival does what the timer does.** In the burst of five ([47672303839](https://github.com/levtovhaim/rarebit/actions/runs/47672303839)) three jobs started in 10–11 s, and two were still waiting 249 s later, when a sixth job was queued. That job's own runner came 10 s later and took one of the two. A new runner named for each of the two came 13 and 25 s after that, before their 300 s were up. The six jobs used ten registrations.
   - Over the whole history, 971 runner ids were used up for 553 jobs: 418 registrations (43%) ran nothing.
   - **What this adds up to (inferred):** a job's first registration sometimes leads to no machine. Nothing notices until the service goes over the waiting jobs again, which it does 300 s later and when another job is queued, and it then registers new runners for them. The registrations' own states aren't visible to us (see Next).
4. **A runner takes whichever job is waiting, and one that comes late waits for the next job.**
   - 307 of the 553 jobs ran on a runner named for another job. When several jobs wait, runners and jobs pair up in the order they meet.
   - A runner can come after its job has gone. In the sequence, `s1` waited 355 s and ran on another job's runner. The runner named for `s1` came up 713 s after `s1` was queued; it had been up 53 s when it ran `s2`, which had waited 1 s. The runner named for `s2` came up 135 s after `s2` was queued; it had been up 221 s when it ran `s3`, which had also waited 1 s.
   - So a 1-second start is a leftover runner, and the service doesn't stop making a runner when the job it was for has started elsewhere.

## The machine

5. **Every job got a machine that no job had used before.**
   - No probe found a marker from an earlier job outside the cache volume: 14 Linux and 3 Windows probes on Incredibuild, the two that ran on runners that had been waiting among them (finding 4).
   - In the history, no Incredibuild runner ran two jobs (568 runners).
   - [`ci-runner-findings.md`](ci-runner-findings.md) (finding 5) read a burst of 20 jobs as using 16 machines, and [ADR 0119](../adr/0119-browser-tests-play-the-whole-stack-on-incredibuild-linux.md) took that to mean machines are reused. That count was of runner names, and a name repeats when a job's runner is registered again (finding 3). By runner id, the burst's 20 Linux and 20 Windows jobs (run [46462267626](https://github.com/levtovhaim/rarebit/actions/runs/46462267626)) used 20 runners each, under 16 names each.
   - What one job can leave for another is the cache volume (finding 8). ADR 0119's caution about what a pull request's job could leave behind holds for that volume, not for the machine.
6. **A Windows machine starts with its clock 13–15 s slow, and corrects it during the job's first minute.**

   | Probe | At the first step | After 20 s | After 60 s | Windows' own reading at the start |
   |---|---|---|---|---|
   | `w0` | −13.4 s | −13.7 s | +0.4 s | not synchronized, source "Local CMOS Clock"; 14.0 s behind `time.windows.com` |
   | `w1` | −14.5 s | −14.2 s | +0.6 s | the same; 14.7 s behind |
   | `w4` | −12.7 s | −12.9 s | +0.8 s | the same; 13.7 s behind |

   - The history shows it on every Windows job. A step's times come from the runner's clock and the job's start from GitHub's, and on all 81 Incredibuild Windows jobs the first step "starts" before the job does: by 11–36 s, median 16 s. On Linux the difference is 0–2 s (472 jobs), and the probes read the Linux clock within 0.8 s.
   - GitHub's Windows runner was synchronized, from the hypervisor's time source, and read within a millisecond of the same server.
   - What it touches: step times and log timestamps of a Windows job's first minute are off by that much, and anything that compares the local clock with a remote one in the first seconds (a token's "not before", a certificate's start date) sees a clock 13 s in the past.
7. **The images are older than GitHub's, and the machines differ.**

   | | Incredibuild | GitHub-hosted |
   |---|---|---|
   | Linux image | `ubuntu24` 20260615.205.1, last package change 2026-10-28 | `ubuntu24` 20261129.29.1, last package change 2026-11-29 |
   | Runner agent | 2.338.0 on Linux, 2.338.2 on Windows | 2.338.2 |
   | Docker | 29.9.1, one registry mirror | 28.0.4, no mirror |
   | Git, default Go | 2.54.0, 1.24.13 | 2.56.1, 1.26.11 |
   | Linux machine | 8 vCPUs, 15.7 GB, 95 GB root disk; the job runs in a container on it | 4 vCPUs, 15.3 GB, 145 GB root disk with 88 GB free |
   | Windows image | Server 2022 build 20348.5761, last update 2026-10-23 | build 20348.5870, last update 2026-11-30 |
   | Windows machine | 4 vCPUs, 8 GB, C: 200 GB with 24 GB free | 4 vCPUs, 16 GB, C: 255 GB with 77 GB free |

   - Our jobs take their tools from `.mise.toml`, so the image's Go or Node isn't what they run. What they do take from the image is Git, Docker, `gcc` and the system libraries.
   - 24 GB free on Windows is enough for the browser tests today (three browsers and the fake game). It isn't much for a build that pulls images or SDKs.
8. **The Linux image comes with a cache volume, shared by all our jobs, and Go and npm use it without being asked.**
   - A 100 GB volume is mounted on every Linux machine the probes read (9 machines), with 0.5–0.7 GB in it. The image's environment points `GOCACHE`, `GOMODCACHE`, npm's cache and those of pip, uv, Yarn and Gradle at it, so `go` and `npm` in any job read and write it. On Windows the probes found no such variables or folders.
   - It holds what our own jobs wrote: a Go build cache of 400–560 MB (in one copy, files from 2026-11-27 to 2026-12-03), the Go modules (81 MB, 2026-11-27) and an npm cache (40 MB; in one copy the newest file was from a pull request's job 37 minutes earlier).
   - **It comes in copies, and a job's writes go into one of them.**
     - Three probes within 5 minutes each found a different copy (400, 407 and 433 MB of Go build cache), none with the marker, or the 164 MB of compiled packages, that the probe before it had just left.
     - A probe 39 minutes later found the third one's marker in every cache folder.
     - In the burst, three machines booted in the same second. One mounted the copy the first of those probes had saved two hours before, with its marker and its 564 MB. The other two mounted the copy with the fourth probe's marker, and each then saved its own: the burst's two late machines mounted one each.
     - So a machine gets a copy of some earlier job's volume, not always the newest, and two jobs that run at once start two lines that aren't merged (how a copy is chosen is the vendor's to say).
   - **What it's worth to us:** the `validator` check's `make` targets, same commit, same Go:

     | Runner | Go caches | `make validator` | `make validator-integration` | Both |
     |---|---|---|---|---|
     | Incredibuild, 8 vCPUs | the image's (433 MB build cache) | 3.8 s, with the unit tests' results from the cache | 22.7 s | 26.6 s |
     | Incredibuild, 8 vCPUs | empty, job-local | 21.7 s | 21.8 s | 43.5 s |
     | GitHub-hosted, 4 vCPUs (two jobs) | empty | 64.8 s, 66.0 s | 28.4 s, 28.9 s | 93.3 s, 94.9 s |

     So of the 3.5× over GitHub's runner, 2.2× is the machine and the rest is the cache. CI's own `validator` jobs agree: a median of 26 s for the step here (168 jobs) against 87 s on GitHub (13 jobs, 2026-12-01).
   - **Part of that gain is tests that didn't run.** With the image's cache, `go test -race ./...` printed `(cached)` for all seven packages: Go reuses a test's result when the test binary and what it read are unchanged, and the volume holds those results too. Of CI's 168 successful `validator` jobs on this fleet, 143 reported all seven packages' unit tests from the cache (69 of them on `main`), 6 reported five of the seven, and 19 ran them all. The step's median was 26 s in the first group and 47 s in the last. `validator-integration` passes `-count=1`, so its tests ran in every job. Each job's two counts are in the jobs file (`go_test_ok_from_cache`, `go_test_ok_run`).
   - **C and C++ get nothing from it by default.** `CCACHE_DIR` and `SCCACHE_DIR` are set, but the folders don't exist, no compiler wrapper is on the `PATH` and `gcc` isn't wrapped. `RUSTC_WRAPPER` is set, which fits the account's runner type ("Rust (Linux)"). So the `native` check, which [ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md) moved off the fleet, would gain nothing from the volume as it is.
   - **It is a cache of the kind ADR 0044 keeps out.** [ADR 0044](../adr/0044-ci-tools-from-mise-without-its-env.md) has no job restore anything from the Actions cache, because one job can write what later jobs would restore. This volume works the same way without a workflow asking for it: pull requests' jobs write to it, and later jobs read it, on `main` too: compiled packages, modules and test results. The images that ship are built on GitHub-hosted runners, inside Docker, and never see it; the `validator`, `e2e` and `e2e-fake` checks do, and those jobs hold no credentials beyond their run's own token. Whether they keep the volume is a decision for [#67](https://github.com/levtovhaim/rarebit/issues/67); the table above is its price, about 17 s a `validator` job.
   - The vendor's build list shows `cache_used: false` and no cache numbers for every run, so its own records don't count this volume.
9. **The machines are in the central United States.**
   - Cloudflare answered every Incredibuild probe from its Chicago site. It answered GitHub's runners from Portland, San Jose and Washington.
   - A TCP connection to ECR in `eu-central-1`, where our images are, took 99 ms from Incredibuild and 144 ms from GitHub's runner; to `github.com`, 21 ms and 14 ms.
   - Docker Hub's rate-limit check came back without limit headers from Incredibuild's machine, and with a limit of 100 pulls an hour from GitHub's. The `e2e` check pulls its Postgres, Redis and nginx images, and its builds' base images, from Docker Hub on every run, so that matters there.
   - Hashing 1 GiB took 0.6 s (GitHub: 0.8 s), and a 256 MB direct write ran at 0.9–1.1 GB/s (GitHub: 2.7 GB/s).

## macOS labels

10. **No runner is registered for a macOS label: the service doesn't act on it.**
    - Every job on `incredibuild-macos-latest`, `-26` and `-15` stayed queued without a runner until it was cancelled: 7 jobs, the longest for 24 hours, which is GitHub's limit (run [47099439104](https://github.com/levtovhaim/rarebit/actions/runs/47099439104)).
    - **Nothing is registered when the job is queued.** In run [47638699968](https://github.com/levtovhaim/rarebit/actions/runs/47638699968) the three labels were queued in the same second as a Linux and a Windows job. Those two started in 11 s and 24 s on runners 866 and 865, and the next run's jobs, queued 27 s later, took 867 to 869. The three macOS jobs waited an hour.
    - **Nothing is registered later either.** A Linux or Windows job that waits uses up two runner ids every 300 s (finding 3). While the 24-hour job waited alone overnight, at most one id was used up in the organization in 21 hours.
    - **A label that doesn't exist behaves the same way.** `incredibuild-macos-26` and a made-up `incredibuild-nosuchlabel` waited 6 minutes side by side, alone in the queue (runs [47663794778](https://github.com/levtovhaim/rarebit/actions/runs/47663794778) and [47663798154](https://github.com/levtovhaim/rarebit/actions/runs/47663798154)). Four ids were used up before the next jobs' runners, and those were two Linux jobs that each waited 312 s: two ids each, as in finding 3.
    - **The vendor's records class them the same way too.** Its build list marks each run as using its runners or not. Runs whose only vendor label is a macOS one, and the made-up label's runs, are marked as not using them. A run whose Linux jobs waited 15 minutes and were cancelled before any machine came ([46663149503](https://github.com/levtovhaim/rarebit/actions/runs/46663149503)) is marked as using them.
    - So the stop is where the service matches a job's label to something it serves, before any machine is asked for. A shortage of Macs would look different: the job would be accepted and then wait, as that Linux run did.
    - What decides it can't be seen from outside. The console lists the three macOS labels, and the account's one runner definition is a Linux type, though Windows labels are served.

## The vendor's records

11. **They are GitHub's workflow runs, one record per attempt, for every workflow in the repository.**
    - Its 7-day count was 515. GitHub lists 502 runs for the same seven days, with 515 attempts between them.
    - The average duration agrees too: 414.9 s in the vendor's records, 415.3 s from GitHub's timestamps (attempt start → last update).
    - Runs that had no Incredibuild job are recorded as well, and a few carry the workflow's name in place of the run's title.
    - A record has the run's start, end and status. There's no queue time, no machine start time and nothing per job, so none of the waits on this page can be read from it. The run whose runner was killed (finding 12) is simply `Failed`.
    - Cache and acceleration fields are empty for every run (finding 8).
    - So for this fleet the timings have to come from GitHub's API, as [`plat bench ci`](../../platform/cli/README.md) takes them.

## Our side

12. **A runner that dies under its job is found by GitHub after 10 minutes, and nothing starts the job again.**
    - 568 jobs started on the fleet. 13 failed, each with our own step's exit code. No machine was lost under a running job.
    - **The drill:** a job killed its own runner processes (`Runner.Listener` and `Runner.Worker`) 21 s after it started, and a second job on a GitHub-hosted runner read the job's record every few seconds.

      | | On Incredibuild | On a GitHub-hosted runner |
      |---|---|---|
      | After the kill | `in_progress`, the step shown as running | the same |
      | The end | 10 min 0 s after the job started: `failure`, "The self-hosted runner lost communication with the server" | 17 min 0 s after the job started: `cancelled`, "The job has exceeded the maximum execution time of 12m0s" |
      | The job's log | none | none |

    - So on this fleet a lost runner costs 10 minutes whatever the job's `timeout-minutes` (the drill's was 12). The check goes red with no log, and somebody has to re-run it: neither GitHub nor the vendor's service started the job again.
    - On GitHub's own runner the same kill was ended only by the job's timeout, plus 5 minutes. The checks that run on this fleet have 30-minute timeouts.
13. **What the wait costs each check, since 2026-12-02 12:00 UTC:**

    | Check | Jobs | Queue median | Queue mean | Waited 290 s or more | Run median |
    |---|---|---|---|---|---|
    | `validator` | 40 | 24 s | 237 s | 17 | 36 s |
    | `e2e` (the whole stack) | 24 | 40 s | 133 s | 5 | 131 s |
    | `e2e-fake`, Linux | 16 | 28 s | 179 s | 6 | 83 s |
    | `e2e-fake`, Windows | 16 | 75 s | 237 s | 7 | 81 s |

    - Before that, `validator` waited a median of 11 s and a mean of 44 s (129 jobs).
    - `validator`'s whole job on GitHub's runners took a median of 102 s with a 2–3 s queue (13 jobs, 2026-12-01). Here its run is 36 s, so on the median it still wins, and on the mean (237 s + 36 s) it no longer does.
    - **A second copy on a GitHub-hosted runner would cap it.** Suppose every job that had waited more than 60 s had been started there as well, 5 s later, and the first copy to get a machine had been kept. The Linux jobs' total wait since 2026-12-02 would have been 1.2 hours and not 5.4 (119 jobs, 46 second copies), and the Windows jobs' 18 minutes and not 86 (23 jobs, 12 copies). This counts waits only: the copy would run on a slower machine, without the cache volume.
14. **The fallback runbook, against these measurements** ([`ci-runner-fallback.md`](../runbooks/ci-runner-fallback.md)):
    - **"Jobs on a label nobody serves stay queued for up to a day, with no error"** holds: the 24-hour macOS job, and the made-up label (finding 10). It is also what the end of the trial would look like if the labels stop being served: no failure and no alert, only required checks that stay pending.
    - **Its first symptom, a job queued "well past the usual start-up",** can't tell an outage from the 300-second step until 10 minutes or more have passed. Since 2026-12-02, 4 Linux and 4 Windows starts took more than 600 s and then ran.
    - **`verify`'s 10-minute rule** sits between the second and the third 300-second step. A start at 600 s plus the normal start fails it while the fleet works as it does every day. It did on 2026-12-03, when a Windows probe started after 642 s ([47109397282](https://github.com/levtovhaim/rarebit/actions/runs/47109397282)).
    - **It has no row for a lost runner.** Finding 12 has what one looks like. "Re-run failed jobs" is the fix there, since the fleet itself is fine.
    - **The switch itself** (`RUNNER_FLEET=github` and a full re-run) wasn't drilled again. Its last drill is the runbook's, on 2026-11-27.

## Questions for the vendor

1. **macOS:** is `incredibuild-macos-*` served on a trial account, and what turns it on? The jobs get no runner registration at all: 146047853098 and its two siblings in run [47638699968](https://github.com/levtovhaim/rarebit/actions/runs/47638699968) (an hour), 144228999436 in run [47099439104](https://github.com/levtovhaim/rarebit/actions/runs/47099439104) (24 hours).
2. **The 300-second step:** what happens to a job's first runner registration when no machine comes, and what is the timer? Jobs 143503260303, 143518254407, 143732470484, 144017367974, 144078012202 and 144148099304 each ran alone and started after 312–317 s, after two unused registrations; 146150042343 and 146150042582 did so together.
3. **2026-12-02:** what changed between 11:53 and 12:39 UTC? Job 143440927615 (queued 11:53) started in 13 s; job 143467556857 (queued 12:39) waited 938 s, after six unused registrations.
4. **Late runners:** is it intended that a runner is started for a job that has already run? The runners named for jobs 146100463212 and 146104389438 (finding 4).
5. **The Windows clock:** can the image synchronize its clock before the runner takes a job? Jobs 146098461484, 146102343641 and 146109657214.
6. **The images:** how often are they rebuilt? The Linux one is `ubuntu24` 20260615.205.1 with runner agent 2.338.0.
7. **The cache volume:** how is the copy a machine mounts chosen, are copies ever merged, and can a repository scope it by branch or turn it off?
8. **A lost runner:** does the service notice a runner whose process has died, and can it fail or restart the job sooner than GitHub's 10 minutes? Job 146155412733.
9. **Windows disk:** is 24 GB free on C: the intended size?
10. **Limits:** how many jobs may run at once on a trial, and what happens to a served label on the day the trial ends?

## Limits

- **One account, one trial, ten days.** Another plan or region may be provisioned differently.
- **Runner ids are read from jobs only.** What an unused id was is inferred from the pattern, not seen. The organization's runner list would settle it (see Next).
- **The probes are one afternoon,** with few jobs per case: 3 Windows clock readings, 2 jobs on waiting runners, one cache comparison and one lost runner per fleet, one burst.
- **Other CI ran during the sequence.** Five pull requests' runs queued about 20 Incredibuild jobs between 13:27 and 13:42 UTC, so the runner ids around `s1` can't be assigned to jobs. The extra runners of finding 4 came with those jobs.
- **One outside clock and one location service.** The clock offsets are good to about a second. The first two control runs used a cached time source, and their clock columns are empty in the data.
- **The cache volume's behaviour** is described from what nine machines mounted, not from its design.
- **Not run:** a burst of more than five jobs, a network cut inside a job on a vendor machine, and a fleet switch while jobs are queued.

## Next

These are decisions and checks this page doesn't make:
- **Ask the vendor** the questions above, with the run and job ids.
- **Read the organization's runner list during a slow start,** with an organization-admin token or in the organization's settings page. It shows each registration's name and state, and would replace the inference in finding 3.
- **The cache volume** against ADR 0044 (finding 8): keep it for the checks' speed, give the jobs on this fleet job-local caches (about 17 s a `validator` job), or at least have the unit tests run every time, as `validator-integration`'s do (`-count=1`; its cost wasn't measured).
- **`verify`'s 10-minute rule** and the runbook's rows (finding 14): fit the rule to the 300-second steps, and add the lost runner.
- **The policy's break-even** ([ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md)) was measured before 2026-12-02. Finding 13 has each check's wait since then.
- **A second copy of a waiting job** on a GitHub-hosted runner would cap the wait (finding 13). It needs a design: which copy the required check accepts, and how the other is cancelled.
- **The trial ends on 2026-12-23.** What a label does after that isn't known; finding 10 shows what an unserved label looks like.

## How to repeat

```sh
# one probe job on a label; a second job cancels the run after 8 minutes if no runner took it
gh workflow run spike-runner.yml --ref probe/ib-lifecycle -f scenario=label -f label=incredibuild-ubuntu-2404 -f minutes=8
# the others: sequence, pair, cache-ab, burst (-f count=5), kill-runner
gh workflow run spike-runner.yml --ref probe/ib-lifecycle -f scenario=cache-ab -f label=incredibuild-ubuntu-2404
```

- Each probe prints its facts as `FACT key=value` lines in the job's log.
- One vendor scenario at a time: a second one in the queue changes which runner takes which job.
- The history is `gh api repos/<owner>/<repo>/actions/runs` and each run's `jobs?filter=all`, read-only.
- The test counts are the `ok` lines of each `validator` job's log (`gh api repos/<owner>/<repo>/actions/jobs/<job id>/logs`): one per package, ending in `(cached)` when the result came from Go's cache.
