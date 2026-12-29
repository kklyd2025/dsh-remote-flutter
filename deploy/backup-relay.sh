#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
compose_file="$script_dir/docker-compose.production.yml"
timestamp=$(date -u +%Y%m%dT%H%M%SZ)
destination=${1:-"$script_dir/backups/relay-state-$timestamp.json"}
container_id=$(docker compose -f "$compose_file" ps -q relay)

if [ -z "$container_id" ]; then
  echo "Relay container not found. Start the production Compose stack first." >&2
  exit 1
fi
if [ -e "$destination" ]; then
  echo "Refusing to overwrite existing backup: $destination" >&2
  exit 1
fi

mkdir -p "$(dirname -- "$destination")"
temporary="$destination.tmp.$$"
trap 'rm -f -- "$temporary"' EXIT HUP INT TERM
docker cp "$container_id:/app/data/relay-state.json" "$temporary"
node -e 'const fs=require("fs");const p=process.argv[1];const v=JSON.parse(fs.readFileSync(p,"utf8"));if(v.version!==2||v.algorithm!=="aes-256-gcm")throw new Error("expected encrypted relay state v2")' "$temporary"
chmod 600 "$temporary"
mv "$temporary" "$destination"
trap - EXIT HUP INT TERM
echo "$destination"
