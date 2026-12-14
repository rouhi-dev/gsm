# Intel/AMD64 BSC-node build environment. Built by `./gsm env build be-bionic-amd64` (context: environments/).
# FROM the provided Ubuntu 18.04.5 amd64 base archive (imported after SHA256 verification), then EXACTLY the packages of
# packages.lock: the image build fails if the installed set differs from base + lock.
ARG BASE
FROM ${BASE}
ARG SNAPSHOT_URL
ARG PORTS_URL
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
COPY be-bionic-amd64/packages.lock common/install-locked.sh /etc/gsm-infra/
RUN bash /etc/gsm-infra/install-locked.sh "$SNAPSHOT_URL" "$PORTS_URL"
