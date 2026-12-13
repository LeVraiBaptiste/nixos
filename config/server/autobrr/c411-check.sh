#!/bin/sh
# autobrr external filter for C411 (exit 0 = grab, anything else = skip).
#   c411-check.sh <torrent name> <size in bytes>
#
# 1. Disk budget: everything in qBittorrent's autobrr category plus this torrent
#    must stay under C411_BUDGET_BYTES. qbit_manage frees it (share limit
#    group "autobrr": 72 h seeded and a day without upload).
# 2. Category: movies or TV only.
# 3. Swarm: C411 points need 41-200 seeders and upload needs leechers, so the
#    release (looked up through Prowlarr) must already draw leechers without
#    being flooded with seeders.
#
# Credentials come from /config/c411-check.env (server only, not in the repo):
#   QBIT_URL QBIT_USER QBIT_PASS PROWLARR_URL PROWLARR_KEY C411_INDEXER_ID
set -eu

NAME="$1"
SIZE="$2"
# shellcheck source=/dev/null
. /config/c411-check.env

BUDGET="${C411_BUDGET_BYTES:-100000000000}"
CATEGORY="${C411_CATEGORY:-autobrr}"
MIN_LEECHERS="${C411_MIN_LEECHERS:-20}"
MAX_SEEDERS="${C411_MAX_SEEDERS:-150}"

# Every decision also goes to a file in /config, to measure which rule keeps
# candidates out (autobrr doesn't keep rejected releases)
LOG_FILE="${C411_LOG_FILE:-/config/logs/c411-check.log}"
log() {
  echo "c411-check: $NAME: $*" >&2
  { mkdir -p "$(dirname "$LOG_FILE")" && echo "$(date -Is) $NAME: $*" >>"$LOG_FILE"; } 2>/dev/null || true
}

# --- Disk budget ----------------------------------------------------------
JAR=$(mktemp)
trap 'rm -f "$JAR"' EXIT
curl -sf -c "$JAR" --data-urlencode "username=$QBIT_USER" --data-urlencode "password=$QBIT_PASS" \
  "$QBIT_URL/api/v2/auth/login" >/dev/null
USED=$(curl -sf -b "$JAR" "$QBIT_URL/api/v2/torrents/info?category=$CATEGORY" | jq '[.[].size] | add // 0')
if [ $((USED + SIZE)) -gt "$BUDGET" ]; then
  log "over budget ($USED + $SIZE > $BUDGET bytes)"
  exit 1
fi

# --- Swarm ------------------------------------------------------------------
# Prowlarr's search API returns seeders and leechers per release
Q=$(jq -rn --arg v "$NAME" '$v|@uri')
SWARM=$(curl -sf -m 60 -H "X-Api-Key: $PROWLARR_KEY" \
  "$PROWLARR_URL/api/v1/search?query=$Q&indexerIds=$C411_INDEXER_ID&type=search&limit=50" |
  jq -r --arg n "$NAME" '[.[] | select(.title == $n)][0]
    | if . == null then "" else "\(.seeders // 0) \(.leechers // 0) \([.categories[]?.id] | min // 0)" end')
if [ -z "$SWARM" ]; then
  log "not found on C411 through Prowlarr"
  exit 1
fi
# shellcheck disable=SC2086 # split "seeders leechers category" on purpose
set -- $SWARM
SEEDERS=$1
LEECHERS=$2
CATEGORY_ID=$3
# Newznab ranges: 2000-2999 movies, 5000-5999 TV (keeps out books, audio, XXX)
if ! { [ "$CATEGORY_ID" -ge 2000 ] && [ "$CATEGORY_ID" -lt 3000 ]; } &&
  ! { [ "$CATEGORY_ID" -ge 5000 ] && [ "$CATEGORY_ID" -lt 6000 ]; }; then
  log "category $CATEGORY_ID is neither movies nor TV"
  exit 1
fi
if [ "$LEECHERS" -lt "$MIN_LEECHERS" ] || [ "$SEEDERS" -gt "$MAX_SEEDERS" ]; then
  log "swarm not worth it ($SEEDERS seeders, $LEECHERS leechers)"
  exit 1
fi

log "grab ($SEEDERS seeders, $LEECHERS leechers, $USED bytes used)"
exit 0
