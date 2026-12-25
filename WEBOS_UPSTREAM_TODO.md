# webOS: Upstream Commits Still to Port

Open work from the port author's branch (`origin/webos`, GLNick/plezy-webos) that was not
cherry-picked, because it conflicts with this branch or needs a decision first. Reviewed
2026-12-06 against `origin/webos` at `09f03068e`. The picks already applied are listed at the end.

## 1. 06bb83472: true 1920x1080 surface (runner scale 1.5 -> 1.0)

What it does: `webos/runner/main.cc` requests a 1920x1080 surface with `scale_factor` 1.0 instead
of 1.5 (the app surface becomes 1920x1080 instead of 2880x1620), adds `"resolution": "1920x1080"`
to `webos/meta/appinfo.json`, logs the display in `lib/main.dart`, changes the NDL video rect in
`lib/mpv/video.dart`, and caps artwork and libass to 1080p. It also touches the libass engine,
which this branch does not have.

Why not picked: several things on this branch were measured on the 2880x1620 surface.

TODO:
- [ ] Decide whether a 1080p surface is wanted at all: sharper or blurrier UI on the 4K panel,
      GPU memory (WEBOS_DEVICE_NOTES.md section 10), frame time. Compare screenshots and
      `/sys/kernel/debug/mali0/gpu_memory` before and after.
- [ ] Port only the runner and appinfo part first; leave out the libass and artwork caps.
- [ ] Native player (Dolby Vision): `setExportedWindow` coordinates are the app surface's
      physical size (46d6f985a, section 12). `_feedScreenSize()` reads the view's physical size,
      so it should follow, but check the picture fills the screen and the `[WebOS-Feed] Video
      window space` log line says 1920x1080.
- [ ] NDL path: `video.dart` computes `effectiveDpr` from `physW / 1280`; with a 1920 wide
      surface that is 1.5. Check `[WebOS-NDL] Video placement ... view=` equals the surface size
      and that fit modes and zoom (contain, cover, stretch, 50%, 150%) still place the picture
      correctly (`videooutputd` `setDisplayWindow-apply` lines in `/var/log/messages`).
- [ ] `lib/main.dart` `createViewConfigurationFor` derives the UI scale from the physical width
      (>= 1800 -> width / 1280). With 1920 it gives the same 1280x720 logical layout; confirm
      no layout or text size change.
- [ ] Magic Remote pointer (section 8): pointer coordinates come from the compositor in surface
      coordinates; check clicks land on the right widget in all four corners.
- [ ] Subtitles (`WebosSubtitleOverlay`, PGS): positions and sizes are in logical pixels, but
      check one ASS and one PGS title against the previous build.
- [ ] webOS 24 package: `build_32bit_ipk.sh` patches nothing related to the surface, but run
      the `readelf -V` check anyway after any runner change.

## 2. Magic Remote Back double-pop (from faf6083d8 / c62603e4b)

What it does: `lib/focus/key_event_utils.dart` adds `isWebosBackKeyCode` with every Back key
code seen on webOS (evdev 158/166, IR 404/412, CEC 461, 10009, XF86Back, HID consumer codes,
Flutter logical codes) and a `WebosBackKeyGate` that deduplicates one physical Back press
arriving both as a key event and as `SystemChannels.navigation` `popRoute`, and serializes
in-flight async pops. `lib/main.dart` calls `notifyExternalBackHandled` / `notifyRoutePopped`.

Why not picked: both commits mix it with the native libass renderer, the HLS burn-in fallback
and a different seek check.

TODO:
- [ ] First reproduce on this branch: does one Back press pop two screens (e.g. episode detail
      -> home instead of -> season)? Check `[WebOS-Back]` / `[WebOS-HWKey]` lines in
      `plezy_runtime.log`; two pops within ~200 ms for one key press is the bug.
- [ ] Note this branch already has a 180 ms guard in `_triggerInternalWebosBack()` and
      `BackKeyCoordinator`; the upstream gate may overlap. Port only if the bug reproduces.
- [ ] Extract by hand: `isWebosBackKeyCode` / `isWebosBackKeyData`, `WebosBackKeyGate`, the two
      calls in `lib/main.dart`, and their tests in `test/mpv/webos_wave2_test.dart`. Leave out
      libass, performance overlay and `player_webos.dart` hunks.
- [ ] Keep `webos/runner/webos_pointer_seats.cc` untouched; check Back still works with the
      Magic Remote cursor shown and hidden, in the player, in sheets, and on the home screen
      (where webOS must still take Back, `_WEBOS_ACCESS_POLICY_KEYS_BACK`).

## 3. HLS 503 retry and burn-in fallback (from faf6083d8 / c62603e4b)

What it does (`lib/services/plex_client.dart`, `player_webos.dart`):
- Inspects the MKV before playing (`inspectMkvForPlayback`): whether it must go to Direct
  Stream and whether Plezy can read its subtitles locally.
- When Plezy can render the selected subtitle itself, the Direct Stream request asks for
  `subtitles=none` (no server burn-in), so the server copies the video instead of
  re-encoding it. This is fix B from the Apothecary Diaries investigation (2026-12-05).
- If reading the raw MKV for subtitles then fails (503, other 5xx, 4xx, a 200 without range
  support), it rebuilds the Direct Stream with `subtitles=burn` and hot-swaps, and turns off
  the local overlay so subtitles do not show twice.

Why not picked: tangled with libass, the persistent v2 unseekable cache (this branch keeps the
list for the session only) and upstream's seek grace logic.

TODO:
- [ ] Port the `suppressBurn` part first: in `plex_client.dart` `buildDirectStreamUrl`, pass
      `selectedSubtitleTrack: null` when the subtitle is an embedded text track Plezy renders
      (ASS/SSA/SRT) and the raw MKV URL is reachable. Check ether's log shows
      `videoCopy=true` and no `burning in` for Apothecary Diaries S02E01.
- [ ] Then the 503 fallback: `_maybeFallbackToServerBurnedSubtitles`,
      `buildBurnInDirectStreamUrl`, `_burnedEmbeddedSubtitleId` (hides the local overlay).
- [ ] Do not take `inspectMkvForPlayback`'s persistent cache or `kUnseekableCacheSchemaVersion`;
      keep the session-only registry and "Retry Direct Play".
- [ ] Test: a title whose raw MKV read fails (block the part URL, or a server returning 503);
      expect one switch to burned subtitles, no retry loop, no doubled subtitles.
- [ ] Independent of this: ether issue braedonsaunders/ether#1179 (mixed H.264/HEVC ABR
      ladder). Until it is fixed, Direct Stream on the LG player can still fail when it steps up
      to the HEVC level; see item 4.

## 4. a0d01f152: report X-Plex-Platform `webOS`

What it does: `lib/utils/device_identity.dart` reports platform `webOS`, device model
`LG webOS TV` and `isTv` on webOS (Platform.isLinux and not a desktop OS), so the Plex dashboard
shows the LG logo.

Why not picked: the platform string changes how servers pick a client profile.

Checked 2026-12-06 against ether `8bb11541f` (v0.3.30, the version running), by running ether's
own registry code (`clientreg.Policy`, `PlaybackDefaultsForClient`, `SupportsDVProfile`) for both
identities in a throwaway test (`go test -overlay`; ether's identity is product + platform +
device, first matching definition wins):

| | `Plezy` / `Linux` / `Linux` (today) | `Plezy` / `webOS` / `LG webOS TV` (a0d01f152) |
| --- | --- | --- |
| Policy record | `htpc` | `webos` (definition 19, matched by "webos" in the identity, comes before `htpc`) |
| Dolby Vision profiles | 5, 7, 8 | none |
| Subtitle codecs | text and image (PGS, VobSub) | text only |
| Playback record | `htpc` (MKV, HEVC, 2160p, HDR10) | `htpc` (unchanged: `product equals plezy` comes before `smart-tv`) |
| Profile 8 direct play | allowed | allowed (`rangeOK` passes via the HDR10 base layer; the file is sent unchanged) |
| `DOVI*` fields in version metadata | kept | **removed** (`variantInfoForClient` strips them for a client without the profile when an HDR10 base exists) |

So Dolby Vision does not survive as is: the bytes still carry it, but Plezy decides to use the
native Dolby Vision player from the `DOVIProfile` metadata (`WebosFeedMode.dolbyVision`), which
ether would no longer send. Plezy would play the HDR10 layer through LG's player. Plezy declares no
Dolby Vision profiles of its own (its `X-Plex-Client-Profile-Extra` only lists HLS transcode
targets), and ether parses only `DOVIProfile` refusals from it, not support. Image subtitles would
also be burned in on any transcode. Not verified against the live server (would need the server
token).

Ways around it if the platform change is still wanted: an ether owner override for `Plezy` on
`webOS` with `dolbyVisionProfiles: [5, 7, 8]` and image subtitles; asking ether to match Plezy to
the `htpc` policy before the `webos` one; or `native_player_mode` = `hdr` on the TV (routes HDR
files to the native player, which reads Dolby Vision from the file). The HLS benefit below can also
be had without the platform change (open only the top level's playlist, item 3).

TODO:
- [x] ether: which profile a `Plezy` + `webOS` client gets (above).
- [ ] Benefit to verify: `webOS` makes ether's `singleRungHLSClient` serve a single HLS level,
      which avoids the H.264 -> HEVC switch that stops LG's player (`not-negotiated`, error 100).
- [ ] Test on the TV after the change: a Dolby Vision profile 8 MKV still direct-plays through
      the native player (`[WebOS-Feed] Opening ... (Dolby Vision profile 8)`), an HEVC MKV still
      direct-plays through NDL, a Direct Stream fallback gets one HLS level (ether log: master
      playlist with one variant), and the Plex dashboard shows the device correctly.
- [ ] Check the owner override in ether (`clients.overrides`) still matches if one is set on
      `platform: "Linux"` (WEBOS_DEVICE_NOTES.md section 12, ether specifics).
- [ ] Plex Media Server: check the transcode decision for an HEVC 10-bit MKV with the new
      platform (`/video/:/transcode/universal/decision` in `plezy_runtime.log`).

## Applied on 2026-12-06 (cherry-picked with -x)

| Upstream | Commit here | Notes |
| --- | --- | --- |
| 90fc477bd phase 1 per-cue margins | 5330d9ffc | clean |
| 04b2d6bac phase 4 PGS image lifecycle, MKV cue eviction | 7e4488a49 | teardown: kept both sides |
| ce8dbb130 phase 2 60 Hz animation isolation | 14defb624 | clean |
| b3b1dfdd2 phase 3 ASS text picture caching | 0dacd109a | clean |
| 8d25fd713 subtitle stall on rapid forward seeks | d9a8d1305 | clean |
| 365e607c8 batch 1 MKV livelock, HTTP abort, PGS | 53f2f3592 | clean; its test "superseded open-ended Range response" fails here and on upstream's own commit (timing) |
| 946739407 batch 2 OOM guards, leaks, back policy | 898bdaea8 | unseekable registry kept session-only; upstream's persistence test dropped; Back handler merged into the new try/finally |
| 0c516e704 batch 3 702 recovery, idle quiescence | a400774dd | native player, fit/zoom and seek gate merged into upstream's restructure; NDL C++ changes merged without conflict |
| 4f9879a3d auto-skip keyframe loop, Back exit dialog, no scroll volume | f33e95655 | seek check: 10 s threshold and snap-back tolerance plus this branch's gate and 3 s window |

Not yet tested on a TV beyond start-up and one direct play.

## Applied on 2026-12-25 (parts only)

| Upstream | Commit here | Notes |
| --- | --- | --- |
| 46bff57ee subtitle flash after seeks, clock sync, `sub-delay`, DefaultDuration | 0b2158359 | without libass; includes the clock's keyframe snap-back from 4e8054066 |
| d188716e6 audio track selection in Direct Stream | 2048ef9be | audio parts for Plex only; no libass, build or Jellyfin changes |

Not yet tested on a TV.
