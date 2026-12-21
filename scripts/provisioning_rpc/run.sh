#!/usr/bin/env bash
# Build and test a production release on an isolated network with disposable data.
set -euo pipefail
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"
archive=
if [[ $# == 2 && $1 == --native && -f $2 ]]; then
  archive=$2
elif [[ $# != 0 ]]; then
  printf '%s\n' 'Usage: scripts/provisioning_rpc/run.sh [--native ARCHIVE]' >&2
  exit 2
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/tymeslot-provisioning-rpc.XXXXXXXX")
run_id=${stage##*.}
network="tymeslot-rpc-$run_id"
app="$network-app"
db="$network-db"
fixture="$network-fixture"
uploads="$network-uploads"
image=${RPC_TEST_IMAGE:-tymeslot-provisioning-rpc:local}

cleanup() {
  docker rm -fv "$app" "$db" "$fixture" >/dev/null 2>&1 || true
  docker volume rm "$uploads" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -n $archive ]]; then
  archive_metadata=$(python3 scripts/native_release/archive.py verify "$archive")
  printf '%s\n' "$archive_metadata"
  native_version=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["release_version"])' <<< "$archive_metadata")
  if [[ $(python3 -c 'import json, sys; print(json.load(sys.stdin)["package_prefix"])' <<< "$archive_metadata") == dayrill ]]; then
    export RPC_BROWSER_BRAND=Dayrill
  fi
  native_image=${RPC_NATIVE_TEST_IMAGE:-tymeslot-native-release-test:ubuntu-26.04}
  if [[ -z ${RPC_NATIVE_TEST_IMAGE:-} ]]; then
    docker build -f scripts/native_release/Dockerfile.runtime -t "$native_image" scripts/native_release
  fi
  mkdir "$stage/baseline" "$stage/first" "$stage/replacement"
  baseline=a908171766b340604a750bb05633deb22a3e3b58
  # The app user reads the baseline inside the container. GNU tar otherwise
  # applies this harness's private umask to the mounted migration directory.
  git archive "$baseline" priv/repo/migrations |
    tar -xf - -C "$stage/baseline" --same-permissions
  for release in first replacement; do
    # Do not let the private staging umask make extracted files unreadable to
    # the fixture's application user. The parent stays private on the host.
    chmod 755 "$stage/$release"
    tar -xzf "$archive" -C "$stage/$release" --same-permissions
  done
elif [[ -z ${RPC_TEST_IMAGE:-} ]]; then
  docker build --target release-slim -f Dockerfile.docker -t "$image" .
fi

mkdir "$stage/ca"
cat > "$stage/ca/extensions.cnf" <<'EOF'
[leaf]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:smtp.example.com,DNS:dav.example.com
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=Tymeslot disposable test CA' \
  -keyout "$stage/ca/ca.key" -out "$stage/ca/ca.crt" >"$stage/openssl.log" 2>&1
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=dav.example.com' \
  -keyout "$stage/ca/server.key" -out "$stage/ca/server.csr" >>"$stage/openssl.log" 2>&1
openssl x509 -req -in "$stage/ca/server.csr" -CA "$stage/ca/ca.crt" -CAkey "$stage/ca/ca.key" \
  -CAcreateserial -days 2 -extfile "$stage/ca/extensions.cnf" -extensions leaf \
  -out "$stage/ca/server.crt" >>"$stage/openssl.log" 2>&1

# Keep the fixture resolver on the disposable running node only. The numeric
# address still goes through native peer verification against the declared host.
cat > "$stage/destination.exs" <<'EOF'
defmodule TymeslotRpcFixtureDestination do
  @moduledoc false
  def resolve("smtp.example.com" = host, 587 = port) do
    case :inet.getaddr(String.to_charlist(host), :inet) do
      {:ok, address} -> {:ok, %{address: address, port: port}}
      {:error, _reason} -> {:error, :dns_failed}
    end
  end

  def resolve(host, port), do: Tymeslot.EmailSending.Destination.resolve(host, port)
end
EOF
chmod 644 "$stage/destination.exs" "$stage/ca/ca.crt"

# Use one loopback port both outside and inside the image. LiveView's origin
# checks and generated links then use the same address the browser opened.
port=$(python3 - <<'PY'
import socket
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
)
password=$(openssl rand -hex 24)
# Docker does not publish ports on internal networks. A private bridge with
# masquerading disabled still permits the explicitly published loopback port.
docker network create -o com.docker.network.bridge.enable_ip_masquerade=false "$network" >/dev/null
docker volume create "$uploads" >/dev/null
docker run -d --name "$db" --network "$network" --network-alias database \
  -e POSTGRES_USER=tymeslot -e POSTGRES_DB=tymeslot -e "POSTGRES_PASSWORD=$password" \
  postgres:17-alpine >/dev/null
docker run -d --name "$fixture" --network "$network" \
  --network-alias smtp.example.com --network-alias dav.example.com \
  --mount "type=bind,src=$stage/ca,dst=/certificates,readonly" \
  --mount "type=bind,src=$root/scripts/provisioning_rpc/providers.py,dst=/providers.py,readonly" \
  python:3.13-slim python /providers.py /certificates >/dev/null

# Docker option values contain comma-separated mount and tmpfs options.
# shellcheck disable=SC2054
app_args=(--name "$app" --network "$network" --publish "127.0.0.1:$port:$port"
  --mount "type=bind,src=$stage/ca/ca.crt,dst=/usr/local/share/ca-certificates/rpc-fixture.crt,readonly" \
  --mount "type=bind,src=$stage/destination.exs,dst=/rpc-fixture-destination.exs,readonly" \
  --tmpfs '/run/tymeslot:rw,noexec,nosuid,nodev,size=16m' \
  -e "DATABASE_URL=ecto://tymeslot:$password@database:5432/tymeslot" -e DATABASE_SSL=false \
  -e "SECRET_KEY_BASE=$(openssl rand -hex 48)" -e "DATA_ENCRYPTION_KEY=$(openssl rand -base64 48)" \
  -e 'ERL_FLAGS=+S 4:4' \
  -e PHX_HOST=localhost -e "PORT=$port" -e URL_SCHEME=http \
  -e EMAIL_ADAPTER=test -e CUSTOM_SENDER_ENABLED=true -e ALLOW_PRIVATE_IPS_FOR_CALENDAR=true)

start_native() {
  local release=$1 phase=$2
  export RPC_APP_WORKDIR=/var/lib/tymeslot RPC_APP_DATA_DIR=/var/lib/tymeslot
  export RPC_APP_CLI="/opt/tymeslot/$release/bin/tymeslot"
  docker run -d "${app_args[@]}" \
    --mount "source=$uploads,target=$RPC_APP_DATA_DIR" \
    --mount "type=bind,src=$stage/$release,dst=/opt/tymeslot/$release,readonly" \
    --mount "type=bind,src=$stage/baseline/priv/repo/migrations,dst=/rpc-baseline,readonly" \
    --mount "type=bind,src=$root/scripts/native_release/runtime-fixture.sh,dst=/rpc-native-runtime,readonly" \
    -e "TYMESLOT_DATA_DIR=$RPC_APP_DATA_DIR" -e "HOME=$RPC_APP_DATA_DIR" -e RELEASE_TMP=/run/tymeslot/release \
    -e TYMESLOT_DIST_PORT=49042 -e PHX_SERVER=true -e LISTEN_IP=0.0.0.0 \
    -e ERL_CRASH_DUMP=/run/tymeslot/erl_crash.dump \
    -e EMAIL_FROM_ADDRESS=no-reply@example.net -e 'EMAIL_FROM_NAME=Tymeslot qualification' \
    -e "RPC_NATIVE_VERSION=$native_version" \
    -e "RPC_UPGRADE_DATABASE_URL=ecto://tymeslot:$password@database:5432/tymeslot_upgrade" \
    "$native_image" bash /rpc-native-runtime "/opt/tymeslot/$release" "$phase" >/dev/null
}

if [[ -n $archive ]]; then
  for ((i = 0; i < 60; i++)); do
    if docker exec "$db" pg_isready -q -h 127.0.0.1 -U tymeslot -d tymeslot; then break; fi
    sleep 1
  done
  docker exec "$db" createdb -U tymeslot tymeslot_upgrade
  start_native first fresh
else
  docker run -d "${app_args[@]}" --mount "source=$uploads,target=/app/data" \
    -e "RELEASE_COOKIE=$(openssl rand -hex 32)" \
    "$image" sh -ec 'update-ca-certificates && install -d -m 700 -o app -g app /run/tymeslot/provision && exec /app/start-docker.sh' \
    >/dev/null
fi

export RPC_APP=$app RPC_DB=$db RPC_FIXTURE=$fixture RPC_STAGE=$stage
export RPC_BASE_URL="http://localhost:$port"
wait_ready() {
  for ((i = 0; i < 120; i++)); do
    if curl --noproxy '*' --fail --silent --max-time 2 "$RPC_BASE_URL/healthcheck" > "$stage/health.json"; then
      return 0
    fi
    if [[ $(docker inspect --format '{{.State.Running}}' "$app") != true ]]; then
      break
    fi
    sleep 1
  done
  if [[ -n $archive ]]; then
    # The fixture emits only fixed stage names on errors before the release
    # starts. Never dump unfiltered application logs.
    docker logs "$app" 2>&1 | grep -Ex 'Baseline migrations or fixture data failed\.|Upgrade from the earlier upstream schema failed\.|Upgraded schema or fixture data could not be verified\.|Fresh native migrations failed\.|Native baseline migrations are unreadable\.|Unexpected development tool in native release fixture\.' >&2 || true
  fi
  echo 'Disposable Tymeslot release failed its readiness check.' >&2
  return 1
}

native_runtime_checks() {
  python3 - "$stage/health.json" <<'PYTHON'
import json
from pathlib import Path
import sys

health = json.loads(Path(sys.argv[1]).read_text())
if health.get('checks') != {'database': 'ok', 'oban': 'ok'} or health.get('status') != 'ok':
    sys.exit('Native release did not report healthy database and background jobs.')
PYTHON
  docker exec "$app" ss -H -ltn | awk -v http="$port" '
    $4 ~ /:4369$/ {
      if ($4 == "127.0.0.1:4369") epmd=1
      else if ($4 != "[::1]:4369") invalid=1
    }
    $4 ~ /:49042$/ { if ($4 == "127.0.0.1:49042") distribution=1; else invalid=1 }
    $4 == "0.0.0.0:" http { http_listener=1 }
    END { exit !(epmd && distribution && http_listener && !invalid) }
  ' || { echo 'Native release listeners did not match their configuration.' >&2; return 1; }
  docker exec --user app --workdir "$RPC_APP_WORKDIR" "$app" "$RPC_APP_CLI" rpc '
    true = node() == :"tymeslot@127.0.0.1"
    {:ok, %DateTime{hour: 14}} = DateTime.shift_zone(~U[2026-01-15 12:00:00Z], "Europe/Tallinn")
    true = Tymeslot.Media.Uploads.root() == Path.join(System.fetch_env!("TYMESLOT_DATA_DIR"), "uploads")
  ' > "$stage/native-rpc.log" 2>&1 || { echo 'Native RPC or timezone initialization failed.' >&2; return 1; }
}

wait_ready
if [[ -n $archive ]]; then
  native_runtime_checks
  echo 'passed upstream_schema_upgrade'
  echo 'passed native_start_and_listeners'
fi

# No jobs drain while the scenario measures changes. Cron activity in the
# disposable database is treated separately from provisioning-specific jobs.
if ! docker exec --user app --workdir "${RPC_APP_WORKDIR:-/app}" "$app" "${RPC_APP_CLI:-bin/tymeslot}" rpc '
  Code.compile_file("/rpc-fixture-destination.exs")
  Application.put_env(:tymeslot, :custom_sender_destination_module, TymeslotRpcFixtureDestination)
  Application.put_env(:tymeslot, :custom_sender_cacertfile, "/usr/local/share/ca-certificates/rpc-fixture.crt")
  # Booking popups prefetch availability at connected mount. Let the browser
  # wait on that mount before the next RPC takes its provider baseline.
  Application.put_env(:tymeslot, :async_availability_fetch, false)
  Oban.pause_all_queues()
' >"$stage/bootstrap.stdout" 2>"$stage/bootstrap.stderr"; then
  echo 'Disposable Tymeslot release failed to install test fixtures.' >&2
  exit 1
fi

PYTHONDONTWRITEBYTECODE=1 python3 scripts/provisioning_rpc/scenario.py

if [[ -n $archive ]]; then
  # Run each independently extracted release as a new process using the same
  # data volume/database, so a restart cannot rely on its predecessor's memory.
  cookie_digest=$(docker exec --user app "$app" sh -ec '
    test "$(stat -c %a "$TYMESLOT_DATA_DIR/.erlang.cookie")" = 600
    sha256sum "$TYMESLOT_DATA_DIR/.erlang.cookie"
  ')
  for release in first replacement first; do
    docker stop --time 30 "$app" >/dev/null
    [[ $(docker inspect --format '{{.State.ExitCode}}' "$app") == 0 ]] || {
      echo 'Native release did not exit gracefully on SIGTERM.' >&2
      exit 1
    }
    docker logs "$app" > "$stage/stopped.log" 2>&1
    grep -Fq 'SIGTERM received' "$stage/stopped.log" || {
      echo 'No native SIGTERM shutdown marker was recorded.' >&2
      exit 1
    }
    PYTHONDONTWRITEBYTECODE=1 python3 scripts/provisioning_rpc/scenario.py --verify-stopped-logs
    docker rm "$app" >/dev/null
    start_native "$release" restart
    wait_ready
    native_runtime_checks
    [[ $(docker exec --user app "$app" sha256sum "$RPC_APP_DATA_DIR/.erlang.cookie") == "$cookie_digest" ]] || {
      echo 'Native release changed its on-disk distribution cookie.' >&2
      exit 1
    }
    PYTHONDONTWRITEBYTECODE=1 python3 scripts/provisioning_rpc/scenario.py --verify-persistence
  done
  echo 'passed native_shutdown_restart_replacement_rollback'
fi
