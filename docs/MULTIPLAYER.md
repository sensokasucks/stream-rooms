# Multiplayer rooms: plan

Confirmation (October 2026): after the password check, a guest is *pending* (`NetSession._pending`), not a peer. The host sends `_net_welcome(host name)`; both sides raise `EventBus.net_confirm_needed` (side "host" / "guest") and the control panel shows a `ConfirmationDialog` for each (`_net_dialogs`). The host answers with `NetSession.approve(id, yes)`, the guest with `NetSession.confirm(yes)` (which sends `_net_guest_confirm`). Only when both are yes does `_maybe_admit` move the guest into `_peers` and send the snapshot, pictures and roster; the guest counts itself in on its first roster (`_admitted`). Guest RPCs are ignored while pending (they all check `_peers.has(id)`). `CONFIRM_TIMEOUT` (120 s) or a decline sends `_net_declined(reason)` and disconnects. Tests set `NetSession.auto_confirm = true` to skip both popups; it's a plain variable, not a setting, so the app itself can't turn them off. `_tests/test_together` checks the real flow (popups, nothing shared while waiting, a declined guest).

Avatars (October 2026, reworked): every peer gets an avatar stream name (`_peers[id]["avatar"]`, in the roster); `NetSession.avatar_list()` is [{id, name, mine}] and goes along in the live-feed info (`avatars`) with the host's `quality`. Each person's own `together_avatar_source` / `_camera` / `_url` (local settings) is what their sender page captures as "My avatar" (`pres[AVATAR]` in `web/sender.html`) and publishes under their stream name on the second VDO.Ninja connection (`avatar.*`), as a constrained clone (height / fps / maxBitrate). The host assigns them: a presenter with `source` = "peer" and `peer` = the person's name (both shared fields), and `screen_peer` (shared, group "room") for the big screen. `ScreenFeed._sync_presenter_feeds` resolves names through the avatar list into sender slots of kind "mine" (a local copy of my own capture, `syncMine`), "view" (viewed through VDO.Ninja) or "wait" (not in the session), plus `avatar` (what to capture / publish) and `screen` (the big screen, fed through `startRemoteShare` like the host's live feed). Camera / tab / NDI / Spout presenter sources stay local to the host's PC (`_source_here` makes them silhouettes on guests). `_tests/test_avatars` (internet + Chrome) checks podiums and the big screen both ways. Profiles for extra copies must have different port offsets (a number at the end).

Share groups (October 2026): `together_share_room` / `_curtain` / `_presenters` (host). `NetSession._group_of(key)` maps a key to a group; an unshared group isn't broadcast, isn't in the snapshot, isn't locked on guests, and the guest's gate lets local changes through. Switching a group back on sends the flags plus a partial snapshot of that group. Presenter name tags (`presenter_n_name`) are an ordinary shared field; podium pictures (`presenter_n_picture`, a file path) travel as bytes (`_net_picture`, PictureFile checks type and size, ≤ 3 MB) and land in the guest's `user://podium_pictures/`.

Privacy (October 2026): the session runs on `WebSocketMultiplayerPeer` (was ENet) so it can go through a Try Cloudflare quick tunnel: `together_bind` = "tunnel" runs `tools/cloudflared.exe tunnel --url http://127.0.0.1:<port> --logfile ...`, reads the `https://*.trycloudflare.com` address from the log, warms it up with one HTTPRequest (a fresh tunnel's first connection is slow; handshake and auth timeouts are 20 s), then offers it through "Copy address" (never on screen or in a status message; the guest's address box is `secret`). Guests type anything: `join_url()` makes `wss://` for trycloudflare names, `ws://host:port` otherwise. Round-trip time comes from a ping RPC now (ENet stats are gone). `together_live_relay` sets `forceTURN` in the VDO.Ninja SDK on every browser. `_tests/test_tunnel` hosts a real tunnel and joins through it (internet; not in the default set). A proxy for guests isn't possible: Redot's WebSocket client has no proxy support (godot-proposals #10781).

Status: Phase 4 built (October 2026): one audience. The host's `AudienceManager` seats everyone (`add_chat`; guests forward their chat in batches with `_net_guest_chat_batch`, tagged with a streamer index), and can split sections per streamer (`set_streamer_areas`: quadrants, then crowd levels in runs). Guests run `AudienceManager` as a mirror (`set_mirror`): they seat nobody and apply the host's roster per room (`mirror_roster` / `_seat` / `_leave` / `_speak` / `_update`), so slot numbers match on every PC. Only https pictures (emotes, avatars) on the big chat sites (`core/net_links.gd` `NetLinks.picture_ok`) are accepted from the network, and `EmoteCache` follows their redirects only to those sites, so a guest can't learn anyone's address through a picture link. A guest's reactions are rate-limited per guest (`_reaction_rate_ok`) and their params size-capped (`_clean_params`). `_tests/test_shared_audience` checks matching seats before and after a room change.

Phase 3 built (October 2026): the host's sender page publishes its shared tab with the VDO.Ninja SDK (bundled as `web/vdoninja-sdk.min.js`, served by CaptureServer), under a random stream name and key per session (`NetSession` "Live feed"); a guest's sender page views it ("Watch the host's live feed") and feeds it into the normal capture path, so no new video code in the game. `_tests/test_live_feed` runs it end to end with headless Chrome (`?testshare` / `?autowatch` on the sender page); it needs the internet, so it's not in the default set. Camera markers near your own camera now hide.

Both ways (November 2026): `screen_tab_peer` (shared, group "room"; "" = the host) picks whose shared tab is on the big screen. Each guest gets its own tab stream name (`_peers[id]["tab"]`, the host's is `_live_id`), sent out only while that guest is picked. `_emit_live` makes the picked person's sender page "publish" and everyone else's "view" (the host's with `auto`, so it follows without a click; a guest's after its first Watch click, `wantWatch`). Guests report whether they're sharing their own tab (`_net_tab_sharing`, from the sender status `own`), which is the feed's `live`. The sender page keeps each person's own tab running but unsent while another feed shows (`parked`, `parkShare` / `resumeParked`), so switching back needs no re-pick. `_tests/test_tab_switch` checks the game side; the browser side was checked with a fake SDK in headless Chromium.

Phase 2 built (October 2026): synced web videos (`NetSession` "Synced video" section, `ScreenFeed` prepare / sync), tested with a host and two guests on one PC (`_tests/test_watch_together`: they stay within ~0.02 s, including pause, a jump and a late joiner). Theora seeking in Redot 26.2 works and takes 20-80 ms. Each profile has its own video cache (`user://video_cache_<profile>`), so copies on one PC don't convert into the same file.

Phase 1 built (October 2026): `--mp-profile`, `autoload/net_session.gd` (host / join, password challenge, version check, co-hosts), the Together tab, shared room / curtain / house lights / presenters, reactions for everyone, camera markers (`core/net_markers.gd`). Tested with copies on one PC (`_tests/test_together`); still to do for Phase 1: two PCs over Tailscale. The owner's answers to the open questions are at the end.

Implementation notes:
- Guests are stopped by `AppState.net_gate` (room, curtain and shared setting keys). A co-host's change goes to the host as a request and comes back with the host's broadcast.
- The password is checked in SceneMultiplayer's authentication step (nonce + SHA-256), so nothing can be called before it passes. `server_relay` is off; the host forwards reactions and cameras.
- Reactions: each PC keeps its own Stream Core rules and results. A reaction played on any PC is sent to the host and on to the others with a `seed` (ReactionLayer seeds the RNG with it) and an id starting `net-`, so nobody reports it to Core twice. A reaction's own picture (`object_image`, an address on the sender's Core) travels as bytes once per PC per session (`_net_reaction_picture` / `_net_guest_reaction_picture`, at most `PictureFile.MAX_BYTES`), and the reaction names it `net:<md5>`; the others keep it in `EmoteCache` (`put_bytes`). The sender waits up to `REACTION_PICTURE_WAIT` for the picture's first download.
- Audience looks (November 2026): with the audience shared, the host also sends its looks settings (`AudienceStyle.LOOK_KEYS`) and its custom silhouette pictures (`_net_look_picture`, kept as `user://silhouettes/net_<md5>.png`). Guests show them through `AudienceStyle.net_looks`, on top of their own settings, which are never changed. With **Viewers keep their streamer's looks** (`together_streamer_looks`), guests also send their own looks to the host (`_net_guest_looks`, pictures via `_net_guest_look_picture`), and the host sends everyone a table of streamer index -> looks (`_net_streamer_looks`, `AudienceStyle.streamer_looks`). Members carry their `streamer` index (also on the wire), and `AudienceStyle.bubble_for` / `figure_for` pick that streamer's looks. `_tests/test_streamer_looks` checks it with two copies.
- Close the ENet peer with `call_deferred` from network signals: closing inside SceneMultiplayer's poll crashes the engine.

## Goal

Up to 4 people are in the same room at once. One **host** runs the show and streams. Up to three **guests** each fly their own camera around the room and stream their own view to their own channel. The big screen is shared, and optionally the side screens and the audience too.

## Architecture

**Every person runs their own copy of Stream Rooms** and renders the room from their own camera. Each streams from their own OBS. **No video of the room is sent between machines**, only small state messages. This keeps bandwidth tiny and latency low.

**The host is authoritative.** Guests send requests, the host decides, and the host broadcasts the result. Guests never change shared state on their own.

| Shared (host) | Local (each person) |
|---|---|
| Room choice, curtain, house lights | Camera rig, camera presets, field of view |
| Big screen: source, video, play/pause/seek | Graphics quality, frame rate cap, panel layout |
| Reactions (what plays, where, when) | Side chat windows (their own chat) |
| Presenters / podiums | Their own Stream Core connection |
| Audience seating (phase 4, optional) | |

### Networking

- A new autoload, e.g. `NetSession` (`autoload/net_session.gd`). Don't name it `Multiplayer`, because that clashes with `Node.multiplayer`. Use Redot's high-level multiplayer (`ENetMultiplayerPeer`, `@rpc`). Peer 1 is the host.
- The owner and guests connect over **Tailscale** (free; guests join by the host's 100.x address) or a **Cloudflare tunnel** (see Privacy above). Nobody opens router ports.
- **Security.** This is the first server in Stream Rooms that isn't bound to 127.0.0.1, so:
  - Require a **session password**: a handshake RPC right after connecting, with a kick on failure or a timeout.
  - Bind to the Tailscale interface where possible.
  - Accept shared-state RPCs **only from peer 1**, and accept only **whitelisted** setting keys.
  - Guests must **never** run a file path from the network. A URL sent to play must be `http(s)://` and go through VideoLoader's normal URL path (yt-dlp). Reject local paths, `file://` and anything else, so a host can't make a guest's PC open local files.
- **Version check** in the handshake: refuse to join a different Stream Rooms build and say so in plain language.

### Shared settings

Most shared state is already an `AppState` setting or method, so sync works by key:

- Keep a whitelist of shared keys and methods (room via `AppState.request_room`, curtain via `set_curtain` / `reveal_curtain`, `house_lights`, the `presenter_*` keys, the screen source...).
- Host side: on `EventBus.setting_changed` for a shared key, broadcast it. Guest side: apply it with an "applying remote" flag so it isn't echoed back.
- A guest changing a shared control sends a request to the host (if the host allows it). Otherwise the control shows as locked, with a tooltip saying the host controls it.

### Reactions

`Reactions` receives reactions from the host's Stream Core and emits `EventBus.reaction_play`. The host forwards the same data to guests with a **random seed** and a start time, so throws land in roughly the same places on every screen. Exact physics matching isn't needed.

### Big screen

- **Synced playback (file / URL source).** The host sends `load(url)`, and each PC downloads and converts it with its own VideoLoader. That can take a while, so use a **ready barrier**: everyone reports "ready", then the host starts everyone at the same moment. Send a position heartbeat about once a second, and have guests seek when they drift more than about 0.3 s. Theora seeking in VideoStreamPlayer can be slow or imprecise, so test it early. Each person hears the audio from their own copy.
- **Live content (browser-tab capture, games).** Tab capture only exists on the host's PC. The cheapest route reuses what's already built: the host publishes their screen with **VDO.Ninja**, guests open the view link in a browser tab, and they capture that tab with the normal "Showing a browser tab" flow (`web/sender.html` → CaptureServer). Little or no new video code is needed; mostly a guided setup in the panel. It adds about 0.2–1 s of latency, and the host uploads roughly 3–6 Mbps per guest. Don't relay CaptureServer's JPEG frames over the network: that's tens of Mbps per guest.

### Seeing each other

- Guests appear as **presenters at podiums**, using the presenter "web page" source with a VDO.Ninja webcam link. Voice stays on Discord, and each person captures it in their own OBS.
- Optional and cheap: sync each person's camera transform at about 10 Hz and draw a small floating camera with their name, so everyone can see where the others are looking.

### Merged audience (phase 4, optional)

- The host's `AudienceManager` becomes the only source of truth for seating. Guests stop seating their own chat and instead receive `audience_seated` / `audience_left` / `audience_spoke`-style events from the host.
- Each guest forwards its chat messages (from its own Stream Core) to the host, tagged with the channel they came from.
- Use the seating sections to give each streamer's viewers their own area. Sections already exist (Q1–Q4 and the crowd sections), but the seating plan maps sections to *platforms* (kick / twitch / youtube / other); it would need a per-channel group added.

### Staying in sync (built 2026-11, protocol 5)

Sen's first two-PC test (4 Nov 2026) lost the connection several times, and the shared audience
ended up only half in step. What `autoload/net_session.gd` ("Staying in sync") does now:

- **First sync with progress.** On admit (and on Resync) the host sends `_net_sync_start(total)`,
  then the snapshot, podium pictures, audience mode, looks with their pictures and the roster, then
  `_net_sync_done`. RPCs are reliable and ordered, so "done" means everything arrived. The guest
  counts the things (`_sync_got`), waits for its room to load, then sends `_net_guest_synced`. The
  host's list shows each guest's percent (`_net_guest_sync_progress`).
- **Audience fingerprint.** Every `AUD_CHECK_GAP` (5 s) the host sends
  `AudienceManager.roster_fingerprint()` (MD5 of room + slot:key). A guest that differs asks for the
  roster (`_net_aud_resync`), at most every `AUD_RESYNC_GAP`.
- **Streamer areas by name.** `_streamer_index` used to be the guest's position in peer-id order, so
  a reconnecting guest (new peer id) could swap areas with another. Now `_streamer_slots` keeps
  name -> number for the session; a dropped person's number (and own looks) is kept `AWAY_KEEP_S`
  (10 min), and `_streamer_area_count()` counts it. `AudienceManager.slot_allows` lets viewers of a
  freed number sit anywhere.
- **Auto-reconnect.** On an unexpected disconnect an admitted guest closes with `keep_audience`
  (mirror and looks stay on screen), holds its chat (`_chat_held`), and retries `join(true)` on
  `RECONNECT_DELAYS`. The guest's popup is skipped for the same host name; the host's only with the
  secret rejoin token it gave that guest at admission (`_give_rejoin_token` -> `_net_rejoin_token`,
  sent back in the hello as `"rejoin"`, checked by `_rejoin_token_ok`; protocol 7), never by name alone. `remove_peer` sends
  `_net_removed` first so a removed guest doesn't reconnect, and drops their slot.
- Test: `_tests/test_costream_resync` (drop, self-repair, rejoin, Remove).

### Second co-stream batch (built 2026-11, protocol 6)

- **Big screen remote** (`NetSession` "Big screen remote"): `_remote_id` holds it (1 = host at
  the start). `_gate` / `_net_request` let only the holder change `screen_peer` /
  `screen_tab_peer` and pause for everyone (`react_pause`); the holder's tab becomes
  `screen_tab_peer`. Guests ask with `_net_remote_ask`, the host passes it with `_net_remote_pass`;
  it returns to the host when the holder leaves. Guests' sender pages view with `"auto": true`
  (no Watch click).
- **Claimed podiums** (`NetSession` "Claimed podiums"): `_podiums` n -> {owner, locked}, sent with
  the roster (`_net_podiums`). The owner's presenter_n_* changes are accepted from them
  (`_owner_change` / `_owner_value_ok`); camera / tab sources become source "peer" with their own
  avatar; ndi / spout are refused. Pictures travel with `_net_podium_picture`. Freed on leave.
- **Animated silhouettes**: `AudienceStyle.import_picture` turns a GIF into the first-frame PNG
  plus a lossy WebP frame sheet (`_anim.webp`, up to 32 frames, 8 columns) and `_anim.json`
  (frames, delays). `_looks_to_wire` sends `[png, shape, sheet, info]`; `_save_look_picture`
  checks the sheet (`_anim_ok`).
- **Reserved seats** (`AudienceManager` "Reserved seats", setting `audience_reserved`): the host
  seats everyone, so its reservations count everywhere; guests get them with
  `_net_aud_reserved` (sent with every roster) and ask with `_net_reserve_ask`.
- **Hide my address** (`together_hide_address`, on by default): `bind_mode()` is "tunnel" and
  `relay_on()` is true unless Listen on is "local". The relay flag now goes to the sender page
  for the avatars too, not only while the big screen is shared. Guests learn it from the live info
  (`"hide"`). While it's on, a synced video link must be on `NetLinks.VIDEO_HOSTS` (host:
  `_host_video_request` / `_net_request`; guest: `_guest_load_video`), else it plays on the host only.
- Tests: `test_costream_resync` (remote, claimed podium, reserved seat), `test_net_pictures`
  (animated GIF), `test_reserved_seats` (one PC).

### Stream Core

Each streamer keeps their own Stream Core, and **mostly nothing changes**. Extras are only needed for cross-channel features: chat games across all four audiences, shared points, feedback on permissions, and an optional channel tag on chat events.

## Testing on one PC

Two copies on one PC would fight over `user://settings.cfg` and the capture ports (8765/8766). So add a command-line profile first, for example `-- --mp-profile=guest1`, that:

- uses `user://settings_guest1.cfg`,
- offsets the capture ports,
- shows the profile name in the window title.

Then run a host plus one or two guests side by side. Write automated scene tests where possible: start a host and a guest in one test scene, or in two processes with a script, and check that state arrives.

## Phases (each one shippable on its own)

1. **Profiles + session + shared state.** Covers the `--mp-profile` flag; host and join in a new panel tab ("Together"?) with address, password and a list of who's connected; version check; the shared room, curtain, house lights and presenters; reactions mirrored; camera markers. Done when two copies on one PC, then two PCs over Tailscale, stay in sync through room changes, curtain and reactions, and a wrong password or version is refused cleanly.
2. **Synced playback** of files and URLs, with the ready barrier and drift correction. Done when two PCs play a 10-minute YouTube video together and stay within about 0.3 s, including pause, seek and a late joiner.
3. **Live feed** from the host via VDO.Ninja, plus the guided guest setup.
4. **Merged audience** (optional): seating owned by the host, chat forwarded from guests, sections per streamer.

Update README.md (a new "Streaming together" section) and the tests in each phase.

## Decisions (owner, 5 October 2026)

- **Reactions:** a tomato thrown by a viewer on any channel (host or guest) plays for **everyone** in the room.
- **Guest permissions:** only the host changes the room, curtain and screen. The host can tick **co-host** per guest to let that guest change them too.
- **Panel:** the tab is called **Co-stream** (it was **Together** until November 2026; the code and setting keys still say `together_` / `NetSession`, so saved settings carry over). Guests see host-only controls **locked** (greyed out) with a tooltip saying the host controls them, not hidden.
- **Guest hardware:** joining as a guest **suggests Medium** graphics quality, and the guest can say no.
- **Copyright:** the README states the risk plainly (done, in "Streaming together").
