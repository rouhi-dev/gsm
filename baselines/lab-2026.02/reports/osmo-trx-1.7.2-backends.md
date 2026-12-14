# Evidence report: back ends of upstream osmo-trx 1.7.2 for the LX2160A (ARM64) node

Status: **evidence only, no decision.** `build.conf` keeps osmo-trx BLOCKED until the project owner selects a back end.
Source: osmo-trx tag 1.7.2 (`84332aab` -> commit `1f701843320a`, tree `307a355b8eea`), read from the existing
`apps/osmo-trx` object store; package availability queried read-only from ports.ubuntu.com (bionic, bionic-updates,
bionic-security) on 2026-12-14.

## 1. What 1.7.2 requires (configure.ac at 1f701843)

| Item | Requirement | Where |
|---|---|---|
| always | libosmocore, libosmovty, libosmoctrl, libosmocoding >= 1.10.0 (baseline: 1.12.1) | configure.ac:85-88 |
| always | libusb-1.0, fftw3f (unconditional) | configure.ac:288-289 |
| C++ | C++11 compiler (GCC 7.5 cross: available) | configure.ac (AX_CXX_COMPILE_STDCXX_11) |

One binary per selected back end (Transceiver52M/Makefile.am):

| Option | Binary | Library requirement | bionic arm64 (ports) | Buildable from the baseline sysroot? |
|---|---|---|---|---|
| `--with-uhd` | osmo-trx-uhd | uhd (>= 3.11 / >= 3.9 / >= 3.5 code paths); for UHD < 4.2 also `-lboost_thread`; boost headers | libuhd-dev **3.10.3.0-2**, libboost-thread-dev 1.65.1 | yes (UHD 3.9 code path); not yet compiled |
| `--with-lms` | osmo-trx-lms | LimeSuite | liblimesuite-dev **17.12.0** | probably; not yet compiled |
| `--with-ipc` | osmo-trx-ipc | none beyond the common ones | - | yes; not yet compiled |
| `--with-bladerf` | osmo-trx-blade | libbladeRF **>= 2.0** | libbladerf-dev **0.2016.06** | **no** (version below the requirement) |
| `--with-usrp1` | osmo-trx-usrp1 | usrp >= 3.3 (+ boost) | no libusrp package | **no** |

## 2. SIMD on AArch64

* `--with-sse` is the default, but `AX_SSE` enables SSE only for x86 `host_cpu`: on aarch64 the generic C kernels are
  used.
* `--with-neon` / `--with-neon-vfpv4` compile `Transceiver52M/arch/arm/*_neon.S` with `-mfpu=neon[-vfpv4]`: these
  are 32-bit ARMv7 (AArch32) options and assembly, **not valid for AArch64**. They must not be used for the LX2160A.
* The laboratory flags `-march=native -msse4.1 -mfma` (facts.tsv `flags.osmo-trx`) are x86-only and belong to the
  company fork's x86 build; they cannot apply to an ARM64 build.

## 3. Relation to the laboratory radio

* The laboratory deployment drives a **CPRI** radio through the company fork (`/dev/faraz_cpri_N`, closed library
  `libfarazcpri`; `variants/osmo-trx-frb.tsv`). **Upstream 1.7.2 has no CPRI back end**: none of the options above
  talks to that radio.
* `gsm-lab`'s `lab/topologies/sdr-b210.yaml` describes a USRP B210 on the BBU (`dev_args type=b200`): that would be the
  UHD back end. Which radio upstream 1.7.2 is meant to drive on the board is **not established** by any evidence.

## 4. What a decision needs

1. Which radio/back end upstream osmo-trx 1.7.2 must serve on the LX2160A (UHD/B210, LimeSDR, IPC to a separate
   driver process, or none: the CPRI fork remains a separate variant).
2. For UHD: the UHD version installed on the board and matching B210 FPGA/firmware images (offline).
3. Once decided, `build.conf` gets `CONFIGURE[osmo-trx]` with status `selected`, and the sysroot list
   (`environments/be-bionic-cross-arm64/sysroot.txt`) gains exactly the back end's libraries + fftw3 + libusb.
