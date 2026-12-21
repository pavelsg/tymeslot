#!/usr/bin/env bash
# Publish the assets already qualified by the current Actions run.
set -euo pipefail

if [[ $# -ne 3 || ${GITHUB_REPOSITORY:-} != pavelsg/tymeslot ||
    ${GITHUB_EVENT_NAME:-} != push || ${GITHUB_REF_TYPE:-} != tag ||
    ${GITHUB_REF_NAME:-} != "$2" || ${GITHUB_REF:-} != "refs/tags/$2" ]]; then
  echo 'Native publication requires a tag push in pavelsg/tymeslot.' >&2
  exit 2
fi
asset_dir=$1
source_dir=$PWD
version=$2
prefix=$3
if [[ ${PUBLISH_APPROVAL:-} != "immutable:$prefix" ]]; then
  echo 'The protected native-release environment must confirm immutability and the approved distribution name.' >&2
  exit 1
fi
python3 scripts/native_release/archive.py bundle "$asset_dir" "$version" "$prefix" --check
revision=$(git rev-parse HEAD)
[[ $revision == "$GITHUB_SHA" && $revision == "$(git rev-parse "refs/tags/$version^{commit}")" ]]

# Resolve maintenance branches using the upstream version series.
base_version=${version%-fork.*}
series=${base_version%.*}
if ! git merge-base --is-ancestor "$revision" refs/remotes/origin/main &&
    ! git merge-base --is-ancestor "$revision" "refs/remotes/origin/release/$series"; then
  echo 'The selected revision is outside the fork release branches.' >&2
  exit 1
fi
assert_remote_tag() {
  local tag_refs
  tag_refs=$(git -C "$source_dir" ls-remote --exit-code origin "refs/tags/$version" "refs/tags/$version^{}")
  # For annotated tags, the ^{} row is the peeled commit and follows the ref.
  [[ $(awk 'END {print $1}' <<< "$tag_refs") == "$revision" ]]
}
assert_remote_tag
archives=("${prefix}_${version}_linux_amd64.tar.gz" "${prefix}_${version}_linux_arm64.tar.gz")
notes="Corresponding source for these binaries: https://github.com/${GITHUB_REPOSITORY}/tree/${revision}"
release_name="$prefix $version"
if [[ $prefix == dayrill ]]; then
  release_name="Dayrill $version"
  notes="Dayrill is a fork of Tymeslot for self-hosted scheduling. Install the Linux archive for your architecture after verifying SHA256SUMS.

$notes"
fi
(
  cd "$asset_dir"
  if gh release view "$version" --repo "$GITHUB_REPOSITORY" --json isDraft >/dev/null 2>&1; then
    echo 'A release or draft already uses this tag.' >&2
    exit 1
  fi
  set -- --repo "$GITHUB_REPOSITORY" --verify-tag --draft --title "$release_name" --generate-notes --notes "$notes"
  if [[ $version == *-fork.* ]]; then
    set -- "$@" --prerelease
  fi
  draft_url=$(gh release create "$version" "${archives[@]}" SHA256SUMS "$@")
  # The CLI returns the draft's HTML URL with its opaque tag or concrete ID.
  # Fetch the recorded draft with the release list and match that exact URL.
  release_id=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" |
    jq -ser --arg url "$draft_url" --arg version "$version" '
      [ .[][] | select(.html_url == $url and .tag_name == $version and .draft == true) | .id ] |
      if length == 1 then .[0] else error("expected one matching draft") end')
  [[ $release_id =~ ^[0-9]+$ ]]
  release_api="repos/$GITHUB_REPOSITORY/releases/$release_id"
  expected=$(sha256sum "${archives[@]}" SHA256SUMS | LC_ALL=C sort)
  uploaded=$(gh api "$release_api/assets" |
    jq -er 'if all(.[]; .state == "uploaded") then .[] | (.digest | sub("^sha256:"; "")) + "  " + .name
            else error("draft contains incomplete assets") end' | LC_ALL=C sort)
  if [[ $uploaded != "$expected" ]]; then
    echo 'The draft assets differ from the qualified release bundle.' >&2
    exit 1
  fi
  assert_remote_tag
  # GitHub enforces immutability at publication. The release environment's
  # approval checks repository settings before this job can write a release.
  gh api --method PATCH "$release_api" -F draft=false --jq '.immutable' | grep -Fxq true
)
