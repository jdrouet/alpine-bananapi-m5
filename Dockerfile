FROM --platform=linux/amd64 debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    bc \
    bison \
    build-essential \
    ca-certificates \
    dosfstools \
    fdisk \
    flex \
    gcc-aarch64-linux-gnu \
    git \
    libgnutls28-dev \
    libssl-dev \
    mtools \
    python3 \
    python3-pyelftools \
    swig \
    util-linux \
    wget \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY build.sh /build/build.sh
RUN chmod +x /build/build.sh

ENTRYPOINT ["/build/build.sh"]
