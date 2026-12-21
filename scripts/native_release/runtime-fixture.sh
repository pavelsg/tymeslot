#!/usr/bin/env bash
# Start the archived executable under the fixture's dedicated Unix identity.
# Neither this script nor the extra socket inspection package ships in the release.
set -euo pipefail

release=$1
phase=$2
install -d -m 700 -o app -g app "$TYMESLOT_DATA_DIR" "$TYMESLOT_DATA_DIR/uploads" \
  "$RELEASE_TMP" /run/tymeslot/provision
update-ca-certificates >/dev/null
cd "$TYMESLOT_DATA_DIR"

# setpriv keeps the release process in the foreground and forwards SIGTERM
# directly, as it would under a systemd Type=simple service.
as_app=(setpriv --reuid app --regid app --init-groups)
for tool in elixir erl mix node npm git cc make; do
  if command -v "$tool" >/dev/null; then
    echo 'Unexpected development tool in native release fixture.' >&2
    exit 1
  fi
done
# Expand the identity and permission checks in the unprivileged shell.
# shellcheck disable=SC2016
"${as_app[@]}" sh -ec 'test "$(id -u)" -ne 0 && test ! -w "$1" && test ! -w "$1/bin/tymeslot"' sh "$release"

if [[ $phase == fresh ]]; then
  [[ $("${as_app[@]}" "$release/bin/tymeslot" version) == "tymeslot $RPC_NATIVE_VERSION" ]]
  # Ecto treats an unreadable baseline as an empty migration set. Report
  # staging permissions explicitly before evaluating the earlier schema.
  # shellcheck disable=SC2016
  if ! "${as_app[@]}" bash -ec '
    shopt -s nullglob
    files=(/rpc-baseline/*.exs)
    test "${#files[@]}" -gt 0
    for file in "${files[@]}"; do test -r "$file"; done
  '; then
    echo 'Native baseline migrations are unreadable.' >&2
    exit 1
  fi
  # Migrate an independent database first with only the exact migration set
  # shipped by the selected earlier upstream revision, then upgrade it.
  DATABASE_URL="$RPC_UPGRADE_DATABASE_URL" "${as_app[@]}" "$release/bin/tymeslot" eval '
    {:ok, _, _} = Ecto.Migrator.with_repo(Tymeslot.Repo, fn repo ->
      Ecto.Migrator.run(repo, "/rpc-baseline", :up, all: true)
      %{rows: [[true, true]]} = repo.query!("""
      SELECT to_regclass('\''user_sending_identities'\'') IS NOT NULL,
             to_regclass('\''provisioning_account_claims'\'') IS NULL
      """)
      repo.query!("""
      INSERT INTO users (email, inserted_at, updated_at)
      VALUES ('\''upgrade-sentinel@example.net'\'', now(), now())
      """)
    end)
  ' >/run/tymeslot/baseline.log 2>&1 || { echo 'Baseline migrations or fixture data failed.' >&2; exit 1; }
  DATABASE_URL="$RPC_UPGRADE_DATABASE_URL" "${as_app[@]}" "$release/bin/tymeslot" eval 'Tymeslot.Release.migrate()' \
    >/run/tymeslot/upgrade.log 2>&1 || { echo 'Upgrade from the earlier upstream schema failed.' >&2; exit 1; }
  DATABASE_URL="$RPC_UPGRADE_DATABASE_URL" "${as_app[@]}" "$release/bin/tymeslot" eval '
    {:ok, _, _} = Ecto.Migrator.with_repo(Tymeslot.Repo, fn repo ->
      %{rows: [[true, true, true, true]]} = repo.query!("""
      SELECT to_regclass('\''user_sending_identities'\'') IS NOT NULL,
             to_regclass('\''provisioning_account_claims'\'') IS NOT NULL,
             to_regclass('\''unique_managed_calendar_key_per_user'\'') IS NOT NULL,
             EXISTS(SELECT 1 FROM users WHERE email = '\''upgrade-sentinel@example.net'\'')
      """)
    end)
  ' >>/run/tymeslot/upgrade.log 2>&1 || { echo 'Upgraded schema or fixture data could not be verified.' >&2; exit 1; }
  "${as_app[@]}" "$release/bin/tymeslot" eval 'Tymeslot.Release.migrate()' \
    >/run/tymeslot/migrate.log 2>&1 || { echo 'Fresh native migrations failed.' >&2; exit 1; }
fi

exec "${as_app[@]}" "$release/bin/tymeslot" start
