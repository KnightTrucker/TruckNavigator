#!/usr/bin/env bash
# Download and validate a Geofabrik Europe country extract before exposing it
# to a builder. Usage: download_geofabrik_pbf.sh <country-slug> <output-file>
set -euo pipefail

SLUG="${1:?country slug required}"
OUT="${2:?output path required}"
BASE="https://download.geofabrik.de/europe"
INDEX="${OUT}.index.html"
PART="${OUT%.osm.pbf}.part.osm.pbf"
URL=""

mkdir -p "$(dirname "$OUT")"
rm -f "$PART" "$INDEX"

if curl --location --fail --silent --show-error \
  --retry 4 --retry-all-errors --retry-delay 5 \
  --connect-timeout 30 --max-time 180 \
  -o "$INDEX" "$BASE/$SLUG.html"; then
  URL="$(python3 - "$INDEX" "$SLUG" "$BASE" <<'PY'
import re,sys
from pathlib import Path
index,slug,base=sys.argv[1:]
html=Path(index).read_text(encoding="utf-8",errors="ignore")
names=set(re.findall(r'href=["\']([^"\']*'+re.escape(slug)+r'-[0-9]{6,8}\.osm\.pbf)["\']',html))
if names:
    name=sorted(names,key=lambda x: re.search(r'([0-9]{6,8})\.osm\.pbf',x).group(1))[-1]
    if name.startswith(("http://","https://")):
        print(name)
    else:
        print(base+"/"+name.rsplit("/",1)[-1])
PY
)" || URL=""
fi

# If the index is unavailable or changed format, try recent dated extracts.
if [ -z "$URL" ]; then
  for DAYS_AGO in $(seq 0 21); do
    DATE="$(date -u -d "${DAYS_AGO} days ago" +%y%m%d)"
    CANDIDATE="$BASE/$SLUG-$DATE.osm.pbf"
    if curl --location --fail --silent --show-error \
      --retry 1 --retry-all-errors --retry-delay 2 \
      --connect-timeout 20 --max-time 120 \
      -o "$PART" "$CANDIDATE"; then
      URL="$CANDIDATE"
      break
    fi
    rm -f "$PART"
  done
fi

# Last resort: try Geofabrik's latest alias first. If the main host is
# unreachable, use the independent Geofabrik mirror and then the OSM France
# daily country mirror (with freshness + checksum validation).
DOWNLOAD_FAILED=0
if [ -z "$URL" ]; then
  URL="$BASE/$SLUG-latest.osm.pbf"
  echo "Index/date lookup unavailable; trying redirected latest extract: $URL"
  if ! curl --location --fail --silent --show-error \
    --retry 8 --retry-all-errors --retry-delay 10 \
    --connect-timeout 30 --max-time 3600 \
    --speed-limit 1500000 --speed-time 90 \
    -o "$PART" "$URL"; then
    DOWNLOAD_FAILED=1
  fi
elif [ ! -s "$PART" ]; then
  echo "Resolved Geofabrik extract: $URL"
  if ! curl --location --fail --silent --show-error \
    --retry 8 --retry-all-errors --retry-delay 10 \
    --connect-timeout 30 --max-time 3600 \
    --speed-limit 1500000 --speed-time 90 \
    -o "$PART" "$URL"; then
    DOWNLOAD_FAILED=1
  fi
fi

if [ "$DOWNLOAD_FAILED" -eq 1 ] || [ ! -s "$PART" ]; then
  if [[ "${ALLOW_OSMFR_FALLBACK:-0}" != "1" ]]; then
    echo "Geofabrik download failed; alternate mirrors are disabled for this workflow." >&2
    exit 1
  fi
  rm -f "$PART"
  echo "Geofabrik primary download failed for $SLUG; trying independent Geofabrik mirror."
  ALT_URL="https://download-ext2.geofabrik.de/europe/$SLUG-latest.osm.pbf"
  if ! curl --location --fail --silent --show-error \
    --retry 3 --retry-all-errors --retry-delay 8 \
    --connect-timeout 20 --max-time 3600 \
    --speed-limit 1500000 --speed-time 90 \
    -o "$PART" "$ALT_URL"; then
    rm -f "$PART"
    echo "Independent Geofabrik mirror unavailable; trying OpenStreetMap France mirror."
    MIRROR_INDEX="https://download.openstreetmap.fr/extracts/europe/"
    MIRROR_URL="$(python3 - "$MIRROR_INDEX" "$SLUG" <<'PY'
import re,sys
from datetime import datetime,timezone
from urllib.request import urlopen
index,slug=sys.argv[1:]
try:
    html=urlopen(index,timeout=30).read().decode('utf-8','replace')
except Exception as e:
    raise SystemExit(f'cannot read OSM France mirror index: {e}')
name=f'{slug}-latest.osm.pbf'
# Do not assume Apache's directory listing uses table rows: some mirrors
# render entries in <pre> blocks. Match the exact href, then its adjacent date.
link=re.search(r"<a\b[^>]*href=['\"]"+re.escape(name)+r"['\"][^>]*>.*?</a>",html,re.I|re.S)
if not link:
    raise SystemExit(f'{name} not listed on OSM France mirror')
tail=html[link.end():link.end()+500]
m=re.search(r"[0-9]{2}-[A-Za-z]{3}-[0-9]{4} [0-9]{2}:[0-9]{2}",tail)
if not m:
    raise SystemExit('mirror listing has no usable modification date')
stamp=datetime.strptime(m.group(0),'%d-%b-%Y %H:%M').replace(tzinfo=timezone.utc)
age=(datetime.now(timezone.utc)-stamp).total_seconds()
if age < -86400 or age > 30*86400:
    raise SystemExit(f'mirror extract too old or future-dated: {stamp.isoformat()}')
print(f'https://download.openstreetmap.fr/extracts/europe/{name}')
print(stamp.isoformat(),file=sys.stderr)
PY
)" || MIRROR_URL=""
    if [ -z "$MIRROR_URL" ]; then
      echo "No sufficiently recent OSM France mirror extract found for $SLUG." >&2
      exit 1
    fi
    echo "Using OSM France mirror: $MIRROR_URL"
    curl --location --fail --silent --show-error \
      --retry 5 --retry-all-errors --retry-delay 10 \
      --connect-timeout 30 --max-time 3600 \
      --speed-limit 1000000 --speed-time 120 \
      -o "$PART" "$MIRROR_URL"
    MD5_FILE="${PART}.md5"
    # OSM France publishes the checksum beside the stable country filename,
    # not beside the -latest alias (e.g. france.osm.pbf.md5).
    MD5_URL="https://download.openstreetmap.fr/extracts/europe/${SLUG}.osm.pbf.md5"
    curl --location --fail --silent --show-error \
      --retry 3 --retry-all-errors --retry-delay 5 \
      --connect-timeout 20 --max-time 120 \
      -o "$MD5_FILE" "$MD5_URL"
    EXPECTED_MD5="$(awk 'NR==1 {print $1}' "$MD5_FILE")"
    [[ "$EXPECTED_MD5" =~ ^[[:xdigit:]]{32}$ ]] || {
      echo "Invalid or missing MD5 from OSM France mirror." >&2
      exit 1
    }
    echo "$EXPECTED_MD5  $PART" | md5sum --check --status -
    rm -f "$MD5_FILE"
  else
    echo "Using independent Geofabrik mirror: $ALT_URL"
  fi
fi

test -s "$PART" || { echo "Downloaded PBF is empty: $URL" >&2; exit 1; }
SIZE="$(stat -c '%s' "$PART")"
if [ "$SIZE" -lt 1000000 ]; then
  echo "Downloaded file is suspiciously small ($SIZE bytes): $URL" >&2
  head -c 300 "$PART" >&2 || true
  exit 1
fi

# osmium parses the PBF header/blocks; reject HTML/error bodies before builders.
osmium fileinfo --extended "$PART" >/dev/null
mv -f "$PART" "$OUT"
rm -f "$INDEX"
echo "Validated PBF: $OUT ($SIZE bytes)"
