#!/usr/bin/env bash
# Builds places.db for a Geofabrik region, optionally with the departures
# per hour of stops from a GTFS feed.
#
#   scripts/build-data.sh <geofabrik-path> <out-dir> [<gtfs-url> <gtfs-attribution>]
#   scripts/build-data.sh europe/germany/bremen out
#   scripts/build-data.sh europe/germany/bremen out \
#     https://download.gtfs.de/germany/free/latest.zip "DELFI e.V. via gtfs.de, CC BY 4.0"
#
# Requires go and osmium-tool. Intermediate files are removed on exit;
# <out-dir> gets places.db and data-version (the extract date). With
# OSM_CACHE set to a directory, the extract is kept there and reused instead
# of downloaded again (CI caches it for a week).
set -euo pipefail

if [[ $# -ne 2 && $# -ne 4 ]]; then
  echo "usage: $0 <geofabrik-path> <out-dir> [<gtfs-url> <gtfs-attribution>]" >&2
  exit 2
fi
region_path=$1
out_dir=$2
gtfs_url=${3:-}
gtfs_attribution=${4:-}

if [[ ! $region_path =~ ^[a-z0-9-]+(/[a-z0-9-]+)*$ ]]; then
  echo "invalid Geofabrik path: $region_path" >&2
  exit 2
fi
region=${region_path##*/}

repo=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out_dir"
work=$(mktemp -d "${out_dir%/}/.build.XXXXXX")
trap 'rm -rf "$work"' EXIT

echo "==> building opl"
(cd "$repo" && CGO_ENABLED=0 go build -o "$work/opl" ./cmd/opl)

download() {
  # --retry-all-errors: plain --retry gives up on refused connections.
  # Some feed hosts ask clients to identify themselves.
  curl --fail --location --retry 5 --retry-delay 30 --retry-all-errors --silent --show-error \
    --user-agent "open-property-location data build (+https://github.com/ls-itsolutions/open-property-location)" \
    -o "$1" "$2"
}

pbf=$work/region.osm.pbf
if [[ -n ${OSM_CACHE:-} ]]; then
  mkdir -p "$OSM_CACHE"
  pbf=$OSM_CACHE/${region_path//\//_}.osm.pbf
fi
if [[ -s $pbf ]]; then
  echo "==> using cached $pbf"
else
  echo "==> downloading $region_path"
  # Into a temporary file, so an aborted download is not cached.
  download "$work/download.osm.pbf" "https://download.geofabrik.de/${region_path}-latest.osm.pbf"
  mv "$work/download.osm.pbf" "$pbf"
fi

timestamp=$(osmium fileinfo -g header.option.osmosis_replication_timestamp "$pbf")
data_version=${timestamp%%T*}
if [[ ! $data_version =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  echo "could not read the extract date (got '$timestamp')" >&2
  exit 1
fi

echo "==> filtering tags"
"$work/opl" filter-expressions > "$work/filters.txt"
osmium tags-filter --expressions="$work/filters.txt" \
  -o "$work/filtered.osm.pbf" "$pbf"

echo "==> extracting public transport routes"
# Only the relations themselves: the importer needs the ids of their
# members, not the members.
"$work/opl" filter-expressions --routes > "$work/route-filters.txt"
osmium tags-filter --omit-referenced --expressions="$work/route-filters.txt" \
  -o "$work/routes.osm.gz" "$pbf"
rm -f "$work/region.osm.pbf"

echo "==> exporting geometries"
# Points and areas only: closed ways would otherwise also be exported as
# lines. The importer expects one feature per line without the RS prefix.
osmium export --geometry-types=point,polygon --attributes=type,id \
  -f geojsonseq -x print_record_separator=false \
  -o "$work/places.geojsonseq" "$work/filtered.osm.pbf"

gtfs_args=()
if [[ -n $gtfs_url ]]; then
  echo "==> downloading timetables"
  download "$work/gtfs.zip" "$gtfs_url"
  gtfs_args=(--gtfs "$work/gtfs.zip" --gtfs-attribution "$gtfs_attribution")
fi

echo "==> importing"
"$work/opl" import --in "$work/places.geojsonseq" --routes "$work/routes.osm.gz" ${gtfs_args[@]+"${gtfs_args[@]}"} \
  --out "$out_dir/places.db" --region "$region" --data-version "$data_version"

echo "$data_version" > "$out_dir/data-version"
echo "==> done: $out_dir/places.db ($data_version)"
