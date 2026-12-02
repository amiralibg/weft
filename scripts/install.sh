#!/usr/bin/env bash
# Full weft install from a clone: WeftBar.app (the engine runs inside it),
# weftctl, a config, and the login service.
#
#   ./scripts/install.sh              # user install (~/.local/bin, ~/Applications)
#   PREFIX=/opt/homebrew ./scripts/install.sh   # system-wide bins (needs write perm)
#
# After install, launch WeftBar once — its Setup window walks through the
# Privacy permissions one pane at a time. Grants take effect live: weft
# re-tries the event tap on every check, so flipping a switch is the whole
# interaction.
set -e

DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib-agents.sh
. "$DIR/scripts/lib-agents.sh"
# shellcheck source=lib-codesign.sh
. "$DIR/scripts/lib-codesign.sh"
PREFIX="${PREFIX:-$HOME/.local}"
BINDIR="$PREFIX/bin"
APPDIR="${WEFT_APP_DIR:-$HOME/Applications}"

echo "==> building (release)"
swift build -c release --package-path "$DIR"

# Sign before installing, and before the .app is built, so every copy carries
# the same identity. Unsigned, macOS keys weft's permissions to the exact bytes
# of the binary, and this rebuild would silently invalidate the grants the user
# already made — while leaving the switches in System Settings visibly ON, with
# nothing for them to fix. See scripts/lib-codesign.sh.
SIGN_IDENTITY="$(weft_signing_identity || true)"
if [ -n "$SIGN_IDENTITY" ]; then
    echo "==> signing binaries as \"$SIGN_IDENTITY\""
    # Non-fatal: an unsigned weft runs fine, it just loses its permissions on
    # the next rebuild. Half an install is worse than an unsigned one.
    SIGNED=1
    weft_codesign com.weft.weftctl "$DIR/.build/release/weftctl"  "$SIGN_IDENTITY" || SIGNED=0
    weft_codesign com.weft.bar     "$DIR/.build/release/weft-bar" "$SIGN_IDENTITY" || SIGNED=0
    if [ "$SIGNED" = 1 ]; then
        echo "    identity fingerprint: $(weft_signing_fingerprint "$DIR/.build/release/weftctl")"
        echo "    grants survive future rebuilds as long as this identity is kept"
    else
        echo "    WARNING: signing failed — macOS will drop weft's permissions on the next rebuild"
    fi
else
    echo "==> WARNING: no signing identity — permissions will be dropped by the next rebuild"
fi

echo "==> installing weftctl to $BINDIR"
mkdir -p "$BINDIR"
cp "$DIR/.build/release/weftctl" "$BINDIR/"
# Since 0.9.25 there is no weftd: retire the old daemon and its service.
launchctl bootout "gui/$(id -u)/com.weft.weftd" >/dev/null 2>&1 || true
rm -f "$BINDIR/weftd" "$BINDIR/weft-bar" "$HOME/Library/LaunchAgents/com.weft.weftd.plist"

echo "==> bundling WeftBar.app"
WEFT_SELFSIGN_IDENTITY="$SIGN_IDENTITY" "$DIR/scripts/build-app.sh"

echo "==> installing WeftBar.app to $APPDIR"
mkdir -p "$APPDIR"
"$BINDIR/weftctl" service stop >/dev/null 2>&1 || true
rm -rf "$APPDIR/WeftBar.app"
cp -R "$DIR/build/WeftBar.app" "$APPDIR/WeftBar.app"

echo "==> seeding config"
mkdir -p "$HOME/.config/weft"
if [ -e "$HOME/.config/weft/weft.toml" ]; then
    echo "    kept existing ~/.config/weft/weft.toml"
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
else
    cp "$DIR/examples/weft.toml" "$HOME/.config/weft/weft.toml"
    echo "    wrote ~/.config/weft/weft.toml — a generic starting point:"
    echo "      alt-hjkl focus, alt-shift-hjkl move, alt-1..8 workspaces (6-8 on a second display), alt-shift-r resize mode"
    echo "      no per-app placement, integrations off"
    echo "    Edit it in the menu bar (Settings…), or open the file directly."
    if [ -e "$HOME/.config/yabai/yabairc" ] || [ -e "$HOME/.config/skhd/skhdrc" ]; then
        echo "    Coming from yabai/skhd? weftctl migrate shows your setup as weft config."
    fi
fi

case ":$PATH:" in
    *":$BINDIR:"*) ;;
    *) echo "NOTE: $BINDIR is not on PATH. Add:"; echo "  export PATH=\"$BINDIR:\$PATH\"" ;;
esac

# Other software is left alone unless asked. WEFT_PAUSE_WM=1 pauses a running
# yabai/skhd before the service starts — two window managers driving the same
# windows is a fight — and records it, so uninstall.sh restarts exactly that.
if [ "${WEFT_PAUSE_WM:-0}" = 1 ]; then
    echo "==> pausing yabai/skhd (WEFT_PAUSE_WM=1)"
    weft_stop_wms
fi

echo "==> registering weft to start at login"
"$BINDIR/weftctl" service install --app "$APPDIR/WeftBar.app" --no-start || true

echo
if [ "${WEFT_NO_OPEN:-0}" = 1 ]; then
    echo "==> skipping WeftBar launch (WEFT_NO_OPEN=1) — open $APPDIR/WeftBar.app when ready"
elif [ ! -f "$HOME/.config/weft/.onboarded" ]; then
    echo "==> opening Setup"
    open "$APPDIR/WeftBar.app" --args --setup
else
    echo "==> starting WeftBar in the menu bar (Setup opens by itself only if a permission is missing)"
    open "$APPDIR/WeftBar.app"
fi
cat <<'EOF'

--------------------------------------------------------------------------
What Setup is about to ask you for
--------------------------------------------------------------------------

Three permissions, all for WeftBar. weft is one app: the engine that moves
windows and runs your keybinds lives inside it.

  Accessibility     moving, resizing and focusing windows
  Input Monitoring  keybinds and mouse gestures
  Screen Recording  reading window titles (optional)

Setup opens each System Settings pane in turn. In each one, find the row
named  WeftBar  and turn its switch ON. If it is ALREADY on, turn it off and
on again: this install signed weft with a stable identity, and a switch left
over from an older build may be on for a program that no longer exists.
Updates from here on keep their permissions.

If there is still no WeftBar row, click "No WeftBar row in the list?" in the
Setup window, which shows the app in Finder so you can drag it in.

--------------------------------------------------------------------------

Check status anytime:      weftctl doctor
Settings window:           open -a WeftBar --args --settings
Uninstall:                 ./scripts/uninstall.sh   (--purge removes settings too)
EOF
