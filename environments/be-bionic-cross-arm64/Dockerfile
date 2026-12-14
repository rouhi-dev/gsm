# ARM64 cross-build environment for the LX2160A BTS/TRX node (runs on AMD64). Built by
# `./gsm env build be-bionic-cross-arm64` (context: environments/). FROM the provided Ubuntu 18.04.5 amd64 base archive,
# then EXACTLY packages.lock (Ubuntu 18.04 AArch64 cross toolchain: GCC 7.5, glibc 2.27, kernel headers 4.15) and the
# target sysroot /opt/sysroot extracted from the SHA256-checked .debs of sysroot.lock. The sysroot is a SELECTED
# Ubuntu 18.04 arm64 library set; it is NOT the board's LSDK 2004 root filesystem.
ARG BASE
FROM ${BASE}
ARG SNAPSHOT_URL
ARG PORTS_URL
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
COPY be-bionic-cross-arm64/packages.lock be-bionic-cross-arm64/sysroot.lock common/install-locked.sh /etc/gsm-infra/
RUN bash /etc/gsm-infra/install-locked.sh "$SNAPSHOT_URL" "$PORTS_URL"
