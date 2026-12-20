#!/usr/bin/env bash
# Build and test a production release on an isolated network with disposable data.
set -euo pipefail
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"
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

if [[ -z ${RPC_TEST_IMAGE:-} ]]; then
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

docker run -d --name "$app" --network "$network" --publish "127.0.0.1:$port:$port" \
  --mount "source=$uploads,target=/app/data" \
  --mount "type=bind,src=$stage/ca/ca.crt,dst=/usr/local/share/ca-certificates/rpc-fixture.crt,readonly" \
  --mount "type=bind,src=$stage/destination.exs,dst=/rpc-fixture-destination.exs,readonly" \
  --tmpfs /run/tymeslot:rw,noexec,nosuid,nodev,size=16m \
  -e "DATABASE_URL=ecto://tymeslot:$password@database:5432/tymeslot" -e DATABASE_SSL=false \
  -e "SECRET_KEY_BASE=$(openssl rand -hex 48)" -e "DATA_ENCRYPTION_KEY=$(openssl rand -base64 48)" \
  -e "RELEASE_COOKIE=$(openssl rand -hex 32)" -e 'ERL_FLAGS=+S 4:4' \
  -e PHX_HOST=localhost -e "PORT=$port" -e URL_SCHEME=http \
  -e EMAIL_ADAPTER=test -e CUSTOM_SENDER_ENABLED=true -e ALLOW_PRIVATE_IPS_FOR_CALENDAR=true \
  "$image" sh -ec 'update-ca-certificates && install -d -m 700 -o app -g app /run/tymeslot/provision && exec /app/start-docker.sh' \
  >/dev/null

export RPC_APP=$app RPC_DB=$db RPC_FIXTURE=$fixture RPC_STAGE=$stage
export RPC_BASE_URL="http://localhost:$port"
for ((i = 0; i < 120; i++)); do
  if curl --noproxy '*' --fail --silent --max-time 2 "$RPC_BASE_URL/healthcheck" >/dev/null; then
    break
  fi
  if [[ $(docker inspect --format '{{.State.Running}}' "$app") != true ]]; then
    break
  fi
  sleep 1
done
if ! curl --noproxy '*' --fail --silent --max-time 2 "$RPC_BASE_URL/healthcheck" >/dev/null; then
  echo 'Disposable Tymeslot release failed its readiness check.' >&2
  exit 1
fi

# No jobs drain while the scenario measures changes. Cron activity in the
# disposable database is treated separately from provisioning-specific jobs.
if ! docker exec --user app "$app" bin/tymeslot rpc '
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
