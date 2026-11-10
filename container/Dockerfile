# Slim x86-64 Linux environment for the QNX SDP host tools that have no macOS build
# (Software Center, mkifs, mkqnx6fs, mkqnximage, qcc). Built with --platform linux/amd64.
# Nothing from the SDP is copied into the image: the SDP and its license live in a Docker volume
# mounted as the home directory.
FROM ubuntu:24.04

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash bc ca-certificates coreutils cpio file findutils gawk grep gzip make openssh-client \
      python3 rsync sed tar unzip xxd xz-utils \
    && rm -rf /var/lib/apt/lists/*

# Files written to mounted Mac directories belong to the Mac user. Ubuntu's own "ubuntu" user has
# UID 1000, so it is removed first for a Mac user with that UID.
ARG HOST_UID=501
ARG HOST_GID=20
RUN (! id -u ubuntu >/dev/null 2>&1 || userdel --remove ubuntu) \
    && (getent group "${HOST_GID}" >/dev/null || groupadd --gid "${HOST_GID}" hostgroup) \
    && useradd --uid "${HOST_UID}" --gid "${HOST_GID}" --no-log-init --create-home qnxdev

USER qnxdev
WORKDIR /home/qnxdev
CMD ["/bin/bash"]
