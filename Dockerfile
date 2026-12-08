# syntax=docker/dockerfile:1
FROM ubuntu:22.04

LABEL org.opencontainers.image.source="https://github.com/SubhranilRaha/wisecow" \
      org.opencontainers.image.description="Wisecow: fortune | cowsay served over HTTP on port 4499" \
      org.opencontainers.image.licenses="Apache-2.0"

# fortune and cowsay live in /usr/games on Ubuntu
ENV DEBIAN_FRONTEND=noninteractive \
    PATH="/usr/games:${PATH}"

# One layer: update + install + cleanup, so the apt lists never persist in the image
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      fortune-mod cowsay netcat-openbsd tini \
 && rm -rf /var/lib/apt/lists/*

# Non-root user with a fixed numeric UID/GID; it owns /app because the script runs mkfifo there
RUN groupadd --gid 10001 wisecow \
 && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin wisecow \
 && install -d -o 10001 -g 10001 /app

 RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      fortune-mod fortunes-min cowsay netcat-openbsd tini \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --chown=10001:10001 --chmod=0755 wisecow.sh /app/wisecow.sh
COPY --chown=10001:10001 LICENSE /app/LICENSE

USER 10001:10001

EXPOSE 4499

# tini = PID 1: forwards SIGTERM to the whole process group (-g) and reaps zombie children
ENTRYPOINT ["/usr/bin/tini", "-g", "-e", "143", "--", "/app/wisecow.sh"]