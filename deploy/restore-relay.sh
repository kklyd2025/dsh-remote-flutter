#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
compose_file="$script_dir/docker-compose.production.yml"
source_file=${1:-}
confirmation=${2:-}

if [ -z "$source_file" ] || [ "$confirmation" != "--confirm-restore" ]; then
  echo "Usage: $0 <relay-state-backup.json> --confirm-restore" >&2
  exit 2
fi
if [ ! -f "$source_file" ]; then
  echo "Backup not found: $source_file" >&2
  exit 1
fi
node -e 'const fs=require("fs");const p=process.argv[1];const v=JSON.parse(fs.readFileSync(p,"utf8"));if(v.version!==2||v.algorithm!=="aes-256-gcm")throw new Error("expected encrypted relay state v2")' "$source_file"

container_id=$(docker compose -f "$compose_file" ps -aq relay)
if [ -z "$container_id" ]; then
  echo "Relay container not found. Create the production Compose stack first." >&2
  exit 1
fi

timestamp=$(date -u +%Y%m%dT%H%M%SZ)
rollback_dir="$script_dir/backups"
rollback_file="$rollback_dir/pre-restore-$timestamp.json"
mkdir -p "$rollback_dir"

docker compose -f "$compose_file" stop relay
if docker cp "$container_id:/app/data/relay-state.json" "$rollback_file" 2>/dev/null; then
  chmod 600 "$rollback_file"
  echo "Rollback copy: $rollback_file"
fi
docker cp "$source_file" "$container_id:/app/data/relay-state.json"
docker compose -f "$compose_file" start relay
echo "Relay state restored from: $source_file"
