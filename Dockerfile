# Pinned to the current stable codename (Debian 13). Bump deliberately when moving to forky.
FROM debian:trixie-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends cron curl jq openssl ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY cron-trigger.sh docker-entrypoint.sh cron-trigger.conf ./

# Build the crontab from the conf; a bad conf fails the build.
RUN chmod 755 cron-trigger.sh docker-entrypoint.sh \
 && mkdir -p app-keys \
 && ./cron-trigger.sh --crontab > /app/crontab

ENV CT_KEY_DIR=/run/keys
HEALTHCHECK CMD test -s /var/run/crond.pid || exit 1
ENTRYPOINT ["/app/docker-entrypoint.sh"]
