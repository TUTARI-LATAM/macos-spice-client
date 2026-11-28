#!/usr/bin/env bash
#
# Verifies that Casks/macos-spice-client.rb distributes this repository's own DMG:
#   - the Ruby syntax parses;
#   - homepage is exactly https://github.com/<owner>/<repo>;
#   - url is exactly https://github.com/<owner>/<repo>/releases/download/#{version}/
#     MacOS-Spice-Client-#{version}.dmg;
#   - the fork-release-status marker line is present so the release workflow can update it.
#
# Usage: scripts/check-cask.sh [owner/repo]
#        (default: $GITHUB_REPOSITORY; run from any directory)
#
# Exit status: 0 when the cask is valid for the repository, 1 otherwise (message on stderr).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASK="$ROOT/Casks/macos-spice-client.rb"
REPO="${1:-${GITHUB_REPOSITORY:-}}"

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

[[ -f "$CASK" ]] || die "cask not found at $CASK"
[[ -n "$REPO" ]] || die "repository not given (pass owner/repo or set GITHUB_REPOSITORY)"
command -v ruby >/dev/null 2>&1 || die "ruby not found"
ruby -c "$CASK" >/dev/null 2>&1 || die "cask Ruby syntax is invalid ($CASK)"

url="$(sed -n 's/^  url "\(.*\)"$/\1/p' "$CASK")"
homepage="$(sed -n 's/^  homepage "\(.*\)"$/\1/p' "$CASK")"
[[ -n "$url" ]] || die "could not read the cask url"
[[ -n "$homepage" ]] || die "could not read the cask homepage"

expected_homepage="https://github.com/$REPO"
expected_url="https://github.com/$REPO/releases/download/#{version}/MacOS-Spice-Client-#{version}.dmg"

[[ "$homepage" == "$expected_homepage" ]] ||
    die "cask homepage '$homepage' must be '$expected_homepage'"
[[ "$url" == "$expected_url" ]] ||
    die "cask url '$url' must be '$expected_url'"
grep -q '^# fork-release-status:' "$CASK" ||
    die "cask is missing the '# fork-release-status:' marker line"

printf 'cask ok: %s\n' "$REPO"
