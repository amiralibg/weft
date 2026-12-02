#!/usr/bin/env bash
# Put weft in place from inside WeftBar.app. WeftBar runs this on first
# launch, and again whenever the app has been replaced by a newer version —
# which is what makes installing weft "open the app" and updating it
# "replace the app".
#
# Since 0.9.25 the engine runs inside WeftBar itself, so what this does is
# around the app:
#
#   - signs the app with this Mac's own stable identity (lib-codesign.sh), so
#     macOS keeps its permissions across updates. A downloaded app is only
#     ad-hoc signed, and an ad-hoc signature is a new program to TCC every
#     release. The running app cannot be re-signed in place, so a signed copy
#     is built beside it and swapped in; the old one is renamed aside and
#     WeftBar relaunches into the new one when this script returns.
#   - copies weftctl onto the PATH;
#   - seeds a config;
#   - registers the login service that starts the app, and removes the
#     0.9.24 weftd daemon if this Mac still has it.
#
# Lines starting with "==> " are the step WeftBar shows; everything else is
# detail for the log (~/Library/Logs/weft-install.log). Exit status is the
# verdict.
#
#   WEFT_BUNDLE     path to WeftBar.app (required)
#   PREFIX          weftctl goes to $PREFIX/bin (default ~/.local)
#   WEFT_PAUSE_WM=1 pause a running yabai/skhd first (uninstall restarts it)
#   WEFT_MIGRATE=1  seed the config from yabai/skhd, not weft's example
set -euo pipefail

BUNDLE="${WEFT_BUNDLE:?WEFT_BUNDLE must point at WeftBar.app}"
BUNDLE="${BUNDLE%/}"
ENGINE="$BUNDLE/Contents/MacOS"
RES="$BUNDLE/Contents/Resources"
PREFIX="${PREFIX:-$HOME/.local}"
BINDIR="$PREFIX/bin"

say() { printf '==> %s\n' "$*"; }

if [ ! -x "$ENGINE/WeftBar" ] || [ ! -x "$ENGINE/weftctl" ]; then
    echo "this WeftBar.app is incomplete ($ENGINE)" >&2
    exit 1
fi

# Opened straight from a download, macOS runs the app from a read-only copy
# at a random path (App Translocation). The login service would point at a
# path that is gone next boot, and the app cannot be signed there.
case "$BUNDLE" in
    */AppTranslocation/*)
        echo "==> Move WeftBar into your Applications folder, then open it again"
        echo "    (it is running from a temporary copy macOS made of the download)" >&2
        exit 1
        ;;
esac

say "Retiring the old engine"
# Before 0.9.25 the engine was a separate daemon with its own login service.
# Two engines on the same windows is a fight, so it goes first.
launchctl bootout "gui/$(id -u)/com.weft.weftd" >/dev/null 2>&1 || true
rm -f "$HOME/Library/LaunchAgents/com.weft.weftd.plist" "$BINDIR/weftd"

say "Copying weftctl into place"
mkdir -p "$BINDIR"
# Beside the target, then renamed over it: a binary truncated while running
# is a crash, while a rename leaves the old inode to whoever has it open.
cp "$ENGINE/weftctl" "$BINDIR/.weftctl.new"
chmod +x "$BINDIR/.weftctl.new"
mv -f "$BINDIR/.weftctl.new" "$BINDIR/weftctl"
# What scripts/dev.sh leaves to say a local build is running. This is not one.
rm -f "$BINDIR/.weft-local-build"
xattr -d com.apple.quarantine "$BINDIR/weftctl" 2>/dev/null || true

say "Signing weft so macOS keeps its permissions across updates"
# shellcheck source=lib-codesign.sh
. "$RES/lib-codesign.sh"
# A bundle already signed with a certificate — a Developer ID release, or one
# install.sh / dev.sh signed with this machine's identity — keeps its
# signature: re-signing would break notarisation and buys nothing.
if codesign -d -r- "$BUNDLE" 2>&1 | grep -q "certificate leaf"; then
    echo "    already signed with a certificate"
else
    IDENT="$(weft_signing_identity || true)"
    if [ -z "$IDENT" ]; then
        # Never fatal: an ad-hoc weft works, it just loses its permissions
        # on the next update.
        echo "    WARNING: no signing identity — weft will run, but macOS will"
        echo "    drop its permissions the next time it is updated"
    else
        PARENT="$(dirname "$BUNDLE")"
        NEW="$PARENT/.WeftBar.app.new"
        OLD="$PARENT/.WeftBar.app.old"
        rm -rf "$NEW" "$OLD"
        # ditto keeps the bundle exactly as it is (symlinks, modes).
        ditto "$BUNDLE" "$NEW"
        xattr -dr com.apple.quarantine "$NEW" 2>/dev/null || true
        if weft_codesign com.weft.bar "$NEW" "$IDENT"; then
            # The running app keeps its open files after the rename; WeftBar
            # relaunches from the new copy as soon as this returns, and the
            # old one is cleared on the next install.
            if mv "$BUNDLE" "$OLD"; then
                if mv "$NEW" "$BUNDLE"; then
                    echo "    identity fingerprint: $(weft_signing_fingerprint "$BUNDLE")"
                else
                    mv "$OLD" "$BUNDLE"
                    rm -rf "$NEW"
                    echo "    WARNING: could not swap in the signed app; keeping the unsigned one"
                fi
            else
                rm -rf "$NEW"
                echo "    WARNING: no permission to replace $BUNDLE; it stays unsigned"
            fi
        else
            rm -rf "$NEW"
            echo "    WARNING: could not sign the app — it will run, but macOS will"
            echo "    drop its permissions the next time it is updated"
        fi
    fi
fi
IDENT="${IDENT:-$(weft_signing_identity 2>/dev/null || true)}"
if [ -n "$IDENT" ] && ! codesign -d -r- "$BINDIR/weftctl" 2>&1 | grep -q "certificate leaf"; then
    weft_codesign com.weft.weftctl "$BINDIR/weftctl" "$IDENT" || true
fi

say "Setting up your config"
mkdir -p "$HOME/.config/weft"
if [ -e "$HOME/.config/weft/weft.toml" ]; then
    echo "    kept your existing ~/.config/weft/weft.toml"
    # Drop the two workspace-model keys 0.9.15 retired (0.9.11–0.9.14 wrote
    # them); weft warns about them otherwise. Comment-preserving, no-op if absent.
    "$BINDIR/weftctl" config tidy || true
elif [ "${WEFT_MIGRATE:-0}" = 1 ]; then
    # Migrating is opt-in: the example is what weft is designed around; the
    # migration is one command away and says so.
    echo "    migrating your yabai/skhd config (WEFT_MIGRATE=1)"
    "$BINDIR/weftctl" migrate --write || cp "$RES/weft.toml" "$HOME/.config/weft/weft.toml"
else
    cp "$RES/weft.toml" "$HOME/.config/weft/weft.toml"
    echo "    wrote ~/.config/weft/weft.toml"
fi

# Other software is left alone unless asked: switching off someone else's
# tools is not an installer's call. WEFT_PAUSE_WM=1 pauses a running
# yabai/skhd and records it; uninstall.sh restarts exactly what it recorded.
if [ "${WEFT_PAUSE_WM:-0}" = 1 ]; then
    say "Pausing yabai and skhd"
    # shellcheck source=lib-agents.sh
    . "$RES/lib-agents.sh"
    weft_stop_wms
fi

say "Registering weft to start at login"
# Loads the service; the copy launchd starts now sees this one running and
# steps aside, and WeftBar hands over to it as it relaunches.
"$BINDIR/weftctl" service install --app "$BUNDLE" --no-start

say "Done"
