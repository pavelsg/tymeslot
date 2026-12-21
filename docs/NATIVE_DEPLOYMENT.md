# Native Linux releases for this fork

This distribution targets Ubuntu Server 26.04 LTS on Linux amd64 and arm64. The native archive includes ERTS, Elixir, runtime dependencies and digested browser assets. The host supplies PostgreSQL, HTTPS termination and systemd. The existing [Docker deployment](../README-Docker.md) is supported independently.

## Release assets and verification

A stable public tag has the form `vMAJOR.MINOR.PATCH`, with no leading zeroes, and matches the application version in `mix.exs`. Each immutable GitHub Release contains two archives and one `SHA256SUMS` manifest. The examples below use `tymeslot` as a provisional prefix and `v1.2.3` as an example tag.

```text
tymeslot_v1.2.3_linux_amd64.tar.gz
tymeslot_v1.2.3_linux_arm64.tar.gz
SHA256SUMS
```

Internal tags use `vMAJOR.MINOR.PATCH-fork.N`, where `N` starts at 1 for each upstream base version and increases for successive internal builds. For example, `v1.63.0-fork.1` packages application version `1.63.0` and reports `1.63.0-fork.1` from `bin/tymeslot version`. Its archive name includes the full tag. Fork tags and CI results are visible on GitHub. CI qualifies both architectures for an internal tag and leaves the binaries on the runners. To deploy internally, build the same tag on each target architecture and transfer the archive and its `.sha256` sidecar through a private channel.

Pin a reviewed fork tag. For a public build, resolve its GitHub Release once and fetch the matching architecture asset and `SHA256SUMS` from that release over HTTPS. The manifest uses standard `sha256sum` records in amd64, arm64 order. Verify the digest and exact filename before inspecting or extracting the selected archive. To verify both downloads locally, run `sha256sum --strict --check SHA256SUMS` in their directory. An installer downloading one archive should require exactly one record for its basename and check that record.

The archive root contains `bin/`, `releases/`, `lib/`, one `erts-*` directory and the `LICENSE`, `COPYRIGHT` and `TRADEMARK.md` notices. Entrypoints include `bin/tymeslot` and `erts-*/bin/{erl,erlexec,beam.smp,epmd}`. Keep the executable mode bits and the full release tree. Archives use ordinary ustar directories and regular files with normalized ownership and times. The archive has no `releases/COOKIE`. The launcher obtains the per-installation cookie at runtime.

The qualification job prints each archive’s compressed byte size, expanded **tar** byte size including framing and padding, member count, and required executables.

| Qualification build | Compressed bytes | Expanded tar bytes | Members |
| --- | ---: | ---: | ---: |
| `v1.63.0` arm64 on Ubuntu 26.04 | 416,071,315 | 538,634,240 | 9,527 |

This arm64 build is a local qualification artifact. Record the amd64 and arm64 measurements from CI before setting production extraction limits. The producer’s current caps are 512 MiB compressed, 768 MiB expanded and 16,000 members. These are policy ceilings, not measured sizes. The hosting installer should enforce limits before extracting into a new temporary directory and reject duplicate names, links, special files, and paths outside the archive root. The postfix installer’s smaller single-executable limits do not apply here.

## Host prerequisites and layout

Install `ca-certificates`, `ffmpeg`, `libncurses6`, `libsctp1`, `libssl3t64` and `tzdata` on a standard Ubuntu 26.04 installation. Its base shell and core utilities, libc, and the transitive dependencies of these packages are also required. `ffmpeg` supports media processing. PostgreSQL client tools such as `psql` and `pg_dump` are useful for operators and backups. The service itself connects through bundled Postgrex. Runtime qualification does not install an Elixir SDK, Erlang SDK, Mix, Node.js, npm, Git, or a compiler.

Install each archive in a separate root-owned, read-only directory, such as `/opt/tymeslot/releases/v1.2.3`, and point `/opt/tymeslot/current` at the selected release. Make the `/opt/tymeslot` tree writable only by the installer. Run the application and its administrative commands as the dedicated non-root `tymeslot` user.

| Path | Purpose |
|---|---|
| `/opt/tymeslot/current` | Operator-managed symlink to a verified release tree. |
| `/var/lib/tymeslot` | `TYMESLOT_DATA_DIR`. Holds `uploads/`, the per-installation `.erlang.cookie`, and any persisted secrets read by Tymeslot. Back it up alongside PostgreSQL. |
| `/run/tymeslot` | `RELEASE_TMP`. Private runtime configuration, crash dump unless overridden, and a suitable location for a private provisioning subdirectory. Systemd recreates this directory. |
| `/etc/tymeslot/tymeslot.env` | Operator-managed systemd environment file. Protect it and keep its values stable across upgrades. |

Bundled `:tz` uses compiled timezone rules. There is no writable runtime timezone database to migrate. Update its dependency and data with the application when its bundled rules need maintenance.

### Environment and network

Supply the following values to the service, migration, and administrative shells consistently. The examples assume HAProxy runs on the same host.

```dotenv
PHX_SERVER=true
PHX_HOST=book.example.org
URL_SCHEME=https
LISTEN_IP=127.0.0.1
PORT=4000
DATABASE_URL=ecto://USER:PASSWORD@DBHOST:5432/DBNAME
DATABASE_SSL=true
SECRET_KEY_BASE=REPLACE_WITH_PERSISTENT_SESSION_SECRET
DATA_ENCRYPTION_KEY=REPLACE_WITH_PERSISTENT_ENCRYPTION_KEY
EMAIL_ADAPTER=smtp
EMAIL_FROM_ADDRESS=notifications@example.org
EMAIL_FROM_NAME=Scheduling
SMTP_HOST=mail.example.org
SMTP_PORT=587
TYMESLOT_DATA_DIR=/var/lib/tymeslot
RELEASE_TMP=/run/tymeslot
TYMESLOT_DIST_PORT=45100
```

- Persist `SECRET_KEY_BASE` and any existing data encryption keys. A dedicated `DATA_ENCRYPTION_KEY` is recommended for a new installation. Follow the [key rotation procedure](../README-Docker.md) before changing an existing key. Set database TLS and CA options for the actual PostgreSQL endpoint. Use [.env.example](../.env.example) for supported database, mail, calendar and proxy variables.
- Supply the instance sender address and display name. Configure the selected mail adapter and its credentials/TLS settings as documented in `.env.example`. The platform sender handles account mail even when project users have custom sending identities.
- `LISTEN_IP` and `PORT` select the bind address. `PHX_HOST`, `URL_SCHEME` and optional `URL_PORT` select public links. Forward the original host and HTTPS scheme and support the LiveView WebSocket upgrade. Match the application's trusted-proxy settings to the deployment.
- Erlang distribution binds IPv4 loopback. EPMD listens on IPv4 and IPv6 loopback on port `4369`; set `ERL_EPMD_PORT` on every release command if a separate loopback EPMD instance is needed. Arrange for any existing EPMD instance on the chosen port to bind only to loopback. The release cannot change an existing daemon's bindings.
- `TYMESLOT_DIST_PORT` reserves the long-running node's loopback distribution port. Separate `rpc` and `stop` connections use ephemeral local ports. A shell invoking these commands needs the same cookie and EPMD port. When constraining the service's bind ports, allow the HTTP listener, fixed distribution port and loopback EPMD if the service starts it. Run the administrative shell outside restrictions that prevent it from binding its ephemeral port. The release uses a fixed local node name, so verify no other Tymeslot instance uses the same EPMD port.
- Normal outbound dependencies are DNS, external PostgreSQL, and the mail, calendar, and other integration endpoints the deployment enables. Public traffic through HAProxy uses HTTP(S) and WebSocket; distribution and EPMD need no public ingress. No build tooling or release registry access is needed for the running service.

### Start, migrate, and operate

Create the persistent directory and the private runtime directory before running a first migration outside the service. Run these commands as `tymeslot`, with the same environment as the service. `eval` connects to the configured external PostgreSQL. `version` can run without production secrets.

```sh
/opt/tymeslot/current/bin/tymeslot version
/opt/tymeslot/current/bin/tymeslot eval 'Tymeslot.Release.migrate()'
/opt/tymeslot/current/bin/tymeslot start
curl --fail http://127.0.0.1:4000/healthcheck
/opt/tymeslot/current/bin/tymeslot rpc 'Tymeslot.Release.provision_users_file("/run/tymeslot/provision/project.json", check: true)'
/opt/tymeslot/current/bin/tymeslot stop
```

`start` runs in the foreground. With systemd, `systemctl stop tymeslot.service` sends SIGTERM. Run the RPC in a separate shell as the service identity and use the [project provisioning guide](PROJECT_PROVISIONING.md) to interpret its response. On a fresh database create and verify the dedicated administrator before provisioning ordinary accounts.

Minimal example unit. Adjust paths, the network policy and service resource limits in the deployment repository.

```ini
[Unit]
Description=Scheduling service derived from Tymeslot
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=tymeslot
Group=tymeslot
StateDirectory=tymeslot
StateDirectoryMode=0700
RuntimeDirectory=tymeslot
RuntimeDirectoryMode=0700
WorkingDirectory=/var/lib/tymeslot
EnvironmentFile=/etc/tymeslot/tymeslot.env
ExecStart=/opt/tymeslot/current/bin/tymeslot start
Restart=on-failure
TimeoutStopSec=45
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
UMask=0077

[Install]
WantedBy=multi-user.target
```

### Upgrade, rollback and security updates

1. Prepare and verify the next archive and install it beside the current release. Back up PostgreSQL and persistent data. Verify the migration plan and rollback compatibility.
2. Stop the service and run the new release’s `eval 'Tymeslot.Release.migrate()'` with the same persistent data path and secrets. Point `current` at the new release and start it. Check `/healthcheck` and the provisioning preview before using apply.
3. For rollback, stop the service and restore the previous `current` target only if that binary supports the current database schema. Otherwise restore a compatible database and matching persistent data from backup. The release workflow tests replacement and switching back between separate installed trees on the same schema. The initial workflow has no previously published native binary to use for cross-version rollback.

For a toolchain or library fix, start from the deployed fork tag on `release/vMAJOR.MINOR`. Apply only the maintenance changes and increment the `-fork.N` suffix for an internal build. For an approved public release, bump the patch version in `mix.exs` and choose an unused stable tag. Update `.tool-versions` for Elixir or OTP, `mix.lock` for BEAM dependencies, or the asset pins/lockfiles for affected frontend dependencies. Keep coordinated toolchain pins such as `Dockerfile.docker` and CI setup aligned when the patch applies to those builds too. The qualification workflow inspects and runs the new artifacts on both architectures. Check both the fork and upstream immediately before tagging, since these Git remotes share a tag namespace in a checkout. For example, `v1.63.0` is already an upstream tag. Fetch upstream branch updates with `git fetch --no-tags upstream main` when you only need the branch. Keep deployed tags and archives immutable.

The installer’s Ubuntu security updates cover host libraries, CA bundles and tools such as OpenSSL runtime libraries and `ffmpeg`. A release rebuild is needed for bundled ERTS, Elixir, BEAM libraries, NIFs and other native libraries shipped in `lib/`, timezone rules, and compiled frontend assets. Patch review should consider both sets.

## Maintainer build and publication

Use the pinned `.tool-versions` BEAM toolchain on Ubuntu 26.04 with the standard C build tools, development SSL and ncurses libraries, Git and Python 3. The workflow uses native GitHub runners for each architecture and `mix.lock` for dependencies. The Playwright gate also uses Node 22 and `assets/package-lock.json`. The packaging and qualification commands are separate so qualification can test the actual archive published by its build job.

```sh
version="v$(scripts/native_release/package.sh --version)"
scripts/native_release/package.sh "$version" dist
RPC_BROWSER=1 scripts/native_release/qualify.sh "dist/tymeslot_${version}_linux_arm64.tar.gz"
```

For amd64 substitute the `linux_amd64` archive built on the matching runner. The qualification uses containers for disposable Ubuntu, PostgreSQL and provider fixtures. It does not use this deployment host or production credentials.

For an internal build, check out the pinned tag and set `version` to that tag, including `-fork.N`, before running the build and qualification commands.

Before the first public fork tag, agree the distribution name and logo (or obtain written permission for retention of the upstream marks). Keep the internal executable `bin/tymeslot` for the established RPC contract. Set `NATIVE_RELEASE_APPROVED_PREFIX` to the approved distribution’s asset prefix. Enable [GitHub release immutability](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases), protect stable tags and the release source branches, and configure the `native-release` environment for selected `v*` tags with deployment review. Set the environment variable `NATIVE_RELEASE_PUBLISH_APPROVAL` there to `immutable:<approved-prefix>` once those settings and distribution branding have been reviewed. The workflow uses the environment review to verify those settings before publication. The release asset workflow token can write release contents. Repository administration stays with the owner. The publish job checks that GitHub reports the published release immutable.

Publish only a tag pointing into fork `main` or its protected `release/vMAJOR.MINOR` maintenance line. The publishing job verifies the tag resolves to the same qualified commit before creating a draft and before publication. The bundle preserves the original two compressed artifacts, with independently verified checksums. A failed interrupted publish can leave a draft. Inspect its source and checksums before removing the draft and rerunning the same workflow. Never overwrite a published version.

### Source availability and trademarks

The release includes the upstream AGPL and copyright notices. Release notes identify the exact fork source revision corresponding to the binaries. Make the complete corresponding source and build scripts available to recipients and provide the required source offer to remote users where applicable. Review the [license](../LICENSE) and [trademark policy](../TRADEMARK.md) before distributing a modified build. Public asset renaming alone does not rebrand the bundled application and logos. The provisional prefix describes qualification artifacts while distribution identity is under review.
