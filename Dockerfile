# Wisecow: cowsay + fortune served over a netcat loop
FROM debian:bookworm-slim

# netcat-openbsd: wisecow.sh needs `nc -N` (not in traditional/busybox nc)
# tini: proper PID 1 so SIGTERM stops the bash loop immediately
RUN apt-get update \
 && apt-get install -y --no-install-recommends fortune-mod fortunes-min cowsay netcat-openbsd tini \
 && rm -rf /var/lib/apt/lists/*

# fortune and cowsay live in /usr/games on Debian
ENV PATH="/usr/games:${PATH}"

RUN groupadd -g 10001 wisecow \
 && useradd -u 10001 -g 10001 -M -s /usr/sbin/nologin wisecow \
 && mkdir -p /app/run && chown 10001:10001 /app/run

COPY --chmod=0755 wisecow.sh /usr/local/bin/wisecow.sh

# wisecow.sh creates its response fifo in the working directory
WORKDIR /app/run
USER 10001:10001
EXPOSE 4499

ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["/usr/local/bin/wisecow.sh"]
