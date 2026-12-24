FROM debian:trixie-slim
RUN apt-get update -q && apt-get install -y -q --no-install-recommends \
    pciutils iproute2 openssh-client curl python3 python3-yaml gpg openssl procps kmod gawk xz-utils haproxy >/dev/null && rm -rf /var/lib/apt/lists/*
