#!/usr/bin/env bash
# Send a repository_dispatch to a GitHub repo, authenticating as a GitHub App.
# Settings for each <slug> come from cron-trigger.conf (same directory);
# the private key is app-keys/<slug>.pem. Use -s under cron for silent operation.
# With -c|--crontab, print a crontab (one line per conf entry) instead.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/${BASH_SOURCE[0]##*/}"
CONF="$SCRIPT_DIR/cron-trigger.conf"
KEY_DIR="${CT_KEY_DIR:-$SCRIPT_DIR/app-keys}"
DEFAULT_EVENT_TYPE="cron-trigger"

usage() {
  cat >&2 <<EOF
Usage: ${0##*/} [-r|--random] [-s|--silent] <slug>
       ${0##*/} -c|--crontab

  -r, --random   sleep a random 0-30 minutes first (use from cron)
  -s, --silent   no output on success (use from cron)
  -c, --crontab  validate the config and print a crontab, one line per slug
  -h, --help     show this help

Config: $CONF
  one line per slug:  slug:schedule:app_id:installation_id:owner/repo[:event_type]
  schedule: cron expression (5 fields) or @daily, @hourly, ...
Key:    $KEY_DIR/<slug>.pem
EOF
}

die() { echo "${0##*/}: $*" >&2; exit 1; }

# Status output to stdout; suppressed by -s|--silent.
info() { if (( ! silent )); then echo "$*"; fi; }

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Accept a 5-field cron expression or an @macro.
valid_schedule() {
  local s="$1" f
  local -a fields
  case "$s" in
    @reboot|@yearly|@annually|@monthly|@weekly|@daily|@midnight|@hourly) return 0 ;;
  esac
  read -ra fields <<< "$s"
  (( ${#fields[@]} == 5 )) || return 1
  for f in "${fields[@]}"; do
    [[ "$f" =~ ^[0-9A-Za-z*/,?-]+$ ]] || return 1
  done
}

# Validate the raw fields of one conf line and set SLUG, SCHEDULE, APP_ID,
# INSTALLATION_ID, REPO, EVENT_TYPE.  Dies with a message on any problem.
parse_line() {
  SLUG="$(trim "${1:-}")"
  SCHEDULE="$(trim "${2:-}")"
  APP_ID="$(trim "${3:-}")"
  INSTALLATION_ID="$(trim "${4:-}")"
  REPO="$(trim "${5:-}")"
  EVENT_TYPE="$(trim "${6:-}")"
  [[ -z "$(trim "${7:-}")" ]] || die "config line for '$SLUG' has too many fields"
  [[ "$SLUG" =~ ^[A-Za-z0-9_-]+$ ]] || die "invalid slug '$SLUG' (use letters, digits, _ and -)"
  valid_schedule "$SCHEDULE" || die "'$SLUG': invalid schedule '$SCHEDULE'"
  [[ "$APP_ID" =~ ^[0-9]+$ ]]          || die "'$SLUG': app_id must be a number"
  [[ "$INSTALLATION_ID" =~ ^[0-9]+$ ]] || die "'$SLUG': installation_id must be a number"
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "'$SLUG': repo must look like owner/name"
  EVENT_TYPE="${EVENT_TYPE:-$DEFAULT_EVENT_TYPE}"
}

# Print a crontab line for every entry in the conf.  Job output goes to the
# container's stdout/stderr (PID 1) so it shows up in `docker logs`.
print_crontab() {
  local s sched app inst repo ev extra seen=" "
  while IFS=: read -r s sched app inst repo ev extra || [[ -n "${s:-}" ]]; do
    s="$(trim "${s:-}")"
    [[ -z "$s" || "$s" == \#* ]] && continue
    parse_line "$s" "$sched" "$app" "$inst" "$repo" "$ev" "${extra:-}"
    [[ "$seen" != *" $SLUG "* ]] || die "duplicate slug '$SLUG' in $CONF"
    seen="$seen$SLUG "
    printf '%s %s -r %s >>/proc/1/fd/1 2>>/proc/1/fd/2\n' "$SCHEDULE" "$SCRIPT_PATH" "$SLUG"
  done < "$CONF"
  [[ "$seen" != " " ]] || die "no entries found in $CONF"
}

# ---- arguments ----
random=0
silent=0
crontab_mode=0
slug=""
while (( $# )); do
  case "$1" in
    -r|--random)  random=1 ;;
    -s|--silent)  silent=1 ;;
    -c|--crontab) crontab_mode=1 ;;
    -h|--help)    usage; exit 0 ;;
    --)           shift; break ;;
    -*)           echo "unknown option: $1" >&2; usage; exit 2 ;;
    *)            [[ -z "$slug" ]] || { echo "only one slug allowed" >&2; usage; exit 2; }
                  slug="$1" ;;
  esac
  shift
done
if (( $# )); then
  [[ -z "$slug" && $# -eq 1 ]] || { echo "only one slug allowed" >&2; usage; exit 2; }
  slug="$1"
fi

# ---- crontab mode ----
if (( crontab_mode )); then
  [[ -z "$slug" ]] || { echo "--crontab takes no slug" >&2; usage; exit 2; }
  [[ -r "$CONF" ]] || die "cannot read config $CONF"
  print_crontab
  exit 0
fi

[[ -n "$slug" ]] || { echo "missing slug" >&2; usage; exit 2; }
[[ "$slug" =~ ^[A-Za-z0-9_-]+$ ]] || die "invalid slug '$slug' (use letters, digits, _ and -)"

# ---- dependencies ----
for cmd in openssl curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

# ---- load config ----
[[ -r "$CONF" ]] || die "cannot read config $CONF"

found=0
while IFS=: read -r s sched app inst repo ev extra || [[ -n "${s:-}" ]]; do
  s="$(trim "${s:-}")"
  [[ -z "$s" || "$s" == \#* ]] && continue
  [[ "$s" == "$slug" ]] || continue
  found=1
  parse_line "$s" "$sched" "$app" "$inst" "$repo" "$ev" "${extra:-}"
  break
done < "$CONF"

(( found )) || die "slug '$slug' not found in $CONF"

KEY="$KEY_DIR/$slug.pem"
[[ -r "$KEY" ]] || die "cannot read key file $KEY"

# Random delay of 0-30 minutes so we don't hit GitHub at the same moment every day.
# Done after validation so config problems fail immediately.
info "[$slug] app $APP_ID, installation $INSTALLATION_ID -> $REPO (event: $EVENT_TYPE)"
if (( random )); then
  delay=$((RANDOM % 1800))
  info "[$slug] sleeping ${delay}s (~$((delay / 60))m) before triggering"
  sleep "$delay"
fi

b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

now=$(date +%s)
header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64)
payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now-60)) $((now+540)) "$APP_ID" | b64)
sig=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -sign "$KEY" | b64)
jwt="$header.$payload.$sig"

info "[$slug] requesting installation token"
token=$(curl -fsS -X POST \
  -H "Authorization: Bearer $jwt" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/app/installations/$INSTALLATION_ID/access_tokens" \
  | jq -r .token)
[[ -n "$token" && "$token" != "null" ]] || die "'$slug': no installation token returned"

info "[$slug] sending repository_dispatch '$EVENT_TYPE' to $REPO"
curl -fsS -X POST \
  -H "Authorization: Bearer $token" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/$REPO/dispatches" \
  -d "$(jq -nc --arg e "$EVENT_TYPE" '{event_type:$e}')"
info "[$slug] done"
