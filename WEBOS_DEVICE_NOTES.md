# webOS Device Notes: Connecting, Installing, Logs, Gotchas, Magic Remote, Debugging, Playback

Practical notes from working on a real TV. Related docs: `BUILD_WEBOS.md` (manual build),
`WEBOS_CI.md` (CI and releases), `WEBOS_COMPAT_PATCHING.md` (the webOS 24 package).

Examples below use `$TV` for the TV's IP address and `<path-to-checkout>` for this repository's
location. Local values belong in `CLAUDE.local.md` (not committed).

## 1. Test TV

| Item | Value |
| --- | --- |
| Model | LG G4 (2024) |
| webOS | 9.2.0 (`ombre-okapi`), webOS 24 |
| Userland | 32-bit ARM (`lib32`) on an `aarch64` kernel |
| Access | Rooted with the webOS Homebrew Channel; root SSH on port 22 |
| Package to install | `com.edde746.plezy_<ver>_arm_webos24.ipk` (the webos26 one does not start) |

Developer Mode SSH (`prisoner@$TV -p 9922`) was refused on this TV; root SSH is what works.

## 2. Connecting

```bash
TV=<tv-ip>
ssh root@$TV                         # interactive
ssh -o BatchMode=yes root@$TV 'cmd'  # scripted; fails instead of prompting
```

The TV's OpenSSH prints a "not using a post-quantum key exchange" warning on every connection;
filter it out of scripted output with
`grep -v -i -E 'post-quantum|store now|upgraded'`.

Useful device facts:

```bash
ssh root@$TV 'cat /var/run/nyx/os_info.json; uname -m'
```

## 3. Where things are on the TV

| Path | Contents |
| --- | --- |
| `/media/developer/apps/usr/palm/applications/com.edde746.plezy/` | Installed app: `plezy`, `lib/`, `data/`, `appinfo.json` |
| `.../com.edde746.plezy/appdata/plezy_runtime.log` | **App log**, written by `lib/utils/app_logger.dart`; survives reinstalls |
| `<app dir>/appdata/flutter/` | App data redirected by `libwebos_compat32.so` (settings, databases, image cache); mode `0700`, since v2.26.0-webos.9 |
| `/media/developer/temp/plezy_appdata/` | The old app data folder (mode `0777`), moved to `appdata/flutter` on the first start of v2.26.0-webos.9 |
| `<app dir>/appdata/flutter/webos_sub_pref.json` | Remembered subtitle choice. Since the upstream batch 2 pick (2026-12-06) written here (the shim's redirected app data folder); the older `appdata/webos_sub_pref.json` is still read if the new one is missing |
| `<app dir>/appdata/native_player_mode`, `native_player_window` | Test overrides for the Dolby Vision player (section 12) |
| `<app dir>/appdata/flutter/com.edde746.plezy/shared_preferences.db` | Plezy's settings: one SQLite row holding a JSON object; edit it only while Plezy is closed |
| `/var/log/messages` | System log: compositor, remote input, the Flutter embedder's own lines; rotated often (`messages.0.gz` ...) |

Check the running process:

```bash
ssh root@$TV 'ps -eo pid,etime,args | grep "[c]om.edde746.plezy/plezy"'
```

## 4. Logs

### App log

```bash
ssh root@$TV 'tail -n 50 /media/developer/apps/usr/palm/applications/com.edde746.plezy/appdata/plezy_runtime.log'
```

Each launch starts with `Startup phase: phase=dart_main`. Lines tagged `[WebOS-Back]` and
`[WebOS-HWKey]` come from the webOS hooks in `lib/main.dart`. Playback lines:

| Tag | Meaning |
| --- | --- |
| `[WebOS-NDL] Opening ... isHls=false` | LG's player plays the file directly; `isHls=true` is the server's stream (`start.m3u8`) |
| `[WebOS-Feed] Opening ... (Dolby Vision profile N)` | The native player (section 12) |
| `[WebOS-NDL\|Feed] Video placement fit=.. zoom=.. video=.. view=.. src=.. dst=..` | Where the picture is placed (section 15) |
| `[WebOS-DirectStream] ...` | Unseekable detection and the switch to the server's stream (section 16) |
| `[WebOS-Sub] ...` | Subtitles the file reader cannot deliver, and the switch to burned ones (section 16) |
| `[WebOS-Audio] ...` | DTS/TrueHD sent to the server's stream, and audio track switches that reopen it (section 16) |
| `[WebOS-NDL] Playback error ... 100 Playing error` | LG's player gave up; the reason is in `/var/log/messages` (`starfish-media-pipeline`) |

### Native log (`plezy_native.log`)

The runner (`RedirectStderrToAppLog()` in `webos/runner/main.cc`) points the app's stderr at
`appdata/plezy_native.log`, next to `plezy_runtime.log`. Each launch starts with
`[runner] start pid=N`; above 4 MB at startup the file is moved to `plezy_native.log.1` (one previous
file kept). It holds the `[native-player]` lines of `webos_native_player` (with wall-clock time, to
match `plezy_runtime.log`), FFmpeg's own messages (HTTP and TLS errors among them) and anything else
native code prints to stderr. Not yet checked on a TV.

```bash
ssh root@$TV 'tail -n 100 /media/developer/apps/usr/palm/applications/com.edde746.plezy/appdata/plezy_native.log'
```

### System log (`/var/log/messages`)

Useful sources:

| Pattern | Meaning |
| --- | --- |
| `flutter embedder ... [com.edde746.plezy][<file>.cc(<line>)]` | LG's Flutter embedder for this app |
| `wayland_seat_inputs.cc(438)] OnKey(key=...)` | A key reached the app's window |
| `elinux_window_wayland.cc(191)] Set Wayland view : use_mouse_cursor:N` | Embedder startup settings |
| `lginput2 MRCU ... [KEY_OK] button press` | Magic Remote button, as read by the TV |
| `surface-manager LSM ... mouseEventCallback key= 272 x= .. y= ..` | Compositor received a left click at a screen position |
| `QPA_KEY_INPUT name= "Key_webOS_CursorShow"` / `CursorHide` | Pointer shown/hidden (key codes 1198 / 1199) |
| `video_player_webos VideoPlayerPlugin ... _WEBOS_ACCESS_POLICY_KEYS_BACK` | Back key policy, logged every 2 s while the app runs |

Example: everything the embedder logged since the last start of the app, grouped by source line:

```bash
ssh root@$TV 'n=$(grep -n "use_mouse_cursor" /var/log/messages | tail -1 | cut -d: -f1)
tail -n +$n /var/log/messages | grep "flutter embedder" | sed -E "s/.*\[com.edde746.plezy\]//; s/^(\[[^]]*\]).*/\1/" | sort | uniq -c | sort -rn'
```

## 5. Installing and launching through Glasshouse

Glasshouse ([rorygallagher2024/glasshouse](https://github.com/rorygallagher2024/glasshouse)) runs on
the TV at `http://$TV:8080/`. Uploads need `apps.sideload: true` in its `config.json` (enabled on the
test TV).

```bash
GH=http://$TV:8080
IPK=dist/com.edde746.plezy_2.26.0_arm_webos24.ipk

# 1. Upload; the job goes to "verifying", then "awaiting-confirm"
curl -sS -X POST -H 'Content-Type: application/octet-stream' --data-binary @"$IPK" $GH/api/apps/install/upload

# 2. Read the preview: preview.direction is new/update/same, plus rootRequired, storeInstalled
curl -sS $GH/api/apps/install/status

# 3. Confirm with the jobId from the status, without root
curl -sS -X POST -H 'Content-Type: application/json' -d '{"jobId":"<jobId>","elevate":false}' $GH/api/apps/install/confirm

# 4. Poll status until state is "installed" (or "error")

# 5. Launch
curl -sS -X POST -H 'Content-Type: application/json' -d '{"action":"launchApp","value":"com.edde746.plezy"}' $GH/api/control
```

A same-version reinstall works (`direction: same`). Installing replaces a running app; launch it
again afterwards. Launching also works without Glasshouse, with `luna-send` over SSH (section 11).

Glasshouse can also subscribe to a Homebrew Channel repository, for example
`https://github.com/alcroito/plezy/releases/latest/download/plezy-webos24.repo.json`
(see `WEBOS_CI.md`; the old `plezy-webos6-24.repo.json` name still works as an alias). After a catalog changes, refresh or re-add it; Glasshouse caches catalogs.

To install a published release instead of a local build, download its IPK and check it against the
release's manifest before uploading:

```bash
gh release download <tag> -R alcroito/plezy -p '*_arm_webos24.ipk' -p 'plezy-webos24.manifest.json'
python3 -c 'import json;print(json.load(open("plezy-webos24.manifest.json"))["ipkHash"]["sha256"])'
shasum -a 256 com.edde746.plezy_*_arm_webos24.ipk   # must match, then upload as in step 1
```

To check an IPK the way Glasshouse will, with a local Glasshouse checkout:

```bash
node -e 'require("./server/lib/installer.js").inspectIpk(process.argv[1], (e, i) => console.log(e || i))' my.ipk
```

## 6. Build-and-reinstall loop (OrbStack)

The OrbStack VM `ubuntu` (x86_64, Ubuntu 26.04) has the toolchain and sees the Mac checkout at the
same path.

```bash
orb -m ubuntu bash -lc 'export PATH=$HOME/bin:$PATH
  cd <path-to-checkout>
  scripts/webos/ci/build.sh > /tmp/b.log 2>&1; echo rc=$?'
# then install dist/*_arm_webos24.ipk with the Glasshouse steps above
```

An incremental build takes about 2 minutes when Dart code changed, about 15 s when only the runner
changed. `~/bin/tar` in the VM is the Ubuntu 24.04 tar (see gotchas).

## 7. Gotchas

- **`luna-send` exits when its stdin ends.** `ssh root@$TV 'luna-send ...'` gives it an empty,
  closed stdin, so it often exits at once with code 0 and no output, before the reply arrives (fast
  services sometimes win the race). Keep stdin open with `sleep N | luna-send -n 1 -w <ms> ...` or
  use `ssh -tt`; `-w` makes a hung service time out. See section 11, "Without Glasshouse".
- **BusyBox on the TV.** `grep --line-buffered` and `sed -u` do not exist; a live `tail -F | grep`
  pipeline fails. Read `/var/log/messages` after the fact instead; it rotates every few minutes
  under load, so check soon.
- **zsh does not split words.** `ssh $t` with `t="root@host -p 22"` passes one argument
  ("hostname contains invalid characters"). Use an array or a function with `"$@"`.
- **zsh aborts on an unmatched glob.** `rm -f *.ipk` in an empty directory fails with "no matches
  found" and stops a `&&` chain, so later steps in the same command silently do not run (variables
  set later in the chain stay empty). Run multi-step scripts with `bash -c '...'`, or use `./*.ipk`
  inside bash.
- **macOS `ar`** cannot read GNU-style `ar` archives (member names ending in `/`), which
  `build_32bit_ipk.sh` produces with `ar r`. Glasshouse and the TV accept them.
- **Glasshouse refuses GNU tar extensions.** Long paths (over 100 characters) in GNU format
  (`@LongLink`) are rejected as "uses a file format this installer does not read". Pack with
  `tar --format=ustar`; `build_32bit_ipk.sh` does.
- **Glasshouse catalogs need the manifest inline** in each package entry; an entry with only
  `manifestUrl` shows as 0 apps.
- **OrbStack VM and GNU tar.** Ubuntu 26.04's `tar 1.35+dfsg-4ubuntu0.4` fails with "Function not
  implemented" when extracting into subdirectories (likely the `openat2` call from the
  CVE-2025-45582 fix; not confirmed). Workarounds: `bsdtar`, or the Ubuntu 24.04 `tar` binary in
  `~/bin`. The LG NDK installer calls `tar` as root, so it needed a copy patched to use `bsdtar`.
- **ares and Node.** `@webos-tools/cli` 3.2.6 requires Node.js 20 or later (LG's guide says 14-16).
- **LG NDK installer license.** `-y` accepts LG's SDK license agreement.
- **Pushing workflow files.** GitHub rejects pushes that change `.github/workflows/` from an OAuth
  token without the `workflow` scope; pushing over SSH works.
- **`gh auth refresh` is interactive** (one-time code plus browser); run it in a normal terminal.
- **Release asset caching.** After replacing a release asset, `releases/latest/download/...` can
  serve the old file for a short time.
- **Same version, no update.** Rebuilding without changing the version in `pubspec.yaml` gives a new
  IPK hash but the same version, so the Homebrew Channel offers no update.
- **Back key on the home screen.** When the app cannot handle Back itself it sets
  `_WEBOS_ACCESS_POLICY_KEYS_BACK` to false, so webOS takes Back and sends the app to the
  background. The app log then shows `reason: resume` on return.

## 8. Magic Remote pointer: root cause and fix

**Symptom.** On webOS 24 (G4), D-pad navigation worked but Magic Remote pointer clicks did nothing,
wherever you clicked. LG's stock `flutter-webos create` template app behaves the same way on this
TV, so this is not specific to Plezy.

### Root cause (LG embedder, verified on the TV)

LG's embedder (`libflutter_webos_media.so`, derived from Sony's `flutter-embedded-linux`; no source
is published) binds every `wl_seat` and creates a `wl_pointer`, `wl_touch` and `wl_keyboard` on
each. It attaches touch and keyboard listeners on every seat, but
`WaylandSeatInputs::AddPointer(wl_pointer*)` attaches the pointer listener only when the pointer
belongs to `ELinuxWindowWayland::GetDefaultSeatInfo()`. That function returns the seat named
`default`, or the first seat when none has that name. LSM on webOS 24 (Qt 5.12.4) sends no
`wl_seat.name` events, so the "default" seat is simply the first one bound.

The compositor delivers Magic Remote pointer events on that device's own seat (one of four `wl_seat`
globals on this TV), not on the first one. Those events go to a `wl_pointer` without a listener.
libwayland drops them silently, and its debug trace does not print events for objects without a
listener, so the trace shows no pointer events at all.

Found by disassembling `AddPointer` and `GetDefaultSeatInfo` (see "Reading LG's binaries" below).

### Fix (runner, no change to LG's binaries)

`webos/runner/webos_pointer_seats.cc` defines two libwayland-client functions in the runner
executable, and `webos/runner/user_build.cmake` exports them
(`-Wl,--export-dynamic-symbol=...`). Because the executable comes first in symbol lookup, the
embedder's calls reach these instead of libwayland-client's.

`wl_proxy_add_listener` (the seat fix):

- It records every `wl_seat` the embedder attaches a listener to.
- When the embedder attaches its pointer listener (once, to the default seat's pointer), it leaves
  that `wl_pointer` without a listener, creates its own `wl_pointer` on every recorded seat, and
  attaches the embedder's listener and data to each. Every seat delivers pointer events, none twice.
- Seats bound later get a pointer immediately. If the embedder attaches a different listener or
  data (window recreated), the old pointers are released and new ones created.
- Everything else is forwarded to the real function (`dlsym(RTLD_NEXT, ...)`).

`wl_proxy_marshal_flags` (drops `wl_pointer.set_cursor`):

- On pointer enter the embedder sends `wl_pointer.set_cursor` with its own cursor surface, even with
  `use_mouse_cursor` off (embedder log `wayland_cursor.cc ... setDefaultCursor`). LSM then logs
  `WebOSSurfaceItem::setCursorSurface` and draws the app's surface instead of the system cursor.
  The override drops that request, so the TV's own cursor stays. Plezy cannot change the cursor
  shape as a result.
- All other requests are forwarded to the next `wl_proxy_marshal_flags` (the webOS 24 shim's, then
  libwayland's). The variadic arguments are read back using the request's signature from the
  proxy's `wl_interface` (each argument fits a `uintptr_t`) and passed on explicitly.
- Dropping `set_cursor` is not needed for performance (the cursor lag in section 9 had another
  cause); it is kept so the TV's own cursor stays, following Kodi's webOS port.
- Side effect: to hide the pointer (`SystemMouseCursors.none`) the embedder shows a 1x1 surface
  (`wayland_cursor.cc ... hide cursor but can receive pointer event`). Probably because `set_cursor`
  was dropped, LSM maps it as a window (`onSurfaceMapped ... surfaceItem_default`), minimizes Plezy
  and opens the home screen. Seen when starting playback by click after the settings button.
  Use `hiddenMouseCursor` (`lib/utils/hidden_mouse_cursor.dart`), which never hides it on webOS.

Verified on the G4 (webOS 24 package):

- Clicks injected through Glasshouse arrive in Flutter as `PointerDownEvent`/`PointerUpEvent`
  (kind `mouse`); manual hover and clicks with the Magic Remote worked.
- Positions are correct: Flutter receives screen coordinates x 1.5 (its 2880x1620 view at device
  pixel ratio 1.5), for example LSM `554,76` -> Flutter `831,114`, `1424,1062` -> `2136,1593`. LSM's
  `geometry=-480,-270 2880x1620` is the item before its scale transform.
- The Magic Remote and Glasshouse's network input use different seats, each with its own position.
  Both now reach Flutter as device 0, so using both at once makes the pointer jump between them.

Not tested: the webos26 package (no webOS 26 TV available). Known limitation: if the compositor
removes a seat at runtime, the recorded seat is stale; it is only used again if the embedder attaches
a new pointer listener.

### Ruled out on the way

- **Plezy's Dart code.** The cursor "parking" in `lib/main.dart` (`_clearFrozenWebosMouseHover`)
  only sends a synthetic `PointerRemovedEvent` on key presses. The stock template fails the same way.
- **`use_mouse_cursor`.** LG's runner template hard-codes `UseMouseCursor()` to `false`
  (`runner_base/flutter_embedder_options.h`). Setting `vp.use_mouse_cursor = true` changed nothing;
  in Sony-derived embedders it only controls the cursor image. Kodi's webOS port notes that
  `wl_pointer.set_cursor` "completely breaks pointer input" on webOS; leave it off.
- **The 1.5x scale.** With `force_scale_factor` the surface is 2880x1620 and LSM places its item at
  `-480,-270` (centered on the 1920x1080 output). With the scale disabled (1920x1080 at `0,0`) clicks
  still did not arrive.
- **The webOS 24 compat shim.** It wraps `wl_proxy_marshal_flags` (version clamp for webOS 23) but
  does not touch events; the unpatched template showed the same behavior.
- **Window properties, `wl_starfish_pointer`, `wl_webos_xinput`.** LG's SDL2 sets more shell surface
  properties (`_WEBOS_WINDOW_TYPE`, `title`, `cursor_fps`, ...) and binds `wl_starfish_pointer`, but
  neither gates pointer delivery: `wl_starfish_pointer` only carries Magic Remote standby-timer and
  cursor-position requests, and LSM's `WebOSSurfaceItem::mousePressEvent` has no property check.

### Evidence trail (for similar problems)

- LSM logs every click (`surface-manager LSM ... mouseEventCallback key= 272 x= .. y= ..`) but not
  which surface got it; the same lines appear for web apps.
- Each click produced one `wl_touch.cancel()` on the Magic Remote's seat. That comes from LSM's
  `WebOSSurfaceItem::mouseUngrabEvent` (open source in webOS OSE `luna-surfacemanager`): Qt 5 ungrabs
  the item after the release, which proves the click reached Plezy's surface item in the compositor.
- LSM's `mousePressEvent` and Qt's `QWaylandPointer::sendButton`/`sendEnter` on the TV match
  upstream: they send to every `wl_pointer` the focused client created on that seat. That pointed at
  the client side.
- The cursor show/hide keys (1198/1199) do reach the app as `wl_keyboard.key` on a device seat.

## 9. Cursor lag: TV graphics engine failure (fixed by a reboot)

**Symptom.** Showing the Magic Remote cursor (one wheel tick) made everything lag, key presses
included, until the cursor hid; it repeated on the next wheel tick. After a full reboot of the TV
the pointer works without lag.

**Likely cause:** the TV's 2D graphics engine had failed at the kernel level. Found in a separate
session investigating broken screenshots: `dmesg` had 304 `gfx sync timeout` errors and
`crtical error !! GFX recovery failed !!` (LG's spelling), from the capture service, `gal_renderd`
and `surface-manager`, which also logged `gfx_draw_manual_blend: wait gfx sync error`. The capture
service hung on every request. After a full reboot `dmesg` had no such errors, and both screenshots
and the cursor worked again. The kernel log from the lag sessions was already rotated away, so the
link is inferred from matching symptoms, not proven, and what broke the engine is unknown.

**What was measured during the lag (it matches a compositor waiting on the graphics engine):**

- The compositor (`surface-manager`, LSM) stalled. Its input thread logged each key on time
  (`IM IM_KEY_INPUT`), but its main thread processed them (`QPA_KEY_INPUT`) seconds later, in
  batches. Frame callbacks to the app came only every ~1.7 s or ~5.2 s (LSM's own timestamps in
  `wl_callback.done`), then everything recovered.
- During the stall LSM used no CPU and was in state `S` (not `D`), with near-zero swap-in and I/O
  wait: waiting on a timeout, consistent with the `gfx sync` waits.
- It only happened while the cursor was shown. That drawing the cursor uses the failing 2D engine
  (a blend, matching `gfx_draw_manual_blend`) is an assumption, not verified.
- It did not depend on Plezy: a scripted reproduction (section 11) stalled with Plezy with and
  without the pointer fix, with the 1.5x scale off, and with the Homebrew Channel web app in front
  and Plezy closed (key delays up to 3.8-4.9 s).
- Ruled out at the time: `wl_pointer.set_cursor`, the 1.5x scale, Plezy's Dart UI thread (at most
  ~18% of a core), memory and swap, and anything injected into `surface-manager` (only LG's own
  `LD_PRELOAD=/usr/lib/libsystrim.so.3`).

**If it comes back:** reboot fully (`reboot` as root, or unplug for 30 s; standby does not reset the
driver), and check `dmesg | grep "gfx sync timeout"` soon after the lag starts to see what triggered
it. Screenshots hanging (`com.webos.service.capture` not replying) are an early sign.

## 10. Memory on the TV

The G4 has about 2 GB of RAM and 600 MB of swap. With Plezy running, free memory was 30-50 MB and
swap 450-550 MB used.

- **Plezy's image cache.** `_installWebosBackAndNavigationHooks` in `lib/main.dart` raises Flutter's
  image cache to 2500 images and 250 MB (Flutter's defaults: 1000 and 100 MB; set in the port's first
  commit `5a51420b2`). Decoded images live in GPU memory: the Mali driver showed one context of
  ~258 MB for Plezy once the cache was full, mapped as file-backed memory (`RssFile` ~310 MB of a
  ~400 MB RSS). GPU memory cannot be swapped, so it pushes other processes into swap. A 100 MB cap
  was tried during the cursor lag (section 9) and did not change it; the cap is unchanged.
- **Media pipeline left running.** A click that opened playback, followed by Back while the video was
  still opening (`[WebOS-NDL] Opening` then `Created textureId` after the Back key, no close logged),
  left a `starfish-media-pipeline` process running until Plezy exited. Not investigated further.

## 11. Debugging techniques

### Wayland protocol trace

LG's libwayland-client writes the `WAYLAND_DEBUG` trace to a file, not stderr: `/tmp/wayland_<name>_<pid>.log`
on the TV, or the path in `WAYLAND_DEBUG_PATH`. Apps launched by the system cannot be given
environment variables, so set it at the top of `main()` in `webos/runner/main.cc` (TEMP, do not
commit; it writes every frame callback):

```cpp
setenv("WAYLAND_DEBUG", "client", 1);
```

Summarize the trace by message type:

```bash
ssh root@$TV 'f=$(ls -t /tmp/wayland_plezy_*.log | head -1)
sed -E "s/^\[[^]]*\]\[pid:[0-9]+\]\[tid:[^]]*\] *//" $f |
  grep -oE "^(-> )?[a-z_]+@[0-9]+\.[a-z_]+" | sed -E "s/@[0-9]+//" | sort | uniq -c | sort -rn'
```

Events for objects without a listener are not printed. The file name uses the process name
(`plezy`), so Plezy and LG's template app (also named `plezy` in tests) share the pattern.

Reading frame timing from the trace: `wl_callback.done(<ms>)` carries the compositor's timestamp.
LG's embedder dispatches frame callbacks on its raster thread's queue, which it only reads when it
renders the next frame, so the trace's own time for a `done` can be much later than the compositor
sent it. Compare the `done` arguments, not the trace times. The embedder also commits a new frame
after about 1 s without a frame callback.

### Injecting pointer input through Glasshouse

Glasshouse exposes the TV's network-input pointer (the phone-remote path), which the compositor
handles like the Magic Remote. It needs `pointer.enabled` and `allowControl` in Glasshouse's config.

```bash
GH=http://$TV:8080
curl -X POST -H 'Content-Type: application/json' -d '{"move":[{"dx":-30,"dy":-15}]}' $GH/api/pointer
curl -X POST -H 'Content-Type: application/json' -d '{"click":true}' $GH/api/pointer
```

Moves are relative, so the absolute position is unknown; read it from the LSM log line
`mouseEventCallback key= 272 x= .. y= ..`. Body fields: `move` (up to 120 `{dx, dy, down}`), `click`,
`down`, `up`, `scroll`. A `scroll` shows the cursor like a wheel tick.

Remote keys (what the Glasshouse web UI's D-pad sends):

```bash
curl -X POST -H 'Content-Type: application/json' -d '{"action":"rcu","value":"right"}' $GH/api/control
```

Values include `up`, `down`, `left`, `right`, `ok`, `back`, `home`, `settings`.

### Scripted reproduction of the cursor lag

1. Three `rcu` `right` presses about 0.8 s apart (baseline).
2. One pointer `scroll` and a few small `move`s (cursor shows).
3. Five `right` presses, wait 15 s, three `left` presses.

Then measure the stall from LSM's log, which works for any app in front: for each key press, the
time from `IM IM_KEY_INPUT {..."key_code":106,"key_value":1...}` (input thread) to the next
`QPA_KEY_INPUT name= "Right" , state= "pressed"` (main thread). It is 0.00 s normally and 1-5 s during
a stall. With a Wayland trace, gaps over 0.5 s between consecutive `wl_callback.done` timestamps
while the app is committing frames show the same stall.

The TV's clock can be off from the Mac's (43 s here): take start times from `ssh root@$TV date -u`.
The log rotates every few minutes; read `/var/log/messages.0.gz` too.

### CPU, memory and GPU measurements

- Per-thread CPU of the app: ticks (1/100 s) in `/proc/<pid>/task/*/stat` fields 14+15, with names in
  `comm` (`io.flutter.ui` is Dart, `io.flutter.rast*` the raster thread).
- `ps ... | grep "[c]om.edde746.plezy/plezy"` finds the app; `pgrep -f` also matches the SSH shell
  running the command.
- GPU memory per Mali context, in 4 KB pages: `/sys/kernel/debug/mali0/gpu_memory`; contexts are
  listed by PID in `/sys/kernel/debug/mali0/ctx/`. The utilization counters there read 0.
- Swap and I/O wait: `vmstat 1`; process state and swap: `/proc/<pid>/stat` field 3,
  `/proc/<pid>/status` `VmSwap`, `RssFile`.

### The app jail

Native apps run in a jail (`/var/palm/jail/<app-id>/`). Its `tmp` is the TV's `/tmp`. The app's
stderr is not logged anywhere by default. The app runs as an unprivileged user (uid 5546 here).

### Reading LG's binaries

- LG's embedder libraries in `webos/flutter/ephemeral/` keep C++ symbols and source paths
  (`/root/flutter-embedded-linux/src/...`), so `strings` and symbol tables show class and method
  names (`WebOSSystemPlugin`, `WebOSInputManager`, `WaylandSeatInputs`, ...).
- Disassemble 32-bit ARM code on macOS with Xcode's `llvm-objdump`:

  ```bash
  OD=$(xcrun --find llvm-objdump)
  $OD -T --demangle lib.so | grep 'Class::method'          # find the address and size
  $OD -d --triple=thumbv7-linux-gnueabihf --demangle --start-address=0x... --stop-address=0x... lib.so
  ```

- The compositor is `surface-manager` (LSM): `/usr/lib/libWebOSCoreCompositor.so`,
  `/usr/lib/libQt5WaylandCompositor.so.5.12.4`, plugins in `/usr/lib/plugins/compositor*`, QML in
  `/usr/lib/qml/WebOSCompositor` and `WebOSCompositorBase`. webOS OSE's open source versions are close:
  `webosose/luna-surfacemanager`, and the protocol XML files in `webosose/webos-wayland-extensions`.
- LG's SDL2 (`/usr/lib/libSDL2-2.0.so.0`) is a working reference for what a native webOS client does.
- Kodi's webOS windowing code (`xbmc/windowing/wayland/*WebOS*` in `xbmc/xbmc`) is another reference.

### Testing LG's stock template

To check whether a problem is Plezy's or LG's, build a stock app in the VM, outside this checkout:

```bash
flutter-webos create --platforms webos --project-name plezy --org com.edde746 -e plezy
```

Project name `plezy` and app id `com.edde746.plezy` (set in `webos/meta/appinfo.json`) let
`scripts/webos/build_32bit_ipk.sh` patch it unchanged: copy that script and `env.sh` into the test
project's `scripts/webos/`, run `flutter-webos build webos --release`, then the script. Installing it
replaces Plezy on the TV (version `1.0.0`, Glasshouse shows `direction: down`); reinstall Plezy after.

### The server side

When playback fails, compare the TV's log with the server's. The TV's clock can be about a minute
behind the server's; line up events, not times. For an ether server (Plex-compatible), `docker logs
--since 30m <container>` shows, per play: `playback delivery decision` (direct play or transcode and
why), `transcode session starting`, one `ffmpeg started` per HLS quality level requested,
`player stopped` and `closing idle session`. A session that stops getting requests and is closed
as idle means the TV's player stopped asking, not that the server failed. Host, container and log
file locations are in `CLAUDE.local.md`.

LG's own reason for a playback error is in `/var/log/messages`:

```bash
ssh root@$TV 'zcat /var/log/messages.*.gz | cat - /var/log/messages | grep starfish-media-pipeline | grep -E "GST_MESSAGE_ERROR|NL_MEDIA_INFO" | tail'
```

`NL_MEDIA_INFO` shows the container, video codec and resolution at the time and `errorCode`. The log
rotates every few minutes, so read it soon after the failure.

### Without Glasshouse: luna-send and the network-input socket

All verified over root SSH on the G4. `luna-send` needs an open stdin (gotcha in section 7):

```bash
L() { ssh root@$TV "sleep 15 | luna-send -n 1 -w 10000 $1 '$2'"; }
```

Screenshot (the TV's cursor is not in the image; without `width`/`height` it is 960x540):

```bash
L luna://com.webos.service.capture/executeOneShot \
  '{"path":"/tmp/shot.png","method":"DISPLAY","format":"PNG","width":1920,"height":1080}'
scp root@$TV:/tmp/shot.png .
```

Launch an app and check which one is in front:

```bash
L luna://com.webos.service.applicationmanager/launch '{"id":"com.edde746.plezy"}'
L luna://com.webos.service.applicationmanager/getForegroundAppInfo '{}'
```

Keys and pointer go through the network-input socket that Glasshouse also uses.
`luna://com.webos.service.networkinput/getPointerInputSocket` returns its path
(`/tmp/netinput.pointer.sock`, root only). Each command is the phone-remote protocol text ending in a
blank line, prefixed with its length as a 32-bit big-endian integer. Python 3 is on the TV; copy this
to `/tmp/netinput.py` (gone after a reboot):

```python
# Usage: python3 netinput.py 'type:button\nname:RIGHT' sleep:1 'type:move\ndx:20\ndy:10\ndown:0'
import socket, struct, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect("/tmp/netinput.pointer.sock")
for arg in sys.argv[1:]:
    if arg.startswith("sleep:"):
        time.sleep(float(arg[6:])); continue
    body = (arg.replace("\\n", "\n") + "\n\n").encode()
    s.sendall(struct.pack(">I", len(body)) + body)
time.sleep(0.2)
s.close()
```

| Command | Arrives as (LSM log) |
| --- | --- |
| `type:button\nname:RIGHT` | `key_code 106` press and release from "Smart Remote RCU Input" |
| `type:move\ndx:20\ndy:10\ndown:0` | pointer move from "LGE Smart Remote - TouchPad"; shows the cursor |
| `type:click` | `mouseEventCallback key= 272` at the cursor position |
| `type:scroll\ndx:0\ndy:-1` | a wheel event |

Only `RIGHT` was tried as a button name; other names presumably follow the same protocol (`LEFT`,
`UP`, `DOWN`, `ENTER`, `BACK`, ...), not verified.

The screenshot hangs with no reply if the capture service is stuck, as during the graphics engine
failure in section 9; that is a TV problem, not `luna-send`.

## 12. Dolby Vision on webOS 24: why Plezy plays the HDR10 layer

**Symptom.** On the test TV (webOS 9.2.0), a Dolby Vision profile 8 file plays in HDR10 in Plezy,
while plx-native plays the same title in Dolby Vision. The file was a 2160p AMZN WEB-DL MKV (HEVC,
Dolby Vision profile 8 with an HDR10 base layer, HDR10+), served by an ether (Plex-compatible)
server. Plezy's log shows a direct play (`[WebOS-NDL] Opening ... isHls=false`), with no 702 error
and no switch to HLS.

**Cause (from plx-native's firmware analysis, not measured with Plezy).** Plezy hands the file URL to
LG's player (`NDL_MediaLoadWithOption`), so the TV's own GStreamer demuxers read the file. LG's
`matroskademux` recognizes the Dolby Vision configuration (`dvcC`/`dvvC`) only from webOS 10.3; on
9.2.4 it skips it, so an MKV plays its HDR10 base layer. The TV's `qtdemux` (MP4) carries Dolby
Vision on webOS 24, except Profile 7. Sources: plx-native `docs/uri-mode.md` ("Dolby Vision on the
load") and `matroska_dolby_vision_for()` in `rust-modules/os/src/devcaps.rs`.

**How plx-native does it.** It demuxes with FFmpeg and feeds the elementary streams to LG's pipeline
(`BUFFERSTREAM` load), adding `option.externalStreamingInfo.contents.DolbyHdrInfo`
(`{"trackType":"single","encryptionType":"clear","profileId":8}`), which makes the pipeline enable
Dolby Vision. It also converts Profile 7 (UHD Blu-ray dual layer) to 8.1 while feeding, like
`dovi_tool -m 2`. See plx-native `docs/dolby-vision.md`.

**Not a fix.** Adding `DolbyHdrInfo` to Plezy's URL load: in URL mode the node only labels the
stream; plx-native saw a TV switch into Dolby Vision mode over an HDR10 decode.

**Options, none tested:**

1. **Serve MP4 instead of MKV** (LG's MP4 reader handles Dolby Vision on webOS 24). Quick check:
   `ffmpeg -i in.mkv -map 0 -c copy -strict unofficial out.mp4`, add it to a Plex library, direct-play
   it in Plezy and look for the Dolby Vision badge.
2. **Request the server's HLS/DASH (fragmented MP4) for Dolby Vision MKVs on webOS before 10.3.**
   Plezy already has the code path: the 702 fallback,
   `WebosDirectStreamFallbackRegistry.obtainDirectStreamUrl()`. Unknown whether LG's adaptive player
   on webOS 24 shows Dolby Vision from such a stream.
3. **Remux on the TV** to fragmented MP4 in a local process and play `http://127.0.0.1/...`. Seeking
   means restarting the remux.
4. **Feed the stream like plx-native**: implemented with the `webos_native_player` plugin (FFmpeg
   demuxes, LG's pipeline decodes); see "Option 4 as implemented" below.
5. **webOS 26 update**: its MKV reader handles Dolby Vision (Profile 7 still plays as HDR10).

### Option 4 as implemented

The VM host test (`scripts/webos/native_player_host_test.sh`, 14 cases) checks the plugin against a
fake `libplayerAPIs.so.1` (Load payload, fed streams, seeking).

**Verified on the test TV (G4, webOS 9.2, `v2.26.0-webos.8`, 2026-11-23):** Ride or Die S01E07
(Dolby Vision profile 8.1 MKV, 3840x2160 23.976 fps, E-AC-3 Atmos) from ether plays through the
plugin; LG's pipeline reports `hdrType: DolbyVision` and the TV switches to Dolby Vision. Audio is
fed as is, no feed retries, 12-37 Mbit/s fed. A 110-minute title resumed at 75:22 anchored on the
keyframe at 75:20.75 and played. ether sent `DOVIProfile` for both titles. Not yet tested on the TV:
seeking, audio switching, next episode, profiles 5 and 7, the fallback (review doc section D).

**Video window coordinates (verified on the TV):** `setExportedWindow`'s `dstRect` is in the app
surface's physical coordinates, not the panel's: Plezy's Flutter view is 2880x1620 physical
(1920x1080 logical at the runner's 1.5x), and the compositor stretches it over the 4K panel.
Results with the `appdata/native_player_window` override (`WxH`):

| Space | Result on the G4 |
| --- | --- |
| 1920x1080 (upstream default, correct on webOS 6 C1) | Picture in the top-left quarter |
| 3840x2160 and 4320x2430 | Picture larger than the screen: black bar at the top, bottom cut off |
| 3840x1920 | Bars at the top and on the left |
| 2880x1620 | Full screen (top and bottom bars are letterboxing inside the video), same as plx-native |

`PlayerWebos._feedScreenSize()` uses the view's physical size; the plugin fits the picture into it
with the video's aspect ratio. `srcRect` stays the decoded size (3840x2160) and the video plane is
scaled by the display hardware, so the picture is not reduced to the UI resolution (standard webOS
plane behaviour; not measured). Log: `[WebOS-Feed] Video window space 2880x1620 (view physical
size)`. The plugin's Dart `debugPrint` lines do not reach `plezy_native.log`; log from Plezy
(`appLogger`) or from C++.

- **Selection** (`lib/mpv/player/platform/player_webos.dart`, `WebosFeedMode`): `PlayerWebos` opens
  a direct-play video (not HLS, not live, not audio-only) through the plugin when the server's media
  info reports Dolby Vision profile 5, 7 or 8 (`displayCriteria.doviProfile`), or when the audio
  track it starts with is DTS or TrueHD (the plugin converts it to E-AC-3 5.1). Everything else uses
  LG's player (NDL). Before 2026-12-25 DTS and TrueHD on Plex always used the server's Direct Stream.
  The DTS route is covered by unit tests only, not yet played on a TV. The G4 lists `dts_audiodec=290`
  in `/etc/gst/gstcool.conf` and DTS (6 channels) in umediaserver's codec table, no TrueHD; whether
  LG's player then plays DTS in MKV is not tested.
- **Mode file**: `appdata/native_player_mode` next to `plezy_runtime.log`, read at each open.
  `off`: never use the plugin. `hdr`: Dolby Vision plus any HDR, a fallback for metadata without the
  Dolby Vision fields (see the ether notes below for when that can happen). `all`: every direct-play video. Anything else, or no
  file: Dolby Vision, and DTS / TrueHD audio.

  ```bash
  APP=/media/developer/apps/usr/palm/applications/com.edde746.plezy
  ssh root@$TV "echo hdr > $APP/appdata/native_player_mode"
  ```
- **Fallback**: if the plugin fails to open, or reports an error later, the same file reopens with
  LG's player at the current position, and that URI stays on LG's player for the session's later
  opens. With DTS or TrueHD audio on Plex it reopens as a Direct Stream instead (also with mode `off`).
  Not for Dolby Vision profile 5: LG's player would show it with wrong colours, so playback
  ends with the plugin's error instead (`not falling back` in the log). `setHdrInfo` is not sent
  when Dolby Vision is declared (as plx-native); the knob `hdr_info_dv=1` in the app's
  `/tmp/webos_native_player.conf` sends it. Review and fixes: `WEBOS_DOLBY_VISION_REVIEW.md`. If `libplayerAPIs.so.1` cannot be loaded the error is `player_unavailable`.
- **Subtitles** still come from Plezy's own engine (`webos_subtitle_engine.dart`), not the plugin's.
  Audio tracks are selected by the server's stream `index`, which equals FFmpeg's stream index.
- **Logs**, `plezy_runtime.log` (`[WebOS-Feed]`):
  - `Opening sourceId=N (<reason>)`: which player was chosen and why; `Open failed (<code>)` and
    `Falling back to the TV player` when the plugin did not start.
  - `Initialized`: codec, size, audio track, duration. `Playing: {...}`: the plugin's info map when
    the TV first reports `hdrType` (look for `DolbyVision`) and when it changes.
  - `Status pos= buffered= playing= speed= leadMs= feedRetries= videoKbps= hdrType= audio=` every
    30 s; the same line plus the info map as `Completed`, `Failed` (then `reopening with the TV
    player`) and `Closing`. A stall shows as `pos` standing still with `leadMs` growing, a slow
    source as `buffered` close to `pos`.
  - `Seek <from>ms -> <to>ms`, `Audio track <id> -> stream #N`, `Speed <rate>`.
- **Logs**, `plezy_native.log` (`[native-player]`, section 4): the Load payload, the Dolby Vision
  decision (`dolby vision profile ... -> declared` / `converted to 8.1`), `setHdrInfo`, the audio
  path, every event from LG's pipeline (`event type=N`; type 4 carries `hdrType`, type 18 errors),
  `anchored at` after seeks, `lead:` every 5 s, feed retries and drops, and `error <code>`.
  FFmpeg's own errors (for example TLS handshake failures) are in the same file. Neither file shows
  audio/video sync: LG's pipeline does not report it, so sync has to be judged on screen.
- **Known unknowns**: after profile 7 conversion the RPU extension blocks come out in a different
  order than `dovi_tool -m 2` writes them (content identical); whether LG's decoder cares is not
  known. No profile 7 FEL sample was tested. TLS certificates are not verified for https sources.

**ether specifics** (ether sources, checked 2026-11-22):

- Plezy matches ether's `htpc` client profile (Dolby Vision 5/7/8, Matroska allowed), so ether
  offers direct play. Plezy on webOS reports `X-Plex-Product: Plezy`, `X-Plex-Platform: Linux`, the
  same as desktop Linux Plezy.
- An owner override (`clients.overrides`: `product: "Plezy"`, `platform: "Linux"`, `containers`
  without `mkv`, `dolbyVisionProfiles: [5, 8]`, `dolbyVision: true`) makes `Decide()` refuse MKV
  direct play and copy the video into HLS/DASH fragmented MP4. The copy keeps Dolby Vision (`hvc1`
  tag plus a `dvcC` box via `-strict unofficial`, `internal/transcode/args.go`).
- That override alone changes nothing for Plezy on webOS: Plezy reads `/library/metadata` and
  direct-plays the part URL without calling `/video/:/transcode/universal/decision`, where the
  capability rules apply. Plezy would have to request the HLS stream itself (option 2).
- ether's progressive HTTP output is always Matroska (`outputContainer()`), so there is no
  progressive MP4 remux.
- For profile 8, ether's HLS playlist declares plain `hvc1` and deliberately omits
  `SUPPLEMENTAL-CODECS` (`internal/transcode/hls_attributes.go`); LG's player would have to detect
  Dolby Vision from the `dvcC` box in the segments.
- ether's metadata for the Auto version omitted `DOVIPresent`/`DOVIProfile` on the one file checked
  on 2026-11-22. The ether code read on 2026-11-23 (v0.3.20) does set them, so this was probably an
  older ether build or an unprobed row:
  - `internal/frontends/plex/convert.go` sets `DOVIPresent`, `DOVIProfile`, the level, the BL
    compatibility ID and the BL/EL/RPU flags for every Dolby Vision stream in library metadata.
  - Before the probe, `internal/resolver/variants.go` estimates a profile from the release info: 7
    for remux or Blu-ray, 5 for Dolby Vision without HDR10, otherwise 8.
  - `internal/frontends/plex/playback.go` removes the fields only in transcode decisions (Dolby
    Vision stripped or video re-encoded), which Plezy's direct play does not use.
  - `internal/frontends/plex/plezy_first_play.go`: when Plezy re-reads the metadata at play time,
    ether waits up to 12 s for the probe and answers with the real streams.
  - The fields can still be missing for an unprobed file whose release info does not mark Dolby
    Vision, or when the probe takes longer than the wait. `native_player_mode` set to `hdr` covers
    those cases.
  - Not checked against the running server. To check a title:
    `curl -s "http://<ether>:32400/library/metadata/<ratingKey>?includeStreams=1&X-Plex-Token=<token>" | grep -o 'DOVI[A-Za-z]*="[^"]*"'`,
    or play it and look for `[WebOS-Feed] Opening ... (Dolby Vision profile N)` in
    `plezy_runtime.log`.

## 13. Keeping up with the port author's branch

GLNick deleted `webos-native-working` from `GLNick/plezy-webos`; the active branch is
`webos-2.26.0`. On 2026-11-22 its new commits were reviewed:

- **Picked** (app fixes, all apply cleanly): `4a4bbc0d3` (ASS `\t()`, baseline, DejaVu Serif fallback
  registered as "Times New Roman"), `2b0e1a692` (libass parity), `3d8c5c258` (parallel cues stay
  until `endMs`; hard-codes `isStandardLine = false`), and the `side_navigation_rail.dart` part of
  `63b3ba5e5` (hide the fullscreen toggle on TV).
- **Already ours:** five commits are copies of this fork's CI and docs commits.
- **Skipped** (CI): tag-only `v*` triggers (would fire on upstream version tags), deleting and
  recreating the release on re-runs (breaks `releases/latest` briefly; replaced here by in-place
  `gh release upload --clobber`), and release notes that tie the package choice to hardware year and
  claim webOS 23 support, which the firmware data contradicts (a 2023 model on webOS 26 has
  glibc 2.38; webOS 23 has glibc 2.31).

On 2026-12-06 `origin/webos` (`09f03068e`, 38 commits since the branch point) was reviewed; the
active work moved there from `webos-2.26.0`.

- **Picked** (with `-x`): the subtitle overlay phases 1-4 (`90fc477bd`, `04b2d6bac`, `ce8dbb130`,
  `b3b1dfdd2`), `8d25fd713` (subtitles after rapid forward seeks), stability batches 1-3
  (`365e607c8`, `946739407`, `0c516e704`: MKV livelock, aborted HTTP reads, memory guards,
  lifecycle leaks, 702 recovery, idle while paused) and `4f9879a3d` (auto-skip keyframe loop, Back
  exit dialog on the home screen, no scroll-wheel volume on TV). Conflicts were resolved in favour
  of this branch's native player, fit and zoom, and session-only unseekable list (section 16); the
  details are in `WEBOS_UPSTREAM_TODO.md`. Only start-up and one direct play were checked on the
  TV.
- **Not picked, with TODO lists in `WEBOS_UPSTREAM_TODO.md`:** `06bb83472` (1920x1080 surface,
  runner scale 1.0), the Magic Remote Back double-pop fix and the HLS 503 / burn-in fallback (both
  bundled in `faf6083d8` and `c62603e4b`), and `a0d01f152` (report platform `webOS`).
- **Not picked:** the native libass series (`04cbc2fba` onwards, with its third IPK and build
  script changes), `2a8b7ac58` (its own package versioning), `09f03068e` (MyAnimeList Discovery,
  about 60,000 changed lines) and the CI commits, for the reasons above.
- A full merge of `origin/webos` conflicts in 13 files (about 71 conflict blocks).

On 2026-12-25 the commits after that (`09f03068e..92fe04de3`, seven, v2.26.0-webos.11) were
reviewed, plus the audio part of the older `d188716e6`. GLNick's branch still sends DTS and TrueHD
to the server's stream; the native player route here (section 12) is this fork's own.

- **Picked in part:** `46bff57ee` without libass and the Plex audio track selection of `d188716e6`;
  see the 2026-12-25 table in `WEBOS_UPSTREAM_TODO.md`.
- **Not picked:** `82e693d5a` (rating sheet after a completed anime; applies cleanly in a dry run),
  `aa7f6555a`, `eb5fc5416`, `b3a7d2ab2` and the merges (webOS 6 target, libass, feed layout).

## 14. Release titles in Play Version

Plex servers can put a title on each `Media` (version) entry. Plex Media Server leaves it empty for
plain files; ether sets it to a release description such as (separators shown as `-`; ether uses a middle dot)
`4K Dolby Vision WEB-DL - DD+ Atmos 5.1 - 6.9 GB` or `1080p WEB-DL - DD+ Atmos 5.1 - 2.5 GB - BlackTV`.
Plex Web shows it in Play Version. Upstream Plezy dropped it (`PlexMediaVersionDto` had no `title`),
so versions were labelled only by resolution, codec, container and bitrate, and releases with the
same resolution and codec looked identical. Reported upstream as edde746/plezy#3141.

This fork reads it (commit `49565bd07`, first released in `v2.26.0-webos.4`): `title` is parsed into
`PlexMediaVersionDto` (`lib/services/plex_mappers.dart`, plus the hand-edited
`plex_mappers.g.dart`) and becomes `MediaVersion.name`, which `displayLabel` puts in front of the
technical label in the Play Version dialog and the in-player version sheet, for example
`4K Dolby Vision WEB-DL - DD+ Atmos 5.1 - 6.9 GB - 4K HEVC MKV (19.2 Mbps)`. A missing or blank
title changes nothing. Tests: `test/models/plex_media_version_test.dart`.

Known limits:

- Labels get long on a TV. #3141 suggests showing only the name when it already names the
  resolution; not done, because it would also change Jellyfin labels.
- ether can give two different releases the same title (both 4K releases of one episode read
  `... 6.9 GB`, sizes round the same); only ether can fix that, for example by adding the release
  group as it does for 1080p.
- Version entries other than the played one can carry estimated details from ether until it has
  probed the file (ether issues #678, #715).
- Installed on the test TV from the `v2.26.0-webos.4` release; the labels were not yet checked on
  screen.

## 15. Aspect ratio and zoom

The player's aspect button (bottom right) cycles contain (letterbox), cover (fill the screen,
cropping) and fill (stretch); the settings sheet's Zoom applies 50% to 200% on top. Until
2026-12-05 both did nothing on webOS: `PlayerWebos` ignored them, and the LG player path always
placed the whole video over the whole player area, which stretched any video that is not 16:9.

`PlayerWebos` now computes the placement (`PlayerWebos.videoRects`, tests in
`test/mpv/player_webos_video_rects_test.dart`) and logs it as `[WebOS-NDL|Feed] Video placement`:

- **LG player (NDL):** cover and zoom above 100% crop the source rect (`video_player_webos`
  `viewRect(src:)`); contain and zoom below 100% shrink the destination.
- **Native player (Dolby Vision):** cover and zoom above 100% make the destination larger than the
  screen (negative offsets are accepted), because a source rect smaller than the video breaks 4K
  colour (section 12). The TV keeps the video's aspect ratio inside the destination, so stretch
  looks the same as contain on this path.

Verified on the G4 with a 3840x2020 film on both paths: contain, cover, stretch (NDL), zoom 50% and
150% (native player).

The default comes from Settings > Playback (`default_box_fit_mode`, 0 = contain) and the scope
setting (`box_fit_scope`). With the scope "off" a button press is not saved, but an old saved
default is still read: the test TV had `default_box_fit_mode = 1` (cover) left over, which looked
like "the default zooms in". Fixed on the TV by setting it to 0 with scope "global".

Not handled: anamorphic video (the NDL video size is probably the coded size).

## 16. Unseekable MKVs and the Direct Stream fallback

When LG's player cannot seek in a direct-played MKV (error 702, a throwing seek, or a playhead that
does not move), Plezy switches to the server's stream (`start.m3u8`, Plex "Direct Stream") at the
same position and marks the item, so its next play goes to the server's stream directly
(`WebosDirectStreamFallbackRegistry` in `webos_subtitle_engine.dart`).

Until 2026-12-06 the stuck-playhead check gave LG's player about 0.5 s and ran even before
playback had a position, and the mark was stored permanently in `appdata/webos_unseekable_mkvs.json`.
On the G4 a seek 6 s after opening (LG still reported 0 ms) marked a working 1080p HEVC MKV, and every
later play went to the server's stream. Now:

- The check runs only after LG has reported a position past the resume point, waits 12 s
  (`stuckSeekLimit`; 3 s until 2026-12-25, too short on Wi-Fi: LG keeps reporting the old position
  until it has buffered at the target), and applies to seeks over 10 s (with keyframe snap-back tolerance from
  the upstream pick `4f9879a3d`).
- Marks are kept in memory for the app session only; the old file is deleted on first use.
- **Retry Direct Play** clears marks: Settings > Playback > Player (all items), and the three-dot
  menu on a movie or episode detail page or the long-press menu on its card (one item; shown only
  for a marked item).

Not yet tested on a TV.

**Why the server's stream failed for that title** (ether 0.3.30, 2026-12-05):

1. Plezy's fallback request passed the selected subtitle, so for an embedded ASS track the server
   burned it in and re-encoded the video, although Plezy also draws the same subtitles itself
   (changed on 2026-12-25, see below).
2. ether's HLS master playlist offered four quality levels: HEVC at the top and H.264 below
   (it encodes lower levels as H.264 for SDR sources).
3. LG's player starts on the lowest level and steps up; when it reaches the HEVC level, GStreamer's
   `hlsdemux2` stops with `streaming stopped, reason not-negotiated (-4)` (it cannot change codec
   mid-stream), which LG reports as `100 Playing error`. All five attempts failed 10-45 s in.

ether serves one level to `Plex for LG` and to platform `webOS`, but Plezy reports `Linux`.
braedonsaunders/ether#1179 (fixed in 0.3.31) only removed levels with another codec: for an H.264
file the copied original still comes with lower levels ether encodes. LG's player started at 360p and
stayed at 720p on the TV (2026-12-25), so ether transcoded although it could copy. Plezy now reads the
master playlist itself and opens the level with the highest bandwidth (`resolveTopHlsLevel`, log
`Playing the top level only`). It keeps the master playlist when there is one level, separate audio,
or the request fails. A connection slower than the file therefore buffers instead of dropping quality;
pick a lower quality in Plezy for that.

**Who draws the subtitles on the server's stream** (2026-12-25). Plezy asks for `subtitles=none`, so
the server can copy the video, and tries in this order:

1. **Text from the server** (ASS, SSA, SRT; `WebosServerSubtitleStream` in
   `webos_server_subtitles.dart`): `/subtitles/:/transcode/universal/start` with the parameters of the
   running `start.m3u8`, plus `format=ass`, `subtitleStreamID` and `offset`. ether 0.4.1 starts 10 s
   before the offset, sends a minute at once and then 1.5x real time, with the original ASS styles.
   The file reader then loads only the header and fonts. A seek outside the received part, or playback
   faster than the server sends, asks again.
2. **The file reader** (`WebosMkvSubtitleExtractor`; also PGS): reads the original MKV next to the
   video, so it needs the file's full bitrate again. Used when the server gives no ASS script in three
   attempts or its lines arrive late.
3. **Burned in by the server** (re-encodes the video): when the reader fails too (header unreadable
   twice, three failed reads before the first good one, no index, compressed text track) or stays
   behind playback for 20 s. The stream is reopened once with the subtitle burned in and nothing is
   drawn over it. Later subtitle changes reopen it again; Off removes it.

The server burns them in from the start for other formats, files that are not MKV, reduced quality or a
forced transcode, and PGS in MKVs without a Cues index.
`PlaybackInitializationResult.primarySubtitleBurnedByServer` tells the app which case applies.

Why step 1 exists: with only the file reader, a 43 Mbit/s remux needed 5.3 MB/s for the reader, which
got 6-7 MB/s and starts 10 s behind after each seek. Subtitles flashed up late or never showed.

**Direct Play** (2026-12-25) uses steps 1 and 2 as well. Plezy registers a session with a decision
request once the picture runs, but never opens its `start.m3u8`, so the server converts nothing. The
session has its own client id (`<id>-subtitles`): ether links progress reports to sessions by client,
and under Plezy's own id it refused to save the watch position ("no playback delivered"). When the
server drops the idle session, Plezy registers a new one.

Reason: the TV is on 2.4 GHz Wi-Fi (117 Mbit/s link) and gets about 50 Mbit/s, on the LAN as well as
from the internet (measured with curl on 2026-12-25). The file reader took almost half of that next to
a 46 Mbit/s remux and the video stalled.

**Seeking**: after a seek LG plays on from its buffer for about 0.3 s, buffers, sometimes plays for 30 ms
and buffers again (`start buffering` / `stop buffering` in `/var/log/messages`), and reports the new
position 0.2 to 0.7 s after it plays again. Plezy therefore pauses LG at the first step press while the app
still counts as playing (`_parked`), sends one seek 0.35 s after the last press, and resumes when LG
reports the end of buffering, at the earliest 0.7 s after the last press. If LG reports no buffering while
paused, playback resumes after 1.2 s; the log line `resumes after` says which case it was. The target
stays on screen until LG reports a new position for this seek (12 s limit), and subtitles are hidden.
While paused LG's position does not change, so the stuck check does not count that time.

**Heavy karaoke**: the opening of that title shows up to 359 cues at once, 2.5 kB of text each. The logged
example animates only colour and transparency. With one widget, fade layer and image per cue, frames took
up to 0.8 s to rasterize and 0.12 s to build. With more than 40 visible cues (until 20 or fewer),
`webos_karaoke_painter.dart` draws all positioned cues onto one canvas: outline, shadow and fill of a
text are drawn once in white, shared by all cues with the same look (48 MB, unused ones dropped first),
and tinted, faded and placed 25 times per second. Animated sizes, outlines and blur are rounded to steps.
Shapes are prepared up to 2.5 s ahead. Cues it does not support (no `\pos` or `\move`, box style, more than
12 spans) are drawn as before, with images whose look is refreshed every 80 to 640 ms.
Text over 24 kB is parsed in an isolate; `Path` objects are built on first use because isolates cannot
create them. ether starts 10 s before the requested time; lines that are already over are parsed last.
The log lines `Heavy scene` and `N slow frames` show what the scene consists of and the frame times.

**Font size**: an ASS font size is the line height given by the font's Windows metrics, not the em size.
Fonts from the video use `unitsPerEm / (usWinAscent + usWinDescent)` (logged as `size factor`); other
fonts keep the fixed 0.80. The font of that opening (FOT-TsukuCOldMin) needs 0.604. A wrong factor shows as overlapping karaoke letters, because each letter has
its own `\pos`. Lines with `\pos` or `\move` are as high as their ASS size, with the baseline at
`usWinAscent / (usWinAscent + usWinDescent)`. Regular fonts from the video use weight 400; with 600 Flutter thickens them.

**Stream limit**: ether counts Plezy's video, its file reader and the subtitle session as separate
streams. With the default of 2 per viewer the session is refused ("Too many streams") and Plezy reads
the subtitles from the file.

**Resume position**: LG reports exactly 0 until the resume point is loaded (over 10 s on that remux).
Plezy ignores that 0; before, it drew the subtitles of the opening and sent 0:00 as watch position.

On the TV: step 1 worked on the server's stream and in Direct Play (first lines after about 0.5 s), and
the resume fix worked. The own client id and the seek handling have unit tests only.

**Audio tracks on the server's stream** (2026-12-25, from `d188716e6`): the stream carries one audio
track, so picking another reopens it at the current position with that track
(`_hotSwapToDirectStream` with `audioStreamIdOverride`). The same happens when a DTS or TrueHD track
is picked while LG's player plays the file directly. Neither marks the item unseekable. When the
native player runs, it switches tracks itself. Playback resumes after such a switch even if it was
paused. Unit tests only, not yet tested on a TV.

## 17. Subtitle clock after seeks

`WebosSubtitleClock` (`webos_subtitle_engine.dart`) estimates the position between LG's reports.
Since 2026-12-25 (from `46bff57ee`):

- A seek during playback hides subtitles until the first position near the target arrives (10 s
  before it to 4.5 s after it, since LG lands on the preceding keyframe), or for at most 1.2 s.
  Reports from before the seek are ignored in that time.
- Drift over 25 ms is corrected by 55 % per report (before: over 80 ms by 35 %).
- `sub-delay` works on webOS (positive shows subtitles later); it was ignored before.
- Text blocks without a duration use the track's DefaultDuration, else 3.5 s.
- `webos_player.cc` no longer reports the seek target as the position when a seek completes.

Unit tests cover the Dart parts; nothing here has been tested on a TV.
