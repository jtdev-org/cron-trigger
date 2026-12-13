#!/usr/bin/env bash
# Container entrypoint: set timezone, gather private keys, then start cron
# (or, if arguments are given, run cron-trigger.sh once with them).
set -euo pipefail

APP_DIR=/app
KEY_DIR="${CT_KEY_DIR:-/run/keys}"

# ---- timezone ----
if [[ -n "${TZ:-}" ]]; then
  if [[ -e "/usr/share/zoneinfo/$TZ" ]]; then
    ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
    echo "$TZ" > /etc/timezone
  else
    echo "docker-entrypoint: unknown TZ '$TZ'" >&2
    exit 1
  fi
fi

# ---- keys: compose secrets first, then the bind mount (which wins) ----
install -d -m 700 "$KEY_DIR"
count=0
for src in /run/secrets "$APP_DIR/app-keys"; do
  [[ -d "$src" ]] || continue
  for f in "$src"/*.pem; do
    [[ -f "$f" ]] || continue
    install -m 600 "$f" "$KEY_DIR/${f##*/}"
    count=$((count + 1))
  done
done
if (( count == 0 )); then
  echo "docker-entrypoint: no .pem keys found in /run/secrets or $APP_DIR/app-keys" >&2
  exit 1
fi

# ---- manual run: docker compose run --rm cron-trigger <slug> ----
if (( $# )); then
  exec "$APP_DIR/cron-trigger.sh" "$@"
fi

# ---- warn about slugs without a key ----
# crontab lines look like: <schedule> /app/cron-trigger.sh -r <slug> >>...
while read -r slug; do
  [[ -f "$KEY_DIR/$slug.pem" ]] || echo "docker-entrypoint: WARNING no key for '$slug' ($KEY_DIR/$slug.pem)" >&2
done < <(sed -n 's/.* -r \([A-Za-z0-9_-]*\) >>.*/\1/p' "$APP_DIR/crontab")

# ---- start cron ----
crontab "$APP_DIR/crontab"
echo "docker-entrypoint: installed schedule (TZ=${TZ:-UTC}):"
sed 's/^/  /' "$APP_DIR/crontab"
exec cron -f
