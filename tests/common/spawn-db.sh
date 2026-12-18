#!/usr/bin/env bash
set -euo pipefail

COMPOSE_FILE="$(dirname "$0")/docker-compose.test.yml"

# Detect compose command:
# 1. podman-compose (standalone binary)
# 2. podman compose (built-in subcommand, rootless-friendly)
# 3. docker compose (standard)
# 4. error if none found
if command -v podman-compose >/dev/null 2>&1; then
  COMPOSE_CMD="podman-compose"
elif podman compose version >/dev/null 2>&1; then
  COMPOSE_CMD="podman compose"
elif command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD="docker compose"
else
  echo "[setup] ERROR: neither podman-compose, podman compose, nor docker compose found" >&2
  exit 1
fi

echo "[setup] Using compose command: $COMPOSE_CMD"

wait_for_port() {
  local host="$1" port="$2" timeout="${3:-30}"
  local deadline=$(( $(date +%s) + timeout ))
  until nc -z "$host" "$port" 2>/dev/null; do
    [[ $(date +%s) -ge $deadline ]] && echo "Timeout waiting for $host:$port" >&2 && exit 1
    sleep 0.5
  done
}

# Check if test services are already running
check_services_running() {
  nc -z 127.0.0.1 5433 2>/dev/null && nc -z 127.0.0.1 10000 2>/dev/null
}

# Wait for postgres to accept queries - simple TCP check (containers already healthy)
wait_for_postgres_ready() {
  local timeout="${1:-30}"
  local deadline=$(( $(date +%s) + timeout ))
  echo "[setup] Waiting for postgres on port 5433..."
  wait_for_port 127.0.0.1 5433
  # Additional small wait for query readiness
  sleep 2
  echo "[setup] Postgres is ready."
}

# Create the blob container Azurite serves.
#
# `AzureBlobBackend::initialize` VERIFIES the container exists and fails
# with a 404 if it does not — it deliberately does not create one, since
# auto-creating would turn a typo'd container name into a silently
# working empty container. So the harness provisions it, exactly as an
# operator would in production.
#
# Signed by hand rather than shelling out to the Azure CLI: `az` would
# mean pulling a ~700 MB image into every CI run to issue one PUT. This
# needs only curl and openssl, both already required.
#
# Two things make this fiddly enough to be worth commenting:
#   * The key is base64 and HMAC needs raw bytes, so it is decoded and
#     re-encoded as hex for `-macopt hexkey:`.
#   * The canonicalized resource repeats the account name —
#     `/{account}/{account}/{container}` — because the emulator puts the
#     account in the URL path where real Azure puts it in the host. This
#     is the classic Azurite signing trap; getting it wrong yields 403,
#     not a hint.
#
# Idempotent by result: a second run gets 409 ContainerAlreadyExists,
# which is success for our purposes.
create_azurite_container() {
  local acc=devstoreaccount1
  local cont=oxicloud-test
  # Azurite's fixed development key — hardcoded in the image, published
  # by Microsoft, and valid against nothing but a local emulator.
  local key='Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw=='
  local ver=2021-08-06
  local date_hdr hexkey sts sig code
  date_hdr=$(LC_ALL=C TZ=GMT date '+%a, %d %b %Y %H:%M:%S GMT')
  hexkey=$(printf '%s' "$key" | base64 -d | od -An -tx1 | tr -d ' \n')
  # Twelve leading empty lines are the unused standard headers
  # (Content-*, Date, If-*, Range) the SharedKey scheme requires in
  # fixed positions.
  sts="PUT\n\n\n\n\n\n\n\n\n\n\n\nx-ms-date:${date_hdr}\nx-ms-version:${ver}\n/${acc}/${acc}/${cont}\nrestype:container"
  sig=$(printf '%b' "$sts" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:${hexkey}" -binary | base64)
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT \
    -H "x-ms-date: ${date_hdr}" \
    -H "x-ms-version: ${ver}" \
    -H "Authorization: SharedKey ${acc}:${sig}" \
    "http://127.0.0.1:10000/${acc}/${cont}?restype=container" 2>/dev/null)
  case "$code" in
    201) echo "[setup] Azurite container '${cont}' created." ;;
    409) echo "[setup] Azurite container '${cont}' already exists." ;;
    *)   echo "[setup] WARNING: could not create Azurite container '${cont}' (HTTP ${code}) — Azure-backed tests will fail." >&2 ;;
  esac
}

# If services already running, just verify they're ready
if check_services_running; then
  echo "[setup] Test services already running on ports 5433 (postgres) and 10000 (azurite)"
  wait_for_postgres_ready
  echo "[setup] Azurite listening; provisioning container..."
  create_azurite_container
  exit 0
fi

echo "[setup] Starting test postgres + azurite..."
$COMPOSE_CMD -f "$COMPOSE_FILE" down -v 2>/dev/null || true
$COMPOSE_CMD -f "$COMPOSE_FILE" up -d
echo "[setup] Waiting for postgres on port 5433..."
wait_for_port 127.0.0.1 5433
echo "[setup] Waiting for postgres to accept queries..."
wait_for_postgres_ready
echo "[setup] Postgres is ready."

echo "[setup] Waiting for azurite on port 10000..."
aurite_deadline=$(( $(date +%s) + 30 ))
until nc -z 127.0.0.1 10000 2>/dev/null; do
  if [[ $(date +%s) -ge $aurite_deadline ]]; then
    echo "[setup] WARNING: azurite did not come up — Azure-backed tests will fail." >&2
    break
  fi
  sleep 0.5
done
if nc -z 127.0.0.1 10000 2>/dev/null; then
  echo "[setup] Azurite listening; provisioning container..."
  create_azurite_container
fi
