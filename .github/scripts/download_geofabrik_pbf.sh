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

# Last resort: Geofabrik's latest alias, following all HTTP redirects.
if [ -z "$URL" ]; then
  URL="$BASE/$SLUG-latest.osm.pbf"
  echo "Index/date lookup unavailable; trying redirected latest extract: $URL"
  curl --location --fail --silent --show-error \
    --retry 8 --retry-all-errors --retry-delay 10 \
    --connect-timeout 30 --max-time 3600 \
    --speed-limit 1500000 --speed-time 90 \
    -o "$PART" "$URL"
else
  echo "Resolved Geofabrik extract: $URL"
  if [ ! -s "$PART" ]; then
    curl --location --fail --silent --show-error \
      --retry 8 --retry-all-errors --retry-delay 10 \
      --connect-timeout 30 --max-time 3600 \
      --speed-limit 1500000 --speed-time 90 \
    -o "$PART" "$URL"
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
