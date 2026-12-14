# Laboratory-baseline development and validation infrastructure

This repository builds and validates GSM software against the **fixed software environment of the GSM laboratory**.
A build that succeeds on a developer machine, or in any newer environment, says nothing about the laboratory; only
the evidence levels below do, and each says exactly what it proves.

The laboratory is fixed. Its kernel, operating system, compiler, glibc, system libraries and Osmocom versions are
never changed to make software build. Software adapts to the laboratory.

## 1. Deployment model

```
  Intel / AMD64 node ("bsc")                         NXP LX2160A / ARM64 node ("bts")
  osmo-bsc + A-worker                 Abis/IP        osmo-bts (+ osmo-trx)
  Ubuntu 18.04, GCC 7.5, glibc 2.27   <-------->     LSDK 2004, Linux 4.19.90-rt35 PREEMPT_RT, Cortex-A72
  profile lab-amd64 (native build)                   profile lab-arm64 (cross build on AMD64)
```

Every concept is kept separate, and no result is ever transferred from one to another:

| Concept | What it is | What it can prove |
|---|---|---|
| developer host | any machine | nothing about the laboratory (L0) |
| build environment `be-bionic-amd64` | container image, from the provided Ubuntu 18.04.5 archive + exact locked packages | that the code builds against the baseline (L1) |
| build environment `be-bionic-cross-arm64` | the same base + Ubuntu 18.04 AArch64 cross toolchain + a selected arm64 sysroot | that the code cross-builds against the baseline (L1) |
| target `amd64-bionic`, `arm64-lx2160a` | ABI descriptions (`targets/`) | static conformance (L2) |
| container runtime | the build image on the **host** kernel | unit/integration behaviour on the host kernel (L3/L4), never the lab kernel |
| LX2160A board | the real hardware | runtime compatibility (L5): the only runtime evidence for ARM64 |

The selected arm64 sysroot is **not** the board's root filesystem: the libraries actually installed on the board are
unknown until the board kit measures them.

## 2. Baselines and facts

`baselines/<id>/` describes one laboratory state as data:

| File | Content |
|---|---|
| `components.tsv` | per component: selected version, tag, tag object, commit, tree, source provider, upstream URL, laboratory evidence, deployment node |
| `facts.tsv` | every laboratory fact with a status and its evidence |
| `build.conf` | the laboratory's prefixes and configure flags; blocked/excluded parts with reasons |
| `variants/` | downstream variants kept separate from the upstream selection (e.g. the company osmo-trx fork) |

Fact statuses: `board-measured` (captured on the board), `lab-repo` (laboratory superproject), `lab-config` (company
configuration/installer), `selected` (project-owner decision), `derived` (computed statically from other facts),
`provisional` (chosen here until evidence exists), `unknown`. A status only changes through new evidence. Selected
versions, laboratory repository evidence and board-installed versions are always separate facts.

Current baseline: `lab-2026.02` (laboratory superproject `cea853b`, Pipeline 2119). Inspect it with
`./gsm profile show lab-amd64` and `./gsm facts`.

## 3. Validation levels

| Level | Evidence | Claim allowed |
|---|---|---|
| L0 | `./gsm build` without a profile (host toolchain) | none about the laboratory |
| L1 | build + link in the profile's image against exactly the baseline | "builds and links against baseline B for target T" |
| L2 | static checks (`./gsm --profile P check`): ELF machine/interpreter, NEEDED closure, RPATH hygiene, highest GLIBC/GLIBCXX vs the target caps; references to kernel capabilities newer than the target kernel | "statically conformant"; kernel findings are **static** |
| L3 | unit tests (`build --check`) in the AMD64 container, as the invoking user's uid (not root) | "unit tests pass on the HOST kernel"; not executed for ARM64 |
| L4 | integration tests in the available test environment | as recorded, with its environment |
| L5 | runtime on the LX2160A (board kit) | the only runtime-compatibility claim |

Every run writes `_targets/<profile>/evidence/<run>/` (`manifest.txt`, `sources.tsv`, `results.tsv`) and the logs in
`_targets/<profile>/logs/<run>/`. `./gsm --profile P evidence show` prints the results and the claims they support.

## 4. Commands

```sh
./gsm profile list | show <profile>
./gsm facts [--status board-measured|lab-config|selected|derived|provisional|unknown]
./gsm image base                         # import the provided archive (SHA256-verified)
./gsm image lock <environment>           # resolve the exact package closure (review + commit the lock)
./gsm image build|verify <environment>   # build the locked image; verify installed == lock
./gsm --profile <p> sources verify|fetch|deps
./gsm --profile <p> build [--check] [--jobs N] [--with <component>=<path>[@<ref>]] [component...]
./gsm --profile <p> check [--with <component>=<path>[@<ref>]] [component...]
./gsm --profile <p> evidence list|show [run]|compare <run> <run>
./gsm preserve snapshot <dir> | compare <a.json> <b.json> [--expect <rules.json>]
```

Without `--profile`, every existing command (`init status order verify doctor build env bump`) behaves exactly as
before and carries no laboratory claim.

### Validating your own changes against the laboratory
`--with osmo-bsc=apps/osmo-bsc` replaces one component by a developer tree (its tracked files as they are in the work
tree; `@<ref>` exports a commit instead). Everything else stays at the baseline. The evidence records the overlay's
commit, whether it was modified, and a hash of the modification. This is how A-worker and any downstream fork are
validated: the baseline is never adapted to them. A developer tree that is not a submodule lives in `_work/<name>`
(ignored; e.g. `_work/osmo-bsc-aworker`, the A-worker port), so no submodule's refs or checkout change.
`check --with` runs the static checks on that overlay's build.

## 5. Sources and preservation

* Baseline sources are exported with `git archive` from the **existing submodule object stores** (read-only;
  `GIT_OPTIONAL_LOCKS=0`); commit, tree and tag object are verified before every export. Components that are not
  submodules (liburing, osmo-pcu, variants) come from `_cache/mirrors/` (`sources fetch`, provenance recorded).
* Version strings are produced by each component's own `git-version-gen` in a temporary shared clone.
* Nothing changes a submodule (content, refs, branches, remotes, worktrees), `.gitmodules`, a gitlink,
  `components.conf`, `config/build.conf`, `_build/` or `_install/`. Containers mount the repository read-only.
* `./gsm preserve` fingerprints the actual Git state of the superproject and every submodule (HEAD, refs, index
  content, tracked-diff hashes, untracked/ignored file content, gitlinks, config, object stores) and compares two
  fingerprints against explicit expectation rules.

## 6. Build environments

`environments/base.conf` names the provided archive and its SHA256. `./gsm image lock` resolves the full package
closure (versions + .deb SHA256) into `environments/<env>/packages.lock` (and `sysroot.lock` for ARM64); the image
build installs exactly that and fails if the installed set differs. The amd64 packages come from one fixed snapshot of
the Ubuntu archive; arm64 packages from ports.ubuntu.com (not covered by the snapshot service), pinned by version and
SHA256. The package versions are `provisional` until the laboratory's `dpkg -l` is available.

Image tags are content-addressed (`gsm-infra/<env>:<hash of base, Dockerfile, locks, installer>`). The legacy Docker
builder is sufficient (buildx is not required).

## 7. Reuse

A new laboratory state is a new `baselines/<id>/`; a new platform is a new `targets/*.conf` (+ environment); a new
project or fork is a profile and/or `--with`. Nothing project-specific lives in `lib/gsm/`.

## 8. Overlay work areas and self-tests

Overlay runs (`--with`) build in `_targets/<profile>/overlays/<id>/` and only *read* the profile's baseline stages,
so a failing developer tree can never replace or delete the validated baseline build. `tests/infra/l2-negative.sh`
plants known defects (x86-64 binary, GLIBC above the cap, missing NEEDED, pidfd/close_range references) and
verifies that the static checker reports each of them.

## 9. Current status (baseline lab-2026.02)

| Profile | L1 build | L2 static | L3 tests | Open points |
|---|---|---|---|---|
| lab-amd64 (BSC node) | liburing .. osmo-bsc 1.14.0: PASS | PASS (highest GLIBC_2.25); kernel verdict withheld (Intel-node kernel unknown) | 5 PASS; libosmocore io_uring test FAILS in the container (seccomp denies io_uring_setup; environment-caused, recorded) | Intel-node kernel: run `probes/bsc-node.sh` on the node |
| lab-amd64 + A-worker (`--with osmo-bsc=_work/osmo-bsc-aworker@<ref>`) | PASS | PASS (highest GLIBC_2.27 = cap); kernel verdict withheld | 27/27 PASS; L4 `contrib/aworker/l4-sigtran-e2e.sh` 28/28 (SCTP, host kernel) | see `reports/aworker-intel-port.md` |
| lab-arm64 (BTS/TRX node) | liburing .. osmo-bts 1.10.0: PASS; osmo-trx BLOCKED | PASS (AArch64, highest GLIBC_2.25); liburing: io_uring syscalls need Linux >= 5.1 (static finding vs 4.19.90) | not executable on the AMD64 host | osmo-trx 1.7.2 back end (reports/osmo-trx-1.7.2-backends.md); board facts (L5) |

Run evidence lives in `_targets/<profile>/evidence/` and is reproduced by re-running the commands above.
