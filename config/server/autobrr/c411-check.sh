#!/bin/sh
# autobrr external filter for C411 (exit 0 = grab, anything else = skip).
#   c411-check.sh <torrent name> <size in bytes>
#
# 1. Disk budget: everything in qBittorrent's autobrr category plus this torrent
#    must stay under C411_BUDGET_BYTES. qbit_manage frees it (share limit
#    group "autobrr": 72 h seeded and a day without upload).
# 2. Age: published less than C411_MAX_AGE_SECONDS ago. C411's feed also brings
#    back releases months old, whose race is long over (13 of the first 20
#    grabs, Dec 2026).
# 3. Category: movies or TV only.
# 4. Swarm (ratio): the release (looked up through Prowlarr) must already draw
#    leechers, at least C411_LEECHERS_PER_SEEDER of them for each seeder, so
#    there is upload to win. C411's "leechers" count the seeders too (peers =
#    2 x seeders + leechers in its torznab feed, measured in Dec 2026), so the
#    real leechers are leechers - seeders.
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
# 10 real leechers lets ~7 releases a day through (Dec 2026 decisions), what
# the budget holds for the 72-96 h each one stays
MIN_LEECHERS="${C411_MIN_LEECHERS:-10}"
LEECHERS_PER_SEEDER="${C411_LEECHERS_PER_SEEDER:-2}"
# The fresh grabs reached autobrr 0-2 h after their publication
MAX_AGE="${C411_MAX_AGE_SECONDS:-7200}"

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
    | if . == null then "" else
        "\(.seeders // 0) \(.leechers // 0) \([.categories[]?.id] | min // 0) \(now - (.publishDate | sub("\\.[0-9]+"; "") | fromdateiso8601) | floor)"
      end')
if [ -z "$SWARM" ]; then
  log "not found on C411 through Prowlarr"
  exit 1
fi
# shellcheck disable=SC2086 # split "seeders leechers category age" on purpose
set -- $SWARM
SEEDERS=$1
LEECHERS=$(($2 - $1))
[ "$LEECHERS" -ge 0 ] || LEECHERS=0
CATEGORY_ID=$3
AGE=$4
if [ "$AGE" -gt "$MAX_AGE" ]; then
  log "too old (published $((AGE / 3600)) h ago)"
  exit 1
fi
# Newznab ranges: 2000-2999 movies, 5000-5999 TV (keeps out books, audio, XXX)
if ! { [ "$CATEGORY_ID" -ge 2000 ] && [ "$CATEGORY_ID" -lt 3000 ]; } &&
  ! { [ "$CATEGORY_ID" -ge 5000 ] && [ "$CATEGORY_ID" -lt 6000 ]; }; then
  log "category $CATEGORY_ID is neither movies nor TV"
  exit 1
fi
if [ "$LEECHERS" -lt "$MIN_LEECHERS" ] || [ $((SEEDERS * LEECHERS_PER_SEEDER)) -gt "$LEECHERS" ]; then
  log "swarm not worth it ($SEEDERS seeders, $LEECHERS leechers)"
  exit 1
fi

log "grab ($SEEDERS seeders, $LEECHERS leechers, $SIZE bytes, $USED bytes used)"
exit 0
