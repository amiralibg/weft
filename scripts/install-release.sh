#!/usr/bin/env bash
# Install a released weft build — no clone, no toolchain, no compile.
#
#   curl -fsSL --retry 5 --retry-all-errors \
#     https://raw.githubusercontent.com/amiralibg/weft/main/scripts/install-release.sh | bash
#
# The retry flags are not decoration: GitHub's hosts drop connections from some
# networks often enough that a single attempt is a coin flip, and without them
# the pipeline fails before this script ever runs.
#
# Or, from an unpacked release archive, just: ./install.sh
#
# Environment:
#   WEFT_VERSION=v0.1.0   install a specific tag instead of the latest
#   PREFIX=/opt/homebrew  binaries go to $PREFIX/bin        (default ~/.local)
#   WEFT_APP_DIR=...      WeftBar.app goes here             (default ~/Applications)
#   WEFT_PAUSE_WM=1       pause a running yabai/skhd first  (uninstall restarts it)
#   WEFT_MIGRATE=1        seed the config from yabai/skhd, not weft's example
#   WEFT_NO_SERVICE=1     install the files but do not register the launchd job
#   WEFT_NO_OPEN=1        do not open Setup at the end
set -euo pipefail

REPO="amiralibg/weft"
PREFIX="${PREFIX:-$HOME/.local}"
BINDIR="$PREFIX/bin"
APPDIR="${WEFT_APP_DIR:-$HOME/Applications}"

say() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ preflight

[ "$(uname -s)" = "Darwin" ] || die "weft is macOS only (this is $(uname -s))."

major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 15 ] || die "weft needs macOS 15 or later (this is $(sw_vers -productVersion))."

# ------------------------------------------------- find the payload to install
# Two modes: run from inside an unpacked archive (the file sits next to the
# payload), or run standalone from curl, in which case fetch the release first.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
if [ -d "$HERE/bin" ] && [ -d "$HERE/WeftBar.app" ]; then
    STAGE="$HERE"
    say "installing from $STAGE"
else
    command -v curl >/dev/null || die "curl is required."

    # Retry, always. A release asset is served from a CDN that is reachable
    # from most places most of the time and from some places only some of the
    # time — one transient `SSL_ERROR_SYSCALL` used to end the install with a
    # bare "could not download". Measured from a connection that fails this way
    # roughly one attempt in three: the retries turn that into a success.
    # --retry-all-errors is what covers connection resets; plain --retry only
    # covers HTTP 5xx and would not have helped here.
    #
    # Quiet by default: a recovered attempt printing `curl: (35) ...` mid
    # install reads as a failure to anyone who is not already debugging one,
    # and the whole point is that it recovered. WEFT_VERBOSE=1 puts it back for
    # a support conversation; a total failure explains itself either way.
    fetch() {
        if [ "${WEFT_VERBOSE:-0}" = 1 ]; then
            curl -fsSL --connect-timeout 20 --max-time 600 \
                 --retry 5 --retry-delay 2 --retry-all-errors "$@"
        else
            curl -fsL --connect-timeout 20 --max-time 600 \
                 --retry 5 --retry-delay 2 --retry-all-errors "$@" 2>/dev/null
        fi
    }

    TAG="${WEFT_VERSION:-}"
    RELEASE_JSON=""
    if [ -z "$TAG" ]; then
        say "looking up the latest release"
        RELEASE_JSON=$(fetch -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/$REPO/releases/latest" || true)
        TAG=$(printf '%s\n' "$RELEASE_JSON" \
              | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)
        [ -n "$TAG" ] || die "could not determine the latest release. Set WEFT_VERSION=vX.Y.Z, or build from source: https://github.com/$REPO"
    fi
    VERSION="${TAG#v}"
    ASSET="weft-$VERSION-macos-universal.tar.gz"
    BASE="https://github.com/$REPO/releases/download/$TAG"

    # The id of a named asset, for the api.github.com download route.
    asset_id() {
        [ -n "$RELEASE_JSON" ] || RELEASE_JSON=$(fetch -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/$REPO/releases/tags/$TAG" || true)
        printf '%s\n' "$RELEASE_JSON" | awk -v want="$1" '
            /"id":/   { if (match($0, /[0-9]+/)) id = substr($0, RSTART, RLENGTH) }
            /"name":/ { if (index($0, "\"" want "\"")) { print id; exit } }'
    }

    # Two routes to the same bytes. The plain download URL redirects to the
    # asset CDN; api.github.com streams the asset itself and, where the CDN is
    # unreliable, is markedly steadier — so it is the fallback rather than a
    # second try at the host that just failed.
    download() {
        name="$1" out="$2"
        progress=()
        if [ "${WEFT_VERBOSE:-0}" = 1 ]; then
            progress=("-v")
        else
            progress=("--progress-bar")
        fi
        curl -fL "${progress[@]}" --connect-timeout 20 --max-time 600 \
             --retry 5 --retry-delay 2 --retry-all-errors \
             -o "$out" "$BASE/$name" && return 0
        id=$(asset_id "$name")
        [ -n "$id" ] || return 1
        warn "asset CDN unreachable; retrying via api.github.com"
        curl -fL "${progress[@]}" --connect-timeout 20 --max-time 600 \
             --retry 5 --retry-delay 2 --retry-all-errors \
             -H "Accept: application/octet-stream" -o "$out" \
             "https://api.github.com/repos/$REPO/releases/assets/$id"
    }

    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    say "downloading weft $VERSION"
    download "$ASSET" "$TMP/$ASSET" || die "could not download $ASSET.

  Both routes failed, which usually means the network is blocking or throttling
  GitHub rather than that the release is missing. Options:
    - try again in a moment, or on a different connection
    - download it by hand and run ./install.sh from the unpacked folder:
        $BASE/$ASSET
    - build from source: https://github.com/$REPO

  Re-run with WEFT_VERBOSE=1 to see what curl reported."

    # Verify before unpacking anything, not after.
    if download "$ASSET.sha256" "$TMP/$ASSET.sha256" 2>/dev/null; then
        say "verifying checksum"
        expected=$(cut -d' ' -f1 < "$TMP/$ASSET.sha256")
        actual=$(shasum -a 256 "$TMP/$ASSET" | cut -d' ' -f1)
        [ "$expected" = "$actual" ] \
            || die "checksum mismatch — refusing to install.
  expected $expected
  got      $actual"
        echo "    ok ($actual)"
    else
        warn "no published checksum for this release; skipping verification"
    fi

    tar -xzf "$TMP/$ASSET" -C "$TMP"
    STAGE="$TMP/weft-$VERSION"
    [ -d "$STAGE/bin" ] || die "unexpected archive layout in $ASSET"
fi

# --------------------------------------------------------- upgrade detection
# Worth knowing before anything is replaced: ad-hoc signed binaries are
# identified to TCC by their contents, so a new build is a different program as
# far as macOS is concerned and the old grants do not carry over.
UPGRADE_FROM=""
if [ -x "$BINDIR/weftctl" ]; then
    UPGRADE_FROM="$("$BINDIR/weftctl" --version 2>/dev/null || echo "an older build")"
fi

# ------------------------------------------------------------------- install

say "stopping any running weft"
if [ -x "$BINDIR/weftctl" ]; then
    "$BINDIR/weftctl" service stop >/dev/null 2>&1 || true
fi
# Said before it happens, because when the update was started from Settings this
# is the line the user is left looking at: WeftBar is about to be killed, and
# every stage after this one goes to the log with nobody watching. Without it
# the window simply vanished mid-progress, which reads as a crash rather than as
# the update doing what it said.
say "quitting WeftBar — it reopens when the update finishes"
pkill -x WeftBar >/dev/null 2>&1 || true
# And wait for it to actually go.
#
# `pkill` returns as soon as the signal is queued, and the very next thing
# this script does is delete WeftBar.app out from under a process that is
# still running from it. That is survivable for the process — its binary
# stays mapped — but it means the app carries on running the OLD build on top
# of a NEW bundle, reports the version it was compiled with, and tells the
# user the update did not happen. It had happened; the only thing left over
# was the copy sent to report on it.
#
# An app that will not go quietly is killed outright: the alternative is
# replacing a bundle underneath a live process, and the update is past the
# point of being called off.
for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x WeftBar >/dev/null 2>&1 || break
    sleep 0.3
done
if pgrep -x WeftBar >/dev/null 2>&1; then
    warn "WeftBar did not quit when asked; closing it the hard way"
    pkill -9 -x WeftBar >/dev/null 2>&1 || true
    sleep 0.5
fi

say "installing weftctl to $BINDIR"
mkdir -p "$BINDIR"
cp "$STAGE/bin/weftctl" "$BINDIR/"
chmod +x "$BINDIR/weftctl"
# Since 0.9.25 the engine runs inside WeftBar.app: no weftd. Retire the old
# daemon and its login service, or two engines would drive the same windows.
launchctl bootout "gui/$(id -u)/com.weft.weftd" >/dev/null 2>&1 || true
rm -f "$BINDIR/weftd" "$HOME/Library/LaunchAgents/com.weft.weftd.plist"
# What scripts/dev.sh leaves to say a local build is running. This is not one.
rm -f "$BINDIR/.weft-local-build"

say "installing WeftBar.app to $APPDIR"
mkdir -p "$APPDIR"
rm -rf "$APPDIR/WeftBar.app"
cp -R "$STAGE/WeftBar.app" "$APPDIR/WeftBar.app"
# Read back what actually landed, and say so. `cp` failing is already fatal
# under `set -e`, but "the copy returned 0" and "the app on disk is the new
# one" are not the same claim — and the update UI has nothing else to go on:
# the process asking is the old build, so its own version number can never be
# evidence either way.
[ -x "$APPDIR/WeftBar.app/Contents/MacOS/WeftBar" ] \
    || die "WeftBar.app did not install to $APPDIR"
INSTALLED=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "$APPDIR/WeftBar.app/Contents/Info.plist" 2>/dev/null || echo "")
say "installed WeftBar ${INSTALLED:-(version unreadable)}"

# ------------------------------------------------------------------- signing
# Give the binaries a stable identity, unless this build already has one.
#
# macOS keys a permission to a program's designated requirement. For an ad-hoc
# signed build that requirement is the code directory hash, so the NEXT release
# is a different program and every grant silently stops applying — while the
# switches in System Settings stay visibly on, granting nothing. Signing with a
# self-signed certificate moves the requirement onto the identity, and it then
# survives every future update.
#
# A build signed with a Developer ID already has a stable identity and may be
# notarised; re-signing would break the notarisation and buy nothing, so the
# check is for a certificate in the requirement, not for the absence of one.
if [ -f "$STAGE/lib-codesign.sh" ]; then
    # shellcheck source=lib-codesign.sh
    . "$STAGE/lib-codesign.sh"
    if codesign -d -r- "$APPDIR/WeftBar.app" 2>&1 | grep -q "certificate leaf"; then
        say "release is signed with a certificate — permissions will survive updates"
    else
        say "signing with a local identity so permissions survive updates"
        # Never fatal. An unsigned weft works perfectly; it just loses its
        # permissions on the next update. Aborting here would leave binaries
        # installed and no service running, which is strictly worse.
        IDENT="$(weft_signing_identity || true)"
        SIGNED=1
        if [ -n "$IDENT" ]; then
            weft_codesign com.weft.weftctl "$BINDIR/weftctl"      "$IDENT" || SIGNED=0
            weft_codesign com.weft.bar     "$APPDIR/WeftBar.app"  "$IDENT" || SIGNED=0
        else
            SIGNED=0
        fi
        if [ "$SIGNED" = 1 ]; then
            echo "    identity fingerprint: $(weft_signing_fingerprint "$APPDIR/WeftBar.app")"
        else
            warn "could not sign weft with a stable identity — it will still run, but
  macOS will drop its permissions the next time you update, and the switches in
  System Settings will still read as on. Re-granting them fixes it each time."
        fi
    fi
fi

# macOS quarantines anything that arrived over the network. On an ad-hoc signed
# build that means Gatekeeper refuses to launch it at all ("damaged and can't be
# opened"), which is a lie — it is unsigned, not damaged. Clearing the flag on
# the files we just placed is the honest fix; it is exactly what dragging from a
# notarised DMG would leave behind.
say "clearing the download quarantine flag"
xattr -dr com.apple.quarantine "$BINDIR/weftctl" \
    "$APPDIR/WeftBar.app" 2>/dev/null || true

# --------------------------------------------------------------- config seed

say "seeding config"
mkdir -p "$HOME/.config/weft"
if [ -e "$HOME/.config/weft/weft.toml" ]; then
    echo "    kept your existing ~/.config/weft/weft.toml"
    # Drop the two workspace-model keys 0.9.15 retired (0.9.11–0.9.14 wrote
    # them); weft warns about them otherwise. Comment-preserving, no-op if absent.
    "$BINDIR/weftctl" config tidy || true
elif [ "${WEFT_MIGRATE:-0}" = 1 ]; then
    # Migrating is opt-in. Doing it whenever a yabairc existed gave every
    # yabai user, the maintainer included, their old desktops, apps and binds
    # instead of weft's own starting point, often with no idea where they
    # came from. The example is what weft is designed around; the migration
    # is one command away and says so.
    echo "    migrating your yabai/skhd config (WEFT_MIGRATE=1)"
    "$BINDIR/weftctl" migrate --write
elif [ -e "$STAGE/weft.toml.example" ]; then
    cp "$STAGE/weft.toml.example" "$HOME/.config/weft/weft.toml"
    echo "    wrote ~/.config/weft/weft.toml — a generic starting point:"
    echo "      alt-hjkl focus, alt-shift-hjkl move, alt-1..8 workspaces (6-8 on a second display), alt-shift-r resize mode"
    if [ -e "$HOME/.config/yabai/yabairc" ] || [ -e "$HOME/.config/skhd/skhdrc" ]; then
        echo "    Coming from yabai/skhd? weftctl migrate shows your setup as weft config."
    fi
fi

# ----------------------------------------------------------- other managers

# Other software is left alone unless asked; see install.sh.
if [ "${WEFT_PAUSE_WM:-0}" = 1 ] && [ -f "$STAGE/lib-agents.sh" ]; then
    say "pausing yabai/skhd (WEFT_PAUSE_WM=1)"
    # shellcheck source=lib-agents.sh
    . "$STAGE/lib-agents.sh"
    weft_stop_wms
fi

# --------------------------------------------------------------- the service

if [ "${WEFT_NO_SERVICE:-0}" = 1 ]; then
    say "not registering the login service (WEFT_NO_SERVICE=1)"
    echo "    register it yourself with: $BINDIR/weftctl service install"
else
    # Registered, not started: the end of this script opens the app, which
    # hands itself over to the service (or opens Setup when asked to).
    say "registering weft to start at login"
    "$BINDIR/weftctl" service install --app "$APPDIR/WeftBar.app" --no-start || true
    # Loading the service starts it (RunAtLoad); the open below then either
    # finds it running or starts it.
fi

case ":$PATH:" in
    *":$BINDIR:"*) ;;
    *) warn "$BINDIR is not on your PATH. Add this to your shell profile:"
       echo "  export PATH=\"$BINDIR:\$PATH\"" ;;
esac



# ------------------------------------------------------------------- finish

echo
if [ -n "$UPGRADE_FROM" ]; then
    cat <<EOF
--------------------------------------------------------------------------
Upgraded from: $UPGRADE_FROM

macOS identifies an unsigned binary by its contents, so as far as Privacy &
Security is concerned this is a NEW program — the Accessibility and Input
Monitoring switches you granted before do not carry over.

Since 0.9.25 weft is ONE app: the engine runs inside WeftBar, so the
permissions now belong to WeftBar (a weftd row in System Settings is left
over and can be removed with −). If the WeftBar row LOOKS enabled but weft
cannot move windows, toggle it off and on again:

  System Settings > Privacy & Security > Accessibility     > WeftBar
  System Settings > Privacy & Security > Input Monitoring  > WeftBar

Setup opens by itself when anything is missing.
--------------------------------------------------------------------------
EOF
else
    cat <<'EOF'
--------------------------------------------------------------------------
Three permissions, all for WeftBar — weft is one app, and the engine runs
inside it.

  Accessibility     moving, resizing and focusing windows
  Input Monitoring  keybinds and mouse gestures
  Screen Recording  reading window titles, for rules and the switcher

Setup opens each pane in turn. In each one, find the row named `WeftBar` and
turn its switch on — and if it is ALREADY on, turn it off and on again.
Weft notices within a second; nothing needs restarting.
--------------------------------------------------------------------------
EOF
fi

echo
echo "Check status:   weftctl doctor"
echo "Settings:       the WeftBar menu-bar icon › Settings…  (or: open -a WeftBar --args --settings)"
# Not a curl one-liner: uninstall.sh needs lib-agents.sh beside it to put the
# user's own yabai/skhd launchd agents back by the labels it recorded.
if [ -f "$STAGE/uninstall.sh" ]; then
    echo "Uninstall:      $STAGE/uninstall.sh   (keep this archive, or clone the repo)"
else
    echo "Uninstall:      ./scripts/uninstall.sh  from a clone of https://github.com/$REPO"
fi
echo

# WeftBar decides for itself whether Setup is needed: it opens Setup only when
# a permission is missing or Setup was never finished. Saying "opening Setup"
# here promised a window that, on an ordinary upgrade, correctly never came.
#
# An upgrade from before 0.9.15 is different: workspaces changed model then
# (one managed desktop per display, no more native mode), so it opens Settings
# on the Workspaces pane, where the new display map shows what changed.
case "$UPGRADE_FROM" in
    *"weft 0.9."[0-9]" "* | *"weft 0.9.1"[0-4]" "* | *"an older build"*) WHATS_NEW=1 ;;
    *) WHATS_NEW=0 ;;
esac
if [ "${WEFT_NO_OPEN:-0}" = 1 ]; then
    say "not opening WeftBar (WEFT_NO_OPEN=1) — open $APPDIR/WeftBar.app when ready"
elif [ "$WHATS_NEW" = 1 ]; then
    say "opening Settings › Workspaces — workspaces work differently since 0.9.15"
    open "$APPDIR/WeftBar.app" --args --settings --tab workspaces
elif [ -z "$UPGRADE_FROM" ] || [ ! -f "$HOME/.config/weft/.onboarded" ]; then
    say "opening Setup"
    open "$APPDIR/WeftBar.app" --args --setup
else
    say "starting WeftBar in the menu bar (Setup opens by itself only if a permission is missing)"
    open "$APPDIR/WeftBar.app"
fi
