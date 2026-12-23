extends Node
## The fixes from the 2026-12-17 helper scan, in one copy of the app without a room:
##   - NetLinks: which picture / video addresses another PC may make this one fetch,
##   - GifDecoder: a GIF whose frame claims a huge size is dropped, not decoded,
##   - PictureFile.decode_in_background: a podium picture decodes while frames keep coming,
##   - NetSession: a guest's reactions are rate-limited and their extras capped,
##   - NetSession: a dropped guest skips the "let them in" popup only with their rejoin token
##     (a pretend guest connects from inside this test, like test_together_limits).
## Fast; in tools/ci_tests.sh.
##   <redot console exe> --path . _tests/test_scan_fixes.tscn -- C:/temp/sr_tests --mp-profile=test

const PORT: int = 7395                # not the default, so a real session on this PC isn't disturbed
const PASSWORD: String = "scan-fixes-pass"

var _fails: int = 0


func _check(ok: bool, what: String) -> void:
	print(("PASS " if ok else "FAIL ") + what)
	if not ok:
		_fails += 1


func _secs(t: float) -> void:
	await get_tree().create_timer(t).timeout


func _wait_for(cond: Callable, limit: float) -> bool:
	var t := 0.0
	while t < limit:
		if cond.call():
			return true
		await _secs(0.1)
		t += 0.1
	return bool(cond.call())


## A pretend guest named `who` that sends `rejoin` as its rejoin token, stays a moment (so the host
## decides about its popup) and leaves. Returns true once the password step passed.
func _join(who: String, rejoin: String) -> bool:
	var holder := Node.new()
	holder.name = "Guest%d" % Time.get_ticks_usec()
	add_child(holder)
	var mp := SceneMultiplayer.new()
	var result := {"in": false}
	mp.auth_callback = func(_id: int, data: PackedByteArray) -> void:
		var d: Variant = bytes_to_var(data)
		if d is Dictionary and String((d as Dictionary).get("t", "")) == "challenge":
			mp.send_auth(1, var_to_bytes({"t": "hello", "name": who, "protocol": NetSession.PROTOCOL,
				"version": NetSession._version(), "proof": NetSession.proof(d.get("nonce", PackedByteArray()), PASSWORD),
				"rejoin": rejoin}))
			mp.complete_auth(1)
	mp.connected_to_server.connect(func() -> void: result["in"] = true)
	get_tree().set_multiplayer(mp, holder.get_path())
	var peer := WebSocketMultiplayerPeer.new()
	peer.create_client("ws://127.0.0.1:%d" % PORT)
	mp.multiplayer_peer = peer
	await _wait_for(func() -> bool: return bool(result["in"]), 8.0)
	await _secs(0.5)
	peer.close()
	mp.multiplayer_peer = null
	get_tree().set_multiplayer(null, holder.get_path())
	holder.queue_free()
	await _secs(0.8)     # the host notices the connection closing
	return bool(result["in"])


## A 16 x 16 GIF with one frame of the given place and size (two colours, an empty LZW stream:
## clear code then end code, so every pixel is colour 0).
static func _gif(fx: int, fy: int, fw: int, fh: int) -> PackedByteArray:
	var b := PackedByteArray("GIF89a".to_ascii_buffer())
	b.append_array([16, 0, 16, 0, 0x80, 0, 0])            # size, global table of 2 colours
	b.append_array([255, 0, 0, 0, 0, 255])                # red, blue
	b.append_array([0x2C, fx & 255, fx >> 8, fy & 255, fy >> 8, fw & 255, fw >> 8, fh & 255, fh >> 8, 0])
	b.append_array([2, 1, 0x2C, 0])                       # min code 2; one sub-block: clear (4) + end (5)
	b.append(0x3B)
	return b


func _ready() -> void:
	# ── NetLinks ──
	_check(NetLinks.picture_ok("https://static-cdn.jtvnw.net/emoticons/v2/25/default/dark/1.0"), "a Twitch emote is fetched")
	_check(NetLinks.picture_ok("https://yt3.ggpht.com/abc=s64"), "a YouTube profile picture is fetched")
	_check(NetLinks.picture_ok("https://cdn.7tv.app/emote/x/1x.webp"), "a 7TV emote is fetched")
	_check(not NetLinks.picture_ok("https://example.com/me.png"), "someone's own server is not")
	_check(not NetLinks.picture_ok("http://static-cdn.jtvnw.net/x.png"), "plain http is not")
	_check(not NetLinks.picture_ok("https://static-cdn.jtvnw.net@evil.example/x.png"), "a user part can't hide the real host")
	_check(not NetLinks.picture_ok("https://jtvnw.net.evil.example/x.png"), "a look-alike host is not")
	_check(not NetLinks.picture_ok("https://notjtvnw.net/x.png"), "a name that only ends the same is not")
	_check(not NetLinks.picture_ok("https://static-cdn.jtvnw.net/a b.png"), "an address with a blank is not")
	_check(NetLinks.host_of("https://Files.Kick.com:443/x?y") == "files.kick.com", "host_of drops port, path, case")
	_check(NetLinks.video_ok("https://www.youtube.com/watch?v=abc") and NetLinks.video_ok("https://youtu.be/abc"), "YouTube video links are allowed")
	_check(not NetLinks.video_ok("https://example.com/video.mp4"), "a video on someone's own server is not")

	# ── GIF frame bounds ──
	var ok := GifDecoder.decode(_gif(0, 0, 16, 16))
	_check(not ok.is_empty() and (ok["frames"] as Array).size() == 1, "a normal GIF decodes")
	var t0 := Time.get_ticks_msec()
	var huge := GifDecoder.decode(_gif(0, 0, 60000, 60000))
	_check(huge.is_empty(), "a frame claiming 60000 x 60000 is dropped")
	_check(Time.get_ticks_msec() - t0 < 1000, "and quickly (%d ms)" % (Time.get_ticks_msec() - t0))
	_check(GifDecoder.decode(_gif(20, 0, 4, 4)).is_empty(), "a frame starting outside the picture is dropped")
	_check(not GifDecoder.decode(_gif(12, 12, 8, 4)).is_empty(), "a frame overhanging an edge is kept (clipped)")

	# ── Podium picture decode in the background ──
	# a big (blank, so the file stays small) picture takes a while to decode and upload
	var png := Image.create(4000, 4000, false, Image.FORMAT_RGBA8).save_png_to_buffer()
	await get_tree().process_frame       # (frames are counted from here; _ready runs before the first)
	var got := {"tex": null, "done": false, "frames": 0}
	var t1 := Time.get_ticks_msec()
	PictureFile.decode_in_background(png, "test picture", func(tex: Texture2D) -> void:
		got["tex"] = tex
		got["frames"] = Engine.get_process_frames()
		got["done"] = true)
	var call_ms := Time.get_ticks_msec() - t1
	_check(call_ms < 50, "decode_in_background returns at once (%d ms)" % call_ms)
	var start_frame := Engine.get_process_frames()
	await _wait_for(func() -> bool: return bool(got["done"]), 10.0)
	_check(bool(got["done"]) and got["tex"] is Texture2D, "decode_in_background hands back the texture")
	_check(int(got["frames"]) > start_frame, "frames kept coming while it decoded (%d)" % (int(got["frames"]) - start_frame))
	# a receiver freed before the decode finishes (a podium or room that went away) is skipped;
	# a call on the freed node would print a SCRIPT ERROR, which fails the run
	var gone := Node.new()
	add_child(gone)
	PictureFile.decode_in_background(png, "test picture", Callable(gone, "set_meta").bind("x"))
	gone.free()
	await _secs(0.5)
	_check(true, "a freed receiver is skipped")

	# ── Reaction limits ──
	NetSession._peers[77] = {"name": "Flood"}
	var passed := 0
	for i in 40:
		if NetSession._reaction_rate_ok(77, "reaction", NetSession.REACTIONS_PER_S, NetSession.REACTION_BURST):
			passed += 1
	_check(passed == int(NetSession.REACTION_BURST), "40 reactions at once: %d pass (the burst)" % passed)
	await _secs(1.0)
	_check(NetSession._reaction_rate_ok(77, "reaction", NetSession.REACTIONS_PER_S, NetSession.REACTION_BURST), "a second later more are let through")
	NetSession._peers.erase(77)
	var long_text := "x".repeat(5000)
	var params := {"text": long_text, "duration_sec": 99999.0, "clear_after_sec": 600, "colors": ["#fff", "#000"],
		"nested": {"a": {"b": 1}}, "bad": NAN}
	for i in 100:
		params["k%d" % i] = i
	var clean := NetSession._clean_params(params)
	_check(clean.size() <= NetSession.REACTION_PARAMS_MAX, "reaction extras: at most %d keys (%d)" % [NetSession.REACTION_PARAMS_MAX, clean.size()])
	_check(String(clean.get("text", "")).length() <= NetSession.REACTION_TEXT_MAX, "reaction text is capped")
	_check(float(clean.get("duration_sec", 0.0)) <= NetSession.REACTION_SECONDS_MAX, "duration_sec is capped (%s)" % clean.get("duration_sec"))
	_check(int(clean.get("clear_after_sec", 0)) == 600, "other times are kept (clear_after_sec)")
	_check(not clean.has("nested") and not clean.has("bad"), "nested values and NaN are dropped")
	_check(clean.get("colors") == ["#fff", "#000"], "a colour list is kept")

	# ── Rejoin token ──
	NetSession.auto_confirm = false
	AppState.set_setting("together_bind", "local")
	AppState.set_setting("together_port", PORT)
	AppState.set_setting("together_password", PASSWORD)
	NetSession.host()
	_check(NetSession.get_role() == "host", "hosting for the rejoin check")
	var token := "A".repeat(NetSession.REJOIN_TOKEN_LEN)
	# Pretend "Dana" was let in earlier, dropped, and is away with this token
	NetSession._streamer_slots["dana"] = {"index": 1, "id": 0, "away": 0.0, "token": token}
	var popups := {"n": 0}
	EventBus.net_confirm_needed.connect(func(side: String, _id: int, _n: String) -> void:
		if side == "host":
			popups["n"] += 1)
	_check(await _join("Dana", ""), "a guest called Dana without a token gets in to the popup step")
	_check(popups["n"] == 1, "...and the host gets the popup (name alone isn't enough)")
	_check(await _join("Dana", "B".repeat(NetSession.REJOIN_TOKEN_LEN)), "Dana with a wrong token")
	_check(popups["n"] == 2, "...gets the popup too")
	_check(await _join("Dana", token), "Dana with the right token")
	_check(popups["n"] == 2, "...comes back without a popup")
	NetSession.leave()

	print("DONE fails=", _fails)
	AppState.request_quit(1 if _fails > 0 else 0)
