#!/usr/bin/env bash
# Build one Ubuntu 26.04 archive with the repository's pinned BEAM toolchain.
set -euo pipefail

usage() {
  printf 'Usage: %s vMAJOR.MINOR.PATCH[-fork.N] OUTPUT_DIRECTORY\n' "$0" >&2
  exit 2
}

repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
caller=$PWD
cd "$repo"

# Mix is the source of truth for the application version on both branches and tags.
app_version() {
  elixir -e 'Mix.start(); Mix.Project.in_project(:tymeslot, ".", fn _ -> IO.puts(Mix.Project.config()[:version]) end)'
}

if [[ $# -eq 1 && $1 == --version ]]; then
  app_version
  exit
fi
[[ $# -eq 2 && -n $2 ]] || usage
version=$1
number='(0|[1-9][0-9]{0,8})'
[[ $version =~ ^v${number}\.${number}\.${number}(-fork\.[1-9][0-9]{0,8})?$ ]] || usage
prefix=${NATIVE_RELEASE_PACKAGE_PREFIX:-tymeslot}
if [[ ! $prefix =~ ^[a-z][a-z0-9-]{0,47}$ ]]; then
  echo 'Invalid native distribution asset prefix.' >&2
  exit 2
fi

if [[ $(uname -s) != Linux ]] || ! grep -Fxq 'VERSION_ID="26.04"' /etc/os-release ||
    ! grep -Fxq 'ID=ubuntu' /etc/os-release; then
  echo 'Build native archives on Ubuntu 26.04 Linux.' >&2
  exit 1
fi
case $(uname -m) in
  x86_64) arch=amd64 ;;
  aarch64) arch=arm64 ;;
  *) echo 'Unsupported Linux architecture.' >&2; exit 1 ;;
esac

otp=$(awk '$1 == "erlang" {print $2}' .tool-versions)
elixir_pin=$(awk '$1 == "elixir" {print $2}' .tool-versions)
actual_otp=$(erl -noshell -eval '
  Root = code:root_dir(), Major = erlang:system_info(otp_release),
  {ok, Value} = file:read_file(filename:join([Root, "releases", Major, "OTP_VERSION"])),
  io:format("~s", [string:trim(Value)]), halt().')
actual_elixir=$(elixir -e 'IO.write("#{System.version()}-otp-#{System.build_info().otp_release}")')
if [[ $actual_otp != "$otp" || $actual_elixir != "$elixir_pin" ]]; then
  echo 'Install the Erlang and Elixir versions pinned in .tool-versions.' >&2
  exit 1
fi
if [[ v$(app_version) != "${version%-fork.*}" ]]; then
  echo 'Release tag base version must match the application version in mix.exs.' >&2
  exit 1
fi

out_dir=$2
[[ $out_dir == /* ]] || out_dir="$caller/$out_dir"
mkdir -p -- "$out_dir"
out_dir=$(cd -- "$out_dir" && pwd)
stage=$(mktemp -d -- "$out_dir/.package.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir -- "$stage/source"
# Copy just the tracked build inputs. The fresh tree cannot inherit local .env
# files, uploads, downloads, build output or private Mix release overrides.
git ls-files --cached -z -- mix.exs mix.lock config assets lib priv rel LICENSE COPYRIGHT TRADEMARK.md |
  tar --null -T - -cf - | tar -xf - -C "$stage/source"
if [[ $prefix == dayrill ]]; then
  python3 "$repo/scripts/native_release/branding.py" "$stage/source"
fi
cd "$stage/source"
export MIX_ENV=prod
mix deps.get --only prod --check-locked
mix compile
mix assets.setup
mix assets.deploy
# Give the native release its own identity without changing upstream's application version.
mix release tymeslot --version "${version#v}"

release=_build/prod/rel/tymeslot
# A distribution cookie belongs to the installation. env.sh handles both
# local-only commands and distribution without the Mix build-time cookie.
rm -- "$release/releases/COOKIE"
install -m 0644 LICENSE COPYRIGHT TRADEMARK.md "$release/"
[[ $("$release/bin/tymeslot" version) == "tymeslot ${version#v}" ]]

archive="${prefix}_${version}_linux_${arch}.tar.gz"
erts_dirs=("$release"/erts-*)
[[ ${#erts_dirs[@]} -eq 1 && -d ${erts_dirs[0]} ]]
erts_dirs[0]=${erts_dirs[0]##*/}
# Mix currently copies ordinary files. The archive validator rejects links,
# special files and unsafe paths. The normalized ustar header avoids PAX data.
tar -C "$release" --format=ustar --numeric-owner --owner=0 --group=0 --mtime=@0 \
  --sort=name -cf - bin releases lib "${erts_dirs[@]}" LICENSE COPYRIGHT TRADEMARK.md | gzip -n > "$stage/$archive"
(cd "$stage" && sha256sum "$archive" > "$archive.sha256")
python3 "$repo/scripts/native_release/archive.py" verify "$stage/$archive"
mv -- "$stage/$archive" "$stage/$archive.sha256" "$out_dir/"
printf '%s\n' "$out_dir/$archive"
