# weft — what's next

Written 2026-09-09, against v0.2.2. Each item says what is actually there
today and where, so none of this has to be re-derived before picking it up.
`docs/DESIGN.md` is the why; this is the queue.

---

## Tier 1 — ship quality

### 1. There is no CI

`.github/workflows/` holds `release.yml` and nothing else, so `swift test`
runs exactly once: at tag time, inside the job that publishes. A broken `main`
is therefore discovered at the worst possible moment — mid-release — and a
regression can sit on `main` unnoticed for as long as nobody tags.

- [x] Add `.github/workflows/ci.yml`: `swift build` + `swift test` on push and
      pull request. Reuse the Xcode-selection step from `release.yml` verbatim,
      which already fails loudly on a toolchain older than Swift 6.2 rather
      than half-building against it.

Highest value per line of effort on this page.

### 2. A runtime layout choice does not survive a restart

`⌥⇧F` into float, then reboot — or `weftctl service restart`, or install an
update — and the space used to come back `bsp` with no indication why. That
landed hardest immediately after onboarding, because Setup's **Finish**
restarts the engine by design.

The kind now persists: `Workspace.overrideKind` records that the choice was
asked for rather than derived, and `saveLayoutOverrides()` writes it to
`~/.config/weft/layouts.json` by ordinal, beside `labels.json`. Which the
config beats is settled in `applyDeclaredLayouts`: editing `layout =` in
weft.toml is an instruction and wins, a reload that did not touch that
declaration leaves a `space layout` alone. It is not written down anywhere a
user would look.

- [x] Persist the per-space layout *kind* next to `labels.json`, keyed the same
      way (by ordinal — sids die on reboot, §5.3).
- [ ] Say in the README which wins when a saved choice and a `[[space]] layout`
      declaration disagree. The code decided; silently picking one is how "my
      layout keeps resetting" bug reports start.
- [ ] Later, the bigger version: persist the whole tree — splits, ratios,
      stacks. That is M7's "crash-safe state restore", and it is what makes a
      daemon restart invisible rather than merely survivable.

### 3. Self-update

WeftBar asks GitHub once a day whether a newer release exists and adds a
menu-bar item that opens the release page — then the user re-runs the curl
one-liner by hand. Meanwhile `scripts/install-release.sh` already does the hard
parts: checksum verification, quarantine clearing, the stable self-signed
identity that keeps grants alive across updates, and (as of `4814ccd`) a
download progress bar.

- [x] A WeftBar menu item that runs the same script — the release's own
      `install-release.sh`, carried in the app bundle, after a confirmation.
- [ ] Say what version it landed on. The script restarts the service and
      reopens the app, but nothing yet tells the user the update took.
- [x] Respect `check-for-updates = false` — the update item only ever appears
      when the check found something.

---

## Tier 2 — distribution and trust

### 4. Notarisation

`release.yml` already contains the entire signing and notarising path, gated on
four secrets. Nothing is missing but a paid Apple Developer account. Setting it
up deletes, in one move: the "damaged app" class of bug report, the
quarantine-stripping step in the installer, and the long README section
explaining the self-signed keychain — the section that makes the install
instructions read most defensively.

- [ ] Enrol, then set `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PWD`,
      `MACOS_NOTARY_APPLE_ID`, `MACOS_NOTARY_PASSWORD`, `MACOS_TEAM_ID`.
- [ ] Trim the README and the release notes once a signed build ships; the
      workflow already writes different notes when an identity is present.

### 5. A Homebrew tap

`brew install amiralibg/tap/weft` answers the "I am not piping curl into bash"
objection outright, and gives update-by-brew for free. The audience is people
migrating from yabai and skhd, both of which are installed exactly that way, so
it is the first place they will look.

- [ ] Tap repo with a formula for the CLI binaries and a cask for `WeftBar.app`.
- [ ] Have the release workflow bump the formula's version and SHA on publish —
      a tap that lags the releases is worse than no tap.
- [ ] Keep the installer working. The tap cannot do the stable-identity signing
      or the yabai/skhd hand-off, so `install.sh` stays the recommended path
      until the builds are notarised.

---

## Tier 3 — risks already written down, not yet implemented

### 6. Stage Manager is not detected

`docs/DESIGN.md` §11 risk 9: "Stage Manager must be off — detect and warn at
startup." Nothing in `Sources/` mentions it. With it on, macOS and weft fight
over the same windows and the symptom — windows snapping back after a tile —
reads as a weft bug, so the report arrives pointing at the wrong thing.

- [x] Read `com.apple.WindowManager GloballyEnabled` at startup
      (`WeftPlatform/SystemChecks.swift`).
- [x] Report it in `weftctl doctor` and as a line at the top of WeftBar's menu
      that opens Desktop & Dock.

### 7. `weftctl rescue` is invisible

The daemon handles `rescue` (`Sources/weftd/main.swift:1391`) and `weftctl`
forwards any unrecognised verb, so it works today. It appears in neither
`usage()` (`Sources/weftctl/main.swift:6`) nor the README. It is the recovery
for §11 risk 3 — a window stranded off-screen at −5000 with its app unaware —
which means it is undiscoverable at precisely the moment someone needs it.

- [x] Add it to `usage()` and the command-line section of the README. (With
      the scroll strip gone it no longer unparks anything; it puts back any
      window that is off every display — DESIGN §19.)
- [ ] Have `doctor` notice stranded windows and name the command, rather than
      waiting for the user to find it.

### 8. Bug reports have nowhere to land

`weftctl doctor` is thorough — permissions read from the daemon itself, config
validated with line numbers, cross-checks against live desktops — but
`.github/` has no issue templates, and there is no way to get doctor's output
out of the app for someone who never opens a terminal.

- [x] A **Copy Diagnostics** item in WeftBar: doctor's output plus version,
      macOS build and the tail of the last install, straight to the clipboard.
- [x] An issue template that asks for exactly that and nothing else.

---

## Tier 4 — planned features not yet shipped

### 9. Scratchpads

Specified in `docs/DESIGN.md` §7 as `scratchpad <name>` — a named window made
sticky and floating, toggled show/hide. Spike S3 verified the sticky bit
(`SLSSetWindowTags`, `Sources/SkyLightShim/include/SkyLightShim.h:81`) and the
`sticky` command already works. There is no `scratchpad` command. Most of the
machinery exists; what is missing is the naming, the toggle and the config
surface.

- [x] `scratchpad <name>` command and a `[[scratchpad]]` config block
      (2026-12-31, DESIGN §36).
- [x] In the shortcut editor, for an app or a named scratchpad.
- [ ] A Settings pane for `[[scratchpad]]` blocks (size, title, launch).

### 10. `weft-sa` — decide, rather than leave open

Still the functional ceiling. Without yabai's scripting addition loaded,
`space focus` degrades to the ⌃N keystroke (desktops 1–9 only), background
window moves fail, and sticky does not work. It is also named as the single
largest ongoing maintenance cost in the whole design: the payload finds Dock
internals by byte-pattern scan and must be re-derived on most macOS releases.

- [x] Make the call explicitly. **Decided (2026-09-15): weft owns all of it,
      and depends on no one else's addition.** macOS 27 broke yabai's Dock
      patterns and weft could only wait for someone else's release; that is
      the failure this decision exists to prevent.
      - Switching desktops needs no addition at all: `DockSwipe` posts a
        synthetic Dock swipe (SIP on, Accessibility only). Verified on 27.0.
      - weft-sa, weft's own addition, is for the two things only Dock can do:
        sending a window to another desktop without following it, and sticky.
        It needs SIP partly off, and the README and Settings say exactly that.
      - yabai's socket is no longer read, even when its addition is loaded.
- [x] **Superseded (2026-09-16): weft-sa is not being built.** Before writing the
      loader, the premise was retested — sixteen SkyLight routes for moving a
      window and for sticky, all refused from an ordinary connection, three of
      them returning `kCGErrorSuccess` and doing nothing (spikes/RESULTS.md §S8).
      But the *user gesture* is not refused: hold the window, press the bound
      "move a space" shortcut, let go, and the window travels. That is
      `WeftPlatform/DragMove.swift`, it needs Accessibility and nothing else, and
      it is verified moving a window three desktops and returning the user to
      where they started. So the Dock byte-pattern table — named in §11 as the
      largest ongoing maintenance cost in the project — is never written.
      - Cost: the screen visibly changes desktop twice per move. For
        `space move-window` that is the user's own command. For a rule's
        `space =`, which fires unprompted when an app opens, it is opt-in behind
        `[general] follow-space-rules`, off by default.
- [x] **Sticky: resolved as "macOS already does it" (2026-09-16).** Per window is
      impossible — the WindowServer takes the tag from an ordinary connection and
      drops it. Per *application* works with SIP on and persists: Dock → Options →
      All Desktops, confirmed taking a window from 1 desktop to 5. weft points at
      it rather than wrapping it, because driving another process's menu with
      synthetic clicks is a fragile way to deliver a one-click feature that
      already exists, and per-application is not what the `sticky` verb promises.
      Two earlier "it does not work" readings were both instrument error: a
      predicate that fails its own control, and an unbundled probe app that Dock
      had no bundle id to key the setting to.

## From OmniWM — read 2026-12-31

Its source and guides were read for ideas (GPL-2: ideas only, no code). Taken
already: WindowServer events, undo, scratchpads, the held switcher, making room
during a drag. Still worth having, best first:

- [ ] **Hold AXEnhancedUserInterface off for a whole glide.** weft turns it off
      and on around every step (`drainLive`), up to three extra round trips a
      frame for a Chromium or Electron window that has it on. OmniWM keeps it
      off until the motion ends and retries a restore that failed. Measure
      `ax.size` on such an app first.
- [ ] **A lone window that does not fill a wide display.** `single-window-width
      = 0.7`, centred, per display. One browser across 3840 points helps nobody.
- [ ] **Keys that go to the app.** A rule that hands chosen chords, or all of
      them, to one app while it has focus: a terminal's own ⌥H, a game, a VM.
- [ ] **Focus and move across the edge of a display.** `focus east` at the last
      tile going on to the next display, as an option.
- [ ] **Replaying recorded events in tests.** OmniWM feeds recorded event
      sequences back through its engine. weft's bugs live in the order events
      arrive in (§34's hidden-window clock), and that is what unit tests of pure
      parts do not reach.
- [ ] **Learned minimum sizes kept across restarts**, by app. weft learns each
      window's floor again every launch, one bad placement at a time; OmniWM
      ships a list.
- [ ] **One writer for the engine's state.** `Daemon.swift` is past 5,000 lines
      with state under several locks. OmniWM sends every change through one
      buffer and one commit. Worth doing in pieces, starting with focus.

Not worth taking: the bar, launcher, clipboard, terminal, themes and scripting.
They are most of its code and none of its tiling.

## Suggested order

**CI, then layout persistence.** CI first because every later change is safer
once `main` is verified continuously. Layout persistence second because the
engine restart is now a routine part of installing and updating — Setup
performs one itself — and a restart currently throws away a choice the user
deliberately made.
