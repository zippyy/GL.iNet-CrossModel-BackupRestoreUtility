#!/bin/sh
# install.sh - install GL.iNet Cross-Model Backup & Restore on this router.
#
# The project publishes two packages per release: a signed .apk for firmware
# that uses apk-tools 3 (OpenWrt 24.10+, GL.iNet 4.8+) and an .ipk for firmware
# that uses opkg (GL.iNet 4.x). Their filenames embed the release version, so a
# hard-coded download link goes stale on every release. This script asks the
# release what it actually published, picks the one build that matches the
# package manager on this box, verifies the published SHA-256 and installs it.
#
#   sh install.sh                 install the latest release
#   sh install.sh --dry-run       resolve, download and verify, then stop
#   sh install.sh -v v2.0.0-17    install a specific release
#
# Requires root for the install step; --dry-run works as any user.
#
# Exit codes: 0 installed (or verified, for --dry-run), 1 usage/environment
# problem, 2 download or checksum failure.

set -eu

OWNER=zippyy
REPO=GL.iNet-CrossModel-BackupRestoreUtility
PKG=luci-app-glinet-crossmodel-backup
KEY_NAME=glinet-crossmodel.pub
API=https://api.github.com/repos/$OWNER/$REPO

DRY_RUN=0
VERSION=""
TMP=""

log()  { printf '%s\n' "$*"; }
die()  { m=$1; c=${2:-1}; printf 'error: %s\n' "$m" >&2; exit "$c"; }
cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }
trap cleanup EXIT INT TERM

usage() {
	sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit "${1:-0}"
}

while [ $# -gt 0 ]; do
	case "$1" in
		--dry-run|-n) DRY_RUN=1 ;;
		-v|--version) [ $# -ge 2 ] || die "-v needs a tag, e.g. v2.0.0-17"; VERSION=$2; shift ;;
		--version=*) VERSION=${1#--version=} ;;
		-h|--help) usage 0 ;;
		*) die "unknown argument: $1" ;;
	esac
	shift
done

# ---- transport -------------------------------------------------------------
# Routers may carry curl, wget or only the OpenWrt uclient-fetch.
have() { command -v "$1" >/dev/null 2>&1; }

fetch() { # url dest ("-" = stdout)
	if have curl; then
		if [ "$2" = "-" ]; then curl -fsSL "$1"; else curl -fsSL -o "$2" "$1"; fi
	elif have wget; then
		if [ "$2" = "-" ]; then wget -qO- "$1"; else wget -qO "$2" "$1"; fi
	elif have uclient-fetch; then
		if [ "$2" = "-" ]; then uclient-fetch -qO- "$1"; else uclient-fetch -qO "$2" "$1"; fi
	else
		die "none of curl, wget or uclient-fetch is available"
	fi
}

api_get() { # url -> stdout; uses GITHUB_TOKEN when set (raises the rate limit)
	if [ -n "${GITHUB_TOKEN:-}" ]; then
		if have curl; then
			curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" "$1"
		else
			wget -qO- --header="Authorization: Bearer $GITHUB_TOKEN" "$1"
		fi
	else
		fetch "$1" -
	fi
}

# ---- which package manager does this firmware use? -------------------------
detect_manager() {
	if [ -n "${GLX_PKG_MGR:-}" ]; then          # override, used by tests
		printf '%s\n' "$GLX_PKG_MGR"
	elif have apk && apk --version >/dev/null 2>&1; then
		printf 'apk\n'
	elif have opkg; then
		printf 'ipk\n'
	else
		die "found neither apk-tools nor opkg; is this an OpenWrt-based firmware?"
	fi
}

MGR=$(detect_manager)
case "$MGR" in
	apk) EXT=apk ;;
	ipk) EXT=ipk ;;
	*)   die "unsupported package manager: $MGR (expected apk or ipk)" ;;
esac

# ---- resolve the release ---------------------------------------------------
if [ -z "$VERSION" ]; then
	LATEST=$(api_get "$API/releases/latest") || die "cannot reach the GitHub API; retry with -v <tag>" 2
	# Works whether the API answers with pretty-printed or minified JSON.
	VERSION=$(printf '%s' "$LATEST" | grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' |
		sed 's/.*"\([^"]*\)"$/\1/')
	unset LATEST
	[ -n "$VERSION" ] || die "could not read the latest release tag; retry with -v <tag>" 2
fi
log "release:  $VERSION"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/crossmodel.XXXXXX") || die "cannot create a temporary directory"
api_get "$API/releases/tags/$VERSION" > "$TMP/release.json" 2>/dev/null ||
	die "cannot read release $VERSION from the GitHub API; retry with -v <tag>" 2

asset_url() { # $1 = asset suffix to match, e.g. ".ipk" or ".pub"
	grep -o '"browser_download_url": *"[^"]*"' "$TMP/release.json" |
		sed 's/.*"\(http[^"]*\)"$/\1/' |
		grep "/$PKG\|/$KEY_NAME" |
		grep "\\$1\$" |
		head -n1
}

URL=$(asset_url ".$EXT")
[ -n "$URL" ] || die "release $VERSION has no $EXT asset" 2
FILE=${URL##*/}

log "package:  $FILE"
log "manager:  $MGR"

# ---- download and verify ---------------------------------------------------
if ! fetch "$URL" "$TMP/$FILE"; then
	die "download failed: $URL
       if the connection is refused on certificate grounds, install ca-bundle
       (opkg install ca-bundle / apk add ca-bundle) and try again" 2
fi
fetch "$URL.sha256" "$TMP/$FILE.sha256" || die "checksum download failed: $URL.sha256" 2

EXPECT=$(awk 'NR==1 {print $1}' "$TMP/$FILE.sha256")
ACTUAL=$(sha256sum "$TMP/$FILE" | awk '{print $1}')
if [ -z "$EXPECT" ] || [ "$EXPECT" != "$ACTUAL" ]; then
	die "checksum mismatch for $FILE (expected ${EXPECT:-none}, got $ACTUAL)" 2
fi
log "sha256:   ok"

if [ "$DRY_RUN" -eq 1 ]; then
	log "dry run:  would install $TMP/$FILE with $MGR"
	if [ "$MGR" = apk ]; then
		log "dry run:  would also write $(asset_url .pub | sed 's|.*/||') to /etc/apk/keys/"
	fi
	exit 0
fi

# ---- install ---------------------------------------------------------------
[ "$(id -u)" = 0 ] || die "the install step needs root; re-run with sudo (--dry-run does not)"

if [ "$MGR" = apk ]; then
	KEY=$(asset_url .pub)
	[ -n "$KEY" ] || die "release $VERSION has no $KEY_NAME; refusing to install an untrusted apk" 2
	mkdir -p /etc/apk/keys
	fetch "$KEY" "/etc/apk/keys/$KEY_NAME" || die "could not write /etc/apk/keys/$KEY_NAME" 2
	chmod 644 "/etc/apk/keys/$KEY_NAME"
	log "trusted:  /etc/apk/keys/$KEY_NAME"
	if ! apk add "$TMP/$FILE"; then
		# apk returns non-zero when a dependency's post-install script trips
		# (common in containers, rare on a real router); the package may still
		# be in place, so report rather than pretend the install failed.
		apk info -e "$PKG" >/dev/null 2>&1 ||
			die "apk add failed; the package is not installed" 2
		log "warning: apk reported errors, but $PKG is installed"
	fi
else
	if ! opkg install "$TMP/$FILE"; then
		opkg list-installed 2>/dev/null | grep -q "^$PKG " ||
			die "opkg install failed; the package is not installed" 2
		log "warning: opkg reported errors, but $PKG is installed"
	fi
fi

log ""
log "installed. Open LuCI at System -> Backup & Recovery."
