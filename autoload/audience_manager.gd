extends Node
## AudienceManager: who sits where in the virtual audience. Single source of truth
## for the roster; rooms only draw it (core/audience_view.gd).
##   - Someone who chats gets a free seat and keeps it while they're active. Which seat
##     depends on "audience_seating": random, front (front row first, centre outwards) or
##     front_random (front row first, a random seat within that row).
##   - No chat for "audience_idle_min" minutes -> they leave their seat.
##   - All seats full -> the person idle the longest gives up their seat.
##   - Each person has a colour (platform colour or one picked from their name) and a
##     speech-bubble shape, so they look the same every time they come back.
## The roster survives room changes; each room reports how many seats it has.
## Slots come in three kinds (set_slot_kinds, from the room's audience view):
##   KIND_SEAT       the main audience seats (full silhouettes). Chatters sit here first.
##   KIND_CROWD      the room's big crowd seats (tiers, balcony ...). When the main seats are
##                   full, chatters overflow into these (they take a filler person's place).
##   KIND_PRESENTER  a presenter's spot. Only the chatter linked to that presenter
##                   (Presenters tab: "Chat name") sits there; they never take an audience seat,
##                   never time out while the presenter is on set, and can't be moved or swapped.
## Sections (set_slot_sections, from the audience view): the main seats as four quadrants
## (Q1 front left, Q2 front right, Q3 back left, Q4 back right, as the audience faces the
## stage) and the crowd seats as stadium sections (101.. lower tier, 201.. balcony, 301..
## gallery). With "seating_by_platform" on, the seating plan ("seating_plan") says which
## platforms may sit in each section, so platforms can be kept physically apart.
## Streaming together (NetSession, docs/MULTIPLAYER.md phase 4): the host seats everyone's
## viewers (guests send their chat over, add_chat) and can give each streamer's viewers their own
## area (set_streamer_areas). A guest is a "mirror": it seats nobody itself and shows the host's
## roster (mirror_*), so every PC shows the same people in the same seats.

## How many speech-bubble shapes there are; each member gets one, picked from their name.
const BUBBLE_STYLES: int = 4
## Bubble colour styles a message can carry ({tint} part): Super Chat / Bits, Twitch highlights.
const TINTS: PackedStringArray = ["paid", "highlighted", "gigantified"]
## bubble_kind -> the setting that lets that kind of message get a bubble.
const BUBBLE_FILTER_KEYS: Dictionary = {
	"text": "audience_bubble_text", "emotes": "audience_bubble_emotes", "paid": "audience_bubble_paid",
	"highlighted": "audience_bubble_highlighted", "reply": "audience_bubble_replies",
}
## Slot kinds (see the top of the file). Stored per slot in _kind.
const KIND_SEAT: int = 0
const KIND_CROWD: int = 1
const KIND_PRESENTER: int = 2
## Platform prefixes allowed in "kick:name" style entries (presenter chat links, hidden pictures).
const LINK_PLATFORMS: Dictionary = {"kick": "kick", "twitch": "twitch", "youtube": "youtube", "yt": "youtube", "tiktok": "tiktok"}
## Most characters of a message shown in a bubble (longer ones end with "…").
const MAX_TEXT: int = 140
## An emote counts as this many characters toward MAX_TEXT.
const EMOTE_WEIGHT: int = 3
## Picture address for a Kick emote id (from the "[emote:id:name]" token in the message).
const KICK_EMOTE_URL: String = "https://files.kick.com/emotes/%s/fullsize"

## key "platform:user_id" -> {key, name, color: Color, style: int, slot: int, last: float}
var _members: Dictionary = {}
var _slots: Array[String] = []      # slot -> member key ("" = empty)
## Kept up to date with _slots (through _set_slot), so busy chat doesn't scan every seat per
## message: empty main seats, empty crowd seats, chatters in crowd seats, and each seat's "last
## spoke" time (for picking whom to move out without a dictionary lookup per seat).
var _empty_seats: int = 0
var _empty_crowd: int = 0
var _crowd_n: int = 0
var _slot_last: PackedFloat64Array = []
## Seat layout from the room (set_seat_layout): row per slot (0 = front) and the
## "front" filling order (front row first, centre outwards). Empty = unknown (random).
var _seat_row: PackedInt32Array = []
var _seat_order: PackedInt32Array = []
## Seats whose distance from the stage differs by less than this share a row (metres).
const ROW_TOLERANCE: float = 0.35
var _rng: RandomNumberGenerator = RandomNumberGenerator.new()
# seconds until the next idle check (_expire_idle runs once a second)
var _check_in: float = 1.0
var _ignore: PackedStringArray = []
var _hide_avatars: Array[Dictionary] = []    # "Hide pictures of": {platform ("" = any), name}
var _kind: PackedByteArray = []          # slot -> KIND_* (missing = KIND_SEAT)
var _presenter_slot: Dictionary = {}     # presenter n -> slot, for this room's podiums
var _links: Dictionary = {}              # presenter n -> [{platform, name}] (lower case, no "@")
var _section: PackedStringArray = []     # slot -> section id ("" = none, e.g. a presenter spot)
var _section_info: Dictionary = {}       # section id -> {label, kind, order}
var _spots: Array[Vector3] = []          # slot -> seat position (for the seating chart)
var _stage_point: Variant = null
var _plan: Dictionary = {}               # section id -> PackedStringArray of platform groups (empty = anyone)
## The platform groups the seating plan works with (see platform_group).
const PLATFORMS: PackedStringArray = ["kick", "twitch", "youtube", "other"]
const PLATFORM_LABELS: Dictionary = {"kick": "Kick", "twitch": "Twitch", "youtube": "YouTube", "other": "Other"}
var _mirror: bool = false                # guest: showing the host's roster
var _capacity_room: String = ""          # the room the slots belong to (mirror: rosters are per room)
var _pending_roster: Dictionary = {}     # mirror: {room, list} that arrived before its room was ready
var _area_count: int = 0                 # host: streamers sharing the audience (0 = no areas)
var _area_cache: Dictionary = {}         # section id -> streamer index
## Reserved seats of the room shown (see "Reserved seats"): slot -> {platform, name, by}. On a
## mirror (a guest showing the host's audience) these are the host's, sent by NetSession.
var _reserved: Dictionary = {}
var _reserved_room: String = ""          # the room _reserved belongs to
var _reserved_by_who: Dictionary = {}    # "platform:name" (lower case, no "@") -> slot, for add_chat


func _ready() -> void:
	_rng.randomize()
	_parse_ignore()
	_parse_hidden_avatars()
	_parse_links()
	_parse_plan()
	EventBus.chat_message_received.connect(_on_chat)
	EventBus.chat_user_updated.connect(_on_user_updated)
	EventBus.chat_user_hidden.connect(_on_user_hidden)
	EventBus.setting_changed.connect(_on_setting_changed)


func _process(delta: float) -> void:
	if _mirror:
		return            # the host decides who leaves
	_check_in -= delta
	if _check_in > 0.0:
		return
	_check_in = 1.0
	_expire_idle()


# ── Public API ───────────────────────────────────────────────
## Called by a room's audience view: how many seats this room has (0 = none).
func set_capacity(count: int) -> void:
	count = maxi(count, 0)
	_capacity_room = String(AppState.get_setting("room_id"))
	if not _mirror:
		_parse_reserved()        # (a mirror keeps the host's list: it names its own room)
	if _mirror:
		for i in _slots.size():
			if _slots[i] != "":
				_unseat(i, true)
		_members.clear()
		_slots.resize(count)
		_slots.fill("")
		_recount()
		if String(_pending_roster.get("room", "")) == _capacity_room:
			mirror_roster(_capacity_room, _pending_roster["list"])
		_pending_roster = {}
		_emit_count()
		EventBus.seating_changed.emit()
		return
	# unseat anyone whose seat no longer exists (they stay in the roster)
	for i in range(count, _slots.size()):
		if _slots[i] != "":
			_members[_slots[i]]["slot"] = -1
	_slots.resize(count)
	_recount()
	for i in count:
		if _slots[i] != "" and not _members.has(_slots[i]):
			_set_slot(i, "")
	# seat waiting members, most recently active first
	var waiting: Array = _members.values().filter(func(m: Dictionary) -> bool: return int(m["slot"]) < 0)
	waiting.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return float(a["last"]) > float(b["last"]))
	for m: Dictionary in waiting:
		var ps := _presenter_spot_for(m)
		if ps >= 0:
			if _slots[ps] == "":
				_seat(m, ps, false)
			continue
		if _take_reserved(m):
			continue
		var s := _free_slot(_group_of(m))
		if s < 0:
			continue
		_seat(m, s, false)
	_fill_from_crowd()
	_emit_count()
	EventBus.seating_changed.emit()


## Called by the room's audience view before set_capacity: the kind of every slot and which
## slot is each presenter's spot (presenter n -> slot). Anyone left in a slot that doesn't
## suit them (a presenter's spot they aren't linked to, or an audience seat while their
## presenter spot exists) is taken out; set_capacity seats them again.
func set_slot_kinds(kinds: PackedByteArray, presenter_slots: Dictionary) -> void:
	_kind = kinds
	_presenter_slot = presenter_slots.duplicate()
	if _mirror:
		return
	for i in _slots.size():
		var k := _slots[i]
		if k == "" or not _members.has(k):
			continue
		var m: Dictionary = _members[k]
		var want := _presenter_spot_for(m)
		if (want >= 0 and want != i) or (want < 0 and get_slot_kind(i) == KIND_PRESENTER):
			_set_slot(i, "")
			m["slot"] = -1
	_recount()      # (the kinds changed)


## KIND_SEAT / KIND_CROWD / KIND_PRESENTER.
func get_slot_kind(slot: int) -> int:
	return _kind[slot] if slot >= 0 and slot < _kind.size() else KIND_SEAT


## Presenter number of a presenter-spot slot, or 0.
func get_slot_presenter(slot: int) -> int:
	for n: int in _presenter_slot.keys():
		if int(_presenter_slot[n]) == slot:
			return n
	return 0


## How many slots the current room has (seats, crowd seats and presenter spots).
func get_capacity() -> int:
	return _slots.size()


## Called by a room's audience view with each seat's position (same order as the slots)
## and the stage point (middle of the main screen; null = the front is toward -Z).
## Seats are grouped into rows by their distance from the stage along the stage axis.
func set_seat_layout(spots: Array[Vector3], stage_point: Variant = null) -> void:
	_seat_row = PackedInt32Array()
	_seat_order = PackedInt32Array()
	_spots = spots.duplicate()
	_stage_point = stage_point
	var n := spots.size()
	if n == 0:
		return
	var audience: Array[int] = []      # presenter spots have no row and are never "free"
	for i in n:
		if get_slot_kind(i) != KIND_PRESENTER:
			audience.append(i)
	if audience.is_empty():
		_seat_row.resize(n)
		_seat_row.fill(-1)
		return
	var centre := Vector3.ZERO
	for i in audience:
		centre += spots[i]
	centre /= float(audience.size())
	var stage: Vector3 = stage_point if stage_point is Vector3 else centre + Vector3(0, 0, -100.0)
	var axis := Vector2(centre.x - stage.x, centre.z - stage.z)      # from the stage toward the audience
	axis = axis.normalized() if axis.length() > 0.001 else Vector2(0, 1)
	var across := Vector2(-axis.y, axis.x)
	var depth: Array[float] = []
	var side: Array[float] = []
	for p in spots:
		depth.append(Vector2(p.x - stage.x, p.z - stage.z).dot(axis))
		side.append(absf(Vector2(p.x - centre.x, p.z - centre.z).dot(across)))
	var by_depth: Array[int] = audience.duplicate()
	by_depth.sort_custom(func(a: int, b: int) -> bool: return depth[a] < depth[b])
	_seat_row.resize(n)
	_seat_row.fill(-1)
	var row := 0
	var row_start := depth[by_depth[0]]
	for i in by_depth:
		if depth[i] - row_start > ROW_TOLERANCE:
			row += 1
			row_start = depth[i]
		_seat_row[i] = row
	var order: Array[int] = []
	order.assign(by_depth)
	order.sort_custom(func(a: int, b: int) -> bool:
		if _seat_row[a] != _seat_row[b]:
			return _seat_row[a] < _seat_row[b]
		return side[a] < side[b])
	_seat_order = PackedInt32Array(order)


## Row of a seat (0 = front), or -1 if the room gave no layout.
func get_seat_row(slot: int) -> int:
	return _seat_row[slot] if slot >= 0 and slot < _seat_row.size() else -1


## {name, color, style, avatar, title, platform, roles, streamer} for the person in a seat, or {} if
## it's empty ("streamer": whose chat they came from in a Together session, 0 = the host or this PC).
## avatar is "" when pictures are off, hidden for this person, or unknown.
func get_seat_member(slot: int) -> Dictionary:
	if slot < 0 or slot >= _slots.size() or _slots[slot] == "":
		return {}
	var m: Dictionary = _members[_slots[slot]]
	var avatar := String(m.get("avatar", ""))
	if not bool(AppState.get_setting("audience_avatars")) or is_picture_hidden(String(m.get("key", "")).get_slice(":", 0), String(m["name"]), String(m.get("username", ""))):
		avatar = ""
	return {"name": m["name"], "color": m["color"], "style": m["style"], "avatar": avatar,
		"title": String(m.get("title", "")), "platform": String(m.get("platform", "other")),
		"roles": String(m.get("roles", "")), "streamer": int(m.get("streamer", 0)), "said": String(m.get("said", ""))}


## A chat message's roles as "mod,vip,sub" (any of them, in that order; "" for none), from
## ChatFeed's is_mod / is_vip / is_subscriber. Stored on the member as "roles".
func roles_of(msg: Dictionary) -> String:
	var out := PackedStringArray()
	for pair: Array in [["is_mod", "mod"], ["is_vip", "vip"], ["is_subscriber", "sub"]]:
		if bool(msg.get(pair[0], false)):
			out.append(String(pair[1]))
	return ",".join(out)


## Seat of a chatter by platform + user id (as Stream Core sends them), or -1.
func find_slot_for_user(platform: String, user_id: String) -> int:
	var m: Dictionary = _members.get("%s:%s" % [platform, user_id], {})
	return int(m.get("slot", -1)) if not m.is_empty() else -1


## Seat of a chatter by login or display name (case-insensitive, "@" allowed), or -1.
func find_slot_by_name(who: String) -> int:
	var n := who.strip_edges().trim_prefix("@").to_lower()
	if n == "":
		return -1
	for i in _slots.size():
		if _slots[i] == "":
			continue
		var m: Dictionary = _members[_slots[i]]
		# YouTube names are handles that start with "@"
		if String(m["name"]).trim_prefix("@").to_lower() == n or String(m.get("username", "")).trim_prefix("@").to_lower() == n:
			return i
	return -1


## Logins and display names of everyone seated (lower case), for Stream Core's target checks.
func get_seated_names() -> PackedStringArray:
	var out := PackedStringArray()
	for k in _slots:
		if k == "":
			continue
		var m: Dictionary = _members[k]
		for n: String in [String(m["name"]).trim_prefix("@").to_lower(), String(m.get("username", "")).trim_prefix("@").to_lower()]:
			if n != "" and not out.has(n):
				out.append(n)
	return out


## Moves the person in a seat to a free seat in the front or back row. Returns the new
## seat, or -1 when there's no free seat that's nearer the front / back than where they are.
func move_to_row(slot: int, where: String) -> int:
	if _mirror:
		return -1
	if slot < 0 or slot >= _slots.size() or _slots[slot] == "" or get_slot_kind(slot) == KIND_PRESENTER:
		return -1
	var laid_out := _seat_row.size() == _slots.size()
	var here := get_slot_kind(slot)
	var group := _group_of(_members[_slots[slot]])
	# rows only compare within a kind: "front" from the crowd means any main seat first;
	# "back" stays within the kind you're in
	var kinds: Array[int] = [here]
	if where != "back":
		kinds = [KIND_SEAT, KIND_CROWD]
	for k in kinds:
		if where != "back" and here == KIND_SEAT and k == KIND_CROWD:
			break          # the crowd is never "further forward" than a main seat
		var best := -1
		for i in _slots.size():
			if _slots[i] != "" or get_slot_kind(i) != k or not slot_allows(i, group):
				continue
			if not laid_out:
				return _move(slot, i)
			if best < 0:
				best = i
			elif where == "back" and _seat_row[i] > _seat_row[best]:
				best = i
			elif where != "back" and _seat_row[i] < _seat_row[best]:
				best = i
		if best < 0:
			continue
		if k == here and ((where == "back" and _seat_row[best] <= _seat_row[slot]) or (where != "back" and _seat_row[best] >= _seat_row[slot])):
			continue      # already as far forward / back as a free seat goes
		return _move(slot, best)
	return -1


## Two people trade seats. False if either seat is empty.
func swap_seats(a: int, b: int) -> bool:
	if _mirror:
		return false       # the host's seating
	if a == b or a < 0 or b < 0 or a >= _slots.size() or b >= _slots.size() or _slots[a] == "" or _slots[b] == "":
		return false
	if get_slot_kind(a) == KIND_PRESENTER or get_slot_kind(b) == KIND_PRESENTER:
		return false
	if not slot_allows(a, _group_of(_members[_slots[b]])) or not slot_allows(b, _group_of(_members[_slots[a]])):
		return false        # the seating plan keeps these two platforms apart
	var ka := _slots[a]
	_set_slot(a, _slots[b])
	_set_slot(b, ka)
	_members[_slots[a]]["slot"] = a
	_members[_slots[b]]["slot"] = b
	for s in [a, b]:
		EventBus.audience_left.emit(s)
		EventBus.audience_seated.emit(s)
	return true


## Moves the person in `from` to the empty slot `to` (views hear left + seated). Returns `to`.
func _move(from: int, to: int) -> int:
	var k := _slots[from]
	_set_slot(from, "")
	EventBus.audience_left.emit(from)
	_set_slot(to, k)
	_members[k]["slot"] = to
	EventBus.audience_seated.emit(to)
	return to


## How many slots are taken right now (every kind).
func get_seated_count() -> int:
	return _slots.filter(func(k: String) -> bool: return k != "").size()


## Everyone leaves their seat.
func clear() -> void:
	for i in _slots.size():
		if _slots[i] != "":
			_set_slot(i, "")
			EventBus.audience_left.emit(i)
	_members.clear()
	_emit_count()


# ── Chat handling ────────────────────────────────────────────
func _on_chat(msg: Dictionary) -> void:
	if _mirror:
		return            # a guest's chat goes to the host, who seats it (NetSession)
	add_chat(msg)


## Seats the chatter and shows their message. msg as ChatFeed normalizes it; "streamer" (int) says
## whose viewer they are when streaming together (0 = the host).
func add_chat(msg: Dictionary) -> void:
	if bool(msg.get("system", false)):
		return
	var who := String(msg.get("name", ""))
	if who == "" or is_ignored(who):
		return
	var now := Time.get_unix_time_from_system()
	var ts := float(msg.get("timestamp", now))
	var history := bool(msg.get("history", false))
	if history and now - ts > maxf(_idle_seconds(), _crowd_idle_seconds()):
		return        # old backlog from before we connected
	var key := "%s:%s" % [String(msg.get("platform", "")), String(msg.get("user_id", who.to_lower()))]
	var m: Dictionary = _members.get(key, {})
	if m.is_empty():
		m = {"key": key, "name": who, "hex": String(msg.get("color", "")),
			"platform": platform_group(String(msg.get("platform", ""))),
			"style": absi(hash(who.to_lower())) % BUBBLE_STYLES, "slot": -1, "last": ts}
		m["color"] = color_for(who, String(m["hex"]), String(m["platform"]))
		_members[key] = m
	m["last"] = maxf(float(m["last"]), minf(ts, now))
	if int(m["slot"]) >= 0 and int(m["slot"]) < _slot_last.size():
		_slot_last[int(m["slot"])] = float(m["last"])
	m["name"] = who
	var login := String(msg.get("username", "")).strip_edges()
	if login != "":
		m["username"] = login
	m["streamer"] = int(msg.get("streamer", 0))
	# mod / VIP / sub, for the group looks set in Core's Audience looks page (AudienceStyle.group_look)
	var roles := roles_of(msg)
	if roles != String(m.get("roles", "")):
		m["roles"] = roles
		if int(m["slot"]) >= 0:
			EventBus.audience_updated.emit(int(m["slot"]))
	var title := String(msg.get("title", ""))
	if title != String(m.get("title", "")):
		m["title"] = title
		if int(m["slot"]) >= 0:
			EventBus.audience_updated.emit(int(m["slot"]))
	var avatar := String(msg.get("avatar", ""))
	var web := String(msg.get("avatar_web", ""))
	if web == "" and avatar.begins_with("https://"):
		web = avatar
	if web != "":
		m["avatar_web"] = web     # the platform's link, for guests (Core's own copy only works on this PC)
	if avatar != "" and avatar != String(m.get("avatar", "")):
		m["avatar"] = avatar
		if int(m["slot"]) >= 0:
			EventBus.audience_updated.emit(int(m["slot"]))
	var ps := _presenter_spot_for(m)
	if ps >= 0 and int(m["slot"]) != ps:
		# a linked presenter: straight to their spot (giving up any audience seat)
		var was_main := int(m["slot"]) >= 0 and get_slot_kind(int(m["slot"])) == KIND_SEAT
		if int(m["slot"]) >= 0:
			_unseat(int(m["slot"]), false)
		if _slots[ps] != "":
			_unseat(ps, false)
		_seat(m, ps, true)
		if was_main:
			_fill_from_crowd()
	elif ps < 0 and int(m["slot"]) >= 0 and get_slot_kind(int(m["slot"])) == KIND_PRESENTER:
		_unseat(int(m["slot"]), false)      # no longer linked to that presenter
	if ps < 0 and not _reserved_by_who.is_empty():
		_take_reserved(m)                   # a regular with a reserved seat goes straight to it
	if int(m["slot"]) < 0 and not _slots.is_empty():
		var s := _free_slot(_group_of(m))
		if s < 0:
			s = _evict_most_idle(_group_of(m))
		if s >= 0:
			_seat(m, s, true)
	if history or int(m["slot"]) < 0:
		return
	var raw := String(msg.get("text", "")).strip_edges()
	if raw == "" or (raw.begins_with("!") and bool(AppState.get_setting("audience_hide_commands"))):
		return
	m["said"] = raw.left(MAX_TEXT)        # (the click menu's "Show their last message", people_picker.gd)
	var parts := message_parts(raw, msg.get("emotes", []) as Array)
	if parts.is_empty():
		return
	var reply_to := String(msg.get("reply_to", "")).strip_edges()
	if reply_to != "":
		# first part: who this answers (the bubble shows "replying to Name"); never an emote
		parts.push_front({"reply_to": reply_to.left(60), "quote": String(msg.get("reply_quote", "")).left(120)})
	var tint := String(msg.get("tint", ""))
	if tint in TINTS:
		# first part: how the bubble stands out (Super Chat, Twitch highlight); never an emote.
		# Kept with the colours off too: the bubble filter needs it (the bubble draws it plain then).
		parts.push_front({"tint": tint})
	EventBus.audience_spoke.emit(int(m["slot"]), parts)


## What kind of message a bubble's parts are, for the bubble filter (Audience tab > Bubbles show):
## "paid", "highlighted" (gigantified emotes too), "reply", "emotes" (nothing but emotes) or "text".
## Paid and highlighted win over reply: a Super Chat that answers someone is a paid one.
func bubble_kind(parts: Array) -> String:        # (not static: callers reach it through the autoload)
	var reply := false
	var words := false
	var emotes := false
	for p: Variant in parts:
		if p is Dictionary:
			var d: Dictionary = p
			if d.has("url"):
				emotes = true
			elif d.has("reply_to"):
				reply = true
			elif String(d.get("tint", "")) == "paid":
				return "paid"
			elif String(d.get("tint", "")) in ["highlighted", "gigantified"]:
				return "highlighted"
		elif String(p).strip_edges() != "":
			words = true
	if reply:
		return "reply"
	return "emotes" if emotes and not words else "text"


## True when the bubble filter lets this message get a speech bubble.
func bubble_wanted(parts: Array) -> bool:
	return bool(AppState.get_setting(BUBBLE_FILTER_KEYS[bubble_kind(parts)]))


## The two patterns message_parts uses, compiled once (it runs for every message in every chat
## window; compiling them per call was measurable in busy chat).
static var _kick_re: RegEx
static var _space_re: RegEx


static func _kick_token_re() -> RegEx:
	if _kick_re == null:
		_kick_re = RegEx.create_from_string("\\[emote:(\\d+):([^\\]]+)\\]")
	return _kick_re


static func _spaces_re() -> RegEx:
	if _space_re == null:
		_space_re = RegEx.create_from_string("\\s+")
	return _space_re


## Puts member m in slot (it must be empty) and tells the views (EventBus.audience_seated).
func _seat(m: Dictionary, slot: int, notify_count: bool) -> void:
	m["slot"] = slot
	_set_slot(slot, String(m["key"]))
	EventBus.audience_seated.emit(slot)
	if notify_count:
		_emit_count()


## A free audience seat: the main seats first, then the crowd seats. Never a presenter spot.
## group: the chatter's platform group; with the seating plan on, only seats in sections that
## allow it (unless "seating_strict" is off and none is free: then any seat).
func _free_slot(group: String = "") -> int:
	if _empty_seats <= 0 and (_empty_crowd <= 0 or crowd_full()):
		return -1        # (the usual case in busy chat: every seat taken, nothing to scan)
	var spare: Array[int] = []
	var kind := KIND_SEAT
	for pass_n in 2:
		var loose := pass_n == 1
		if loose and (group == "" or not _plan_on() or bool(AppState.get_setting("seating_strict"))):
			break
		for k in [KIND_SEAT, KIND_CROWD]:
			if k == KIND_CROWD and crowd_full():
				break
			for i in _slots.size():
				if _slots[i] == "" and get_slot_kind(i) == k and not _held(i) and (loose or slot_allows(i, group)):
					spare.append(i)
			if not spare.is_empty():
				kind = k
				break
		if not spare.is_empty():
			break
	if spare.is_empty():
		return -1
	var mode := String(AppState.get_setting("audience_seating"))
	var laid_out := _seat_row.size() == _slots.size()
	if mode == "front" and laid_out:
		for i in _seat_order:
			if _slots[i] == "" and get_slot_kind(i) == kind and spare.has(i):   # (spare already skips held seats)
				return i
	elif mode == "front_random" and laid_out:
		var best := 1 << 30
		for i in spare:
			best = mini(best, _seat_row[i])
		var in_row: Array[int] = []
		for i in spare:
			if _seat_row[i] == best:
				in_row.append(i)
		spare = in_row
	return spare[_rng.randi_range(0, spare.size() - 1)]


## Makes room for a new chatter: the one idle the longest gives up their seat. With the
## seating plan on, only in sections that allow the newcomer's platform (strict), else anywhere.
func _evict_most_idle(group: String = "") -> int:
	var best := -1
	var oldest := INF
	# (slot_allows reads settings: only ask it when a plan or a streamer area can say no)
	var picky := group != "" and (_plan_on() or group.begins_with("streamer"))
	for pass_n in 2:
		var loose := pass_n == 1
		if loose and (best >= 0 or group == "" or not _plan_on() or bool(AppState.get_setting("seating_strict"))):
			break
		for i in _slots.size():
			if _slots[i] != "" and _slot_last[i] < oldest and get_slot_kind(i) != KIND_PRESENTER \
					and not _owner_sits(i) and (loose or not picky or slot_allows(i, group)):
				oldest = _slot_last[i]
				best = i
	if best >= 0:
		_unseat(best, false)
	return best


## Empties a slot. forget = also drop the member from the roster; else they wait for a seat.
func _unseat(slot: int, forget: bool) -> void:
	var k := _slots[slot]
	if k == "":
		return
	_set_slot(slot, "")
	if forget:
		_members.erase(k)
	else:
		_members[k]["slot"] = -1
	EventBus.audience_left.emit(slot)


## Once a second: chatters quiet for longer than the idle time leave their seat and are forgotten.
func _expire_idle() -> void:
	if _mirror:
		return
	var now := Time.get_unix_time_from_system()
	var cutoff := now - _idle_seconds()
	var crowd_cutoff := now - _crowd_idle_seconds()
	var changed := false
	for k: String in _members.keys():
		var m: Dictionary = _members[k]
		var slot := int(m["slot"])
		if slot >= 0 and get_slot_kind(slot) == KIND_PRESENTER:
			continue       # presenters stay on their spot while they're on set
		var limit := crowd_cutoff if slot >= 0 and get_slot_kind(slot) == KIND_CROWD else cutoff
		if float(m["last"]) < limit:
			if slot >= 0:
				_unseat(slot, true)
				changed = true
			else:
				_members.erase(k)
	if _fill_from_crowd():
		changed = true
	if changed:
		_emit_count()


## "Crowd chatters move down": chatters sitting in the crowd take main seats as they free up,
## most recently active first. Returns true if anyone moved.
func _fill_from_crowd() -> bool:
	if _mirror:
		return false
	if not bool(AppState.get_setting("audience_crowd_move_down")):
		return false
	var crowd: Array = []
	for i in _slots.size():
		if _slots[i] != "" and get_slot_kind(i) == KIND_CROWD:
			crowd.append(_members[_slots[i]])
	if crowd.is_empty():
		return false
	crowd.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return float(a["last"]) > float(b["last"]))
	var moved := false
	for m: Dictionary in crowd:
		var to := _free_slot(_group_of(m))
		if to < 0 or get_slot_kind(to) != KIND_SEAT:
			continue
		_move(int(m["slot"]), to)
		moved = true
	return moved


## Tells the panel and views the seated count and room capacity (EventBus.audience_count_changed).
func _emit_count() -> void:
	EventBus.audience_count_changed.emit(get_seated_count(), _slots.size())


## Chatters sitting in crowd seats right now.
func get_crowd_count() -> int:
	return _crowd_n


## Every write to _slots goes through here, so the counts above stay right.
func _set_slot(i: int, key: String) -> void:
	var was := _slots[i]
	_slots[i] = key
	if i < _slot_last.size():
		_slot_last[i] = float((_members[key] as Dictionary).get("last", 0.0)) if key != "" and _members.has(key) else 0.0
	if (was == "") == (key == ""):
		return
	var d := 1 if key != "" else -1      # one more taken, or one more free
	match get_slot_kind(i):
		KIND_SEAT:
			_empty_seats -= d
		KIND_CROWD:
			_empty_crowd -= d
			_crowd_n += d


## Counts everything again (after the seats were resized or their kinds changed).
func _recount() -> void:
	_empty_seats = 0
	_empty_crowd = 0
	_crowd_n = 0
	_slot_last.resize(_slots.size())
	for i in _slots.size():
		var k := _slots[i]
		_slot_last[i] = float((_members[k] as Dictionary).get("last", 0.0)) if k != "" and _members.has(k) else 0.0
		match get_slot_kind(i):
			KIND_SEAT:
				if k == "":
					_empty_seats += 1
			KIND_CROWD:
				if k == "":
					_empty_crowd += 1
				else:
					_crowd_n += 1


## "Most chatters in the crowd" ("audience_crowd_max", 0 = no limit). Each chatter in a crowd
## seat costs a silhouette, name tag and bubble; the filler crowd is free. With the cap reached,
## a new chatter takes the seat of whoever has been quiet the longest (main or crowd), the same
## way a full room behaves, so the crowd never holds more chatters than this.
func _crowd_cap() -> int:
	return maxi(int(AppState.get_setting("audience_crowd_max")), 0)


## True when the crowd holds as many chatters as "audience_crowd_max" allows.
func crowd_full() -> bool:
	var cap := _crowd_cap()
	return cap > 0 and get_crowd_count() >= cap


## The cap was lowered: the crowd chatters quiet the longest leave until it fits.
func _enforce_crowd_cap() -> void:
	var cap := _crowd_cap()
	if cap <= 0:
		return
	var crowd: Array[int] = []
	for i in _slots.size():
		if _slots[i] != "" and get_slot_kind(i) == KIND_CROWD:
			crowd.append(i)
	if crowd.size() <= cap:
		return
	crowd.sort_custom(func(a: int, b: int) -> bool: return float(_members[_slots[a]]["last"]) < float(_members[_slots[b]]["last"]))
	for n in crowd.size() - cap:
		_unseat(crowd[n], false)
	_emit_count()


## Idle timeout for chatters in main seats ("audience_idle_min", minutes -> seconds).
func _idle_seconds() -> float:
	return maxf(float(AppState.get_setting("audience_idle_min")), 0.05) * 60.0


## Idle timeout for chatters in crowd seats ("audience_crowd_idle_min").
func _crowd_idle_seconds() -> float:
	return maxf(float(AppState.get_setting("audience_crowd_idle_min")), 0.05) * 60.0


## The picture to show for one emote range from Stream Core. The animated one when the engine can
## play it (GIF), else the still one:
##   - Twitch: "url" is the "default" format, a GIF for animated emotes and a PNG for the rest.
##   - 7TV: "url" is an animated WebP the engine can't read; 7TV has the same emote as a GIF.
##   - BetterTTV: "url" is a GIF and "static_url" is empty for animated emotes.
##   - FrankerFaceZ: "url" is ".../animated/2", a WebP; the same link with ".gif" is a GIF.
## EmoteCache falls back to "static_url" when the animated one doesn't load.
static func emote_url(e: Dictionary) -> String:
	var url := String(e.get("url", ""))
	var still := String(e.get("static_url", ""))
	var provider := String(e.get("provider", ""))
	if provider == "twitch" and url != "":
		return url
	if provider == "7tv" and bool(e.get("animated", false)) and url.ends_with("/2x.webp"):
		return url.trim_suffix(".webp") + ".gif"
	if provider == "ffz" and bool(e.get("animated", false)) and url.contains("/animated/"):
		return url.trim_suffix(".webp") + ".gif"
	return still if still != "" else url


## The message as a list of text pieces and emotes ({"url", "name", maybe "still"}), in order.
##   - Twitch: Stream Core sends emote ranges (native + BTTV/FFZ/7TV), inclusive code points.
##   - Kick: emotes are inline tokens "[emote:123:name]".
## Spaces are tidied and the whole thing is capped at max_text (an emote counts EMOTE_WEIGHT).
## Also used by the chat screen (core/chat_screen.gd).
func message_parts(text: String, ranges: Array, max_text: int = MAX_TEXT) -> Array:
	var raw: Array = []
	var pos := 0
	var sorted := ranges.duplicate()
	sorted.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a.get("start", 0)) < int(b.get("start", 0)))
	for e: Dictionary in sorted:
		var s := int(e.get("start", -1))
		var t := int(e.get("end", -1))
		if s < pos or t < s or t >= text.length():
			continue
		var url := emote_url(e)
		if url == "":
			continue
		if s > pos:
			raw.append(text.substr(pos, s - pos))
		var still := String(e.get("static_url", ""))
		EmoteCache.set_fallback(url, still)
		var part := {"url": url, "name": text.substr(s, t - s + 1)}
		if still.begins_with("https://") and still != url:
			part["still"] = still      # (passed on to guests, who need the same fallback)
		raw.append(part)
		pos = t + 1
	if pos < text.length():
		raw.append(text.substr(pos))
	# Kick tokens inside the text pieces
	var kick := _kick_token_re()
	var parts: Array = []
	for piece: Variant in raw:
		if piece is Dictionary:
			parts.append(piece)
			continue
		var s2 := String(piece)
		var at := 0
		for m in kick.search_all(s2):
			if m.get_start() > at:
				parts.append(s2.substr(at, m.get_start() - at))
			parts.append({"url": KICK_EMOTE_URL % m.get_string(1), "name": m.get_string(2)})
			at = m.get_end()
		if at < s2.length():
			parts.append(s2.substr(at))
	# tidy whitespace and cap the length
	var spaces := _spaces_re()
	var out: Array = []
	var budget := max_text
	for p: Variant in parts:
		if budget <= 0:
			out.append("…")
			break
		if p is Dictionary:
			out.append(p)
			budget -= EMOTE_WEIGHT
			continue
		var s3 := spaces.sub(String(p), " ", true)
		if s3.length() > budget:
			s3 = s3.substr(0, budget - 1).strip_edges(false, true) + "…"
		budget -= s3.length()
		out.append(s3)
	if not out.is_empty() and out[0] is String:
		out[0] = String(out[0]).strip_edges(true, false)
	if not out.is_empty() and out[-1] is String:
		out[-1] = String(out[-1]).strip_edges(false, true)
	return out.filter(func(p: Variant) -> bool: return p is Dictionary or String(p) != "")


## Platform colour when it's usable, otherwise a colour picked from the name.
## Either way it's kept bright enough to read on a white bubble outline and in a dark room.
func color_for(who: String, platform_hex: String, platform: String = "") -> Color:
	var mode := String(AppState.get_setting("audience_color_by"))
	if mode == "platform":
		return platform_color(platform)
	var c: Color
	if mode == "chat" and Color.html_is_valid(platform_hex):
		c = Color.html(platform_hex)
	else:
		var h := float(absi(hash(who.to_lower())) % 1000) / 1000.0
		c = Color.from_hsv(fposmod(h * 0.618034 * 7.0, 1.0), 0.7, 0.95)
	var s := c.s
	if s < 0.15:
		# grey/white/black names: give them a soft colour so they still stand apart
		return Color.from_hsv(c.h if s > 0.02 else float(absi(hash(who)) % 360) / 360.0, 0.35, 0.95)
	return Color.from_hsv(c.h, clampf(s, 0.45, 0.85), clampf(c.v, 0.75, 1.0))


## The platform group a chat platform belongs to: kick, twitch, youtube or other.
func platform_group(platform: String) -> String:
	var p := platform.strip_edges().to_lower()
	if p == "yt":
		return "youtube"
	return p if p in ["kick", "twitch", "youtube"] else "other"


## A platform's colour (Audience tab), used when colouring by platform and in the seating chart.
func platform_color(platform: String) -> Color:
	return AppState.get_setting("platform_color_" + platform_group(platform)) as Color


## The seating group of a member: "streamer<n>" while streamer areas are on, else their platform group.
## For seating only: colours always use _platform_of, whether or not streamer areas are on.
func _group_of(m: Dictionary) -> String:
	if _area_count > 1:
		return "streamer%d" % int(m.get("streamer", 0))
	return _platform_of(m)


## The platform group of a member (kick, twitch, youtube or other), never "streamer<n>".
## Members keep it in "platform"; older ones without it fall back to the "platform:user_id" key.
## Used by _group_of and _recolor_all.
func _platform_of(m: Dictionary) -> String:
	if m.has("platform"):
		return String(m["platform"])
	return platform_group(String(m.get("key", "")).get_slice(":", 0))


## Every member's colour again (after a colour setting changes, see _on_setting_changed).
## Uses the platform group, not the seating group: with streamer areas on, the seating group is
## "streamer<n>", which platform_color would turn into the "other" colour for everyone.
func _recolor_all() -> void:
	for m: Dictionary in _members.values():
		m["color"] = color_for(String(m["name"]), String(m.get("hex", "")), _platform_of(m))
		if int(m["slot"]) >= 0:
			EventBus.audience_updated.emit(int(m["slot"]))


# ── Seating plan (sections by platform) ──────────────────────
## Called by the room's audience view: the section of every slot, and each section's
## {label, kind (KIND_SEAT / KIND_CROWD), order}.
func set_slot_sections(sections: PackedStringArray, info: Dictionary) -> void:
	_section = sections
	_section_info = info.duplicate(true)
	_area_cache.clear()


## The section id of a slot ("Q1".."Q4", "101".., or "" for none).
func get_section(slot: int) -> String:
	return _section[slot] if slot >= 0 and slot < _section.size() else ""


## This room's sections in order: [{id, label, kind, count, allowed: PackedStringArray}].
func get_sections() -> Array[Dictionary]:
	var counts: Dictionary = {}
	for i in _section.size():
		if _section[i] != "":
			counts[_section[i]] = int(counts.get(_section[i], 0)) + 1
	var out: Array[Dictionary] = []
	for id: String in counts.keys():
		var inf: Dictionary = _section_info.get(id, {})
		out.append({"id": id, "label": String(inf.get("label", id)), "kind": int(inf.get("kind", KIND_SEAT)),
			"order": int(inf.get("order", 0)), "count": int(counts[id]), "allowed": get_section_platforms(id)})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["order"]) < int(b["order"]))
	return out


## Platforms the plan allows in a section (empty = anyone).
func get_section_platforms(id: String) -> PackedStringArray:
	return _plan.get(id, PackedStringArray())


## Sets which platforms may sit in a section (empty = anyone) and saves the plan.
func set_section_platforms(id: String, groups: PackedStringArray) -> void:
	var plan := _plan.duplicate()
	if groups.is_empty():
		plan.erase(id)
	else:
		plan[id] = groups
	_save_plan(plan)


## Replaces the whole plan: {section id: PackedStringArray}.
func set_plan(plan: Dictionary) -> void:
	_save_plan(plan)


## Stores the plan as JSON in the "seating_plan" setting; its setting_changed then reparses it.
func _save_plan(plan: Dictionary) -> void:
	var out: Dictionary = {}
	for id: String in plan.keys():
		out[id] = ",".join(plan[id])
	AppState.set_setting("seating_plan", JSON.stringify(out))


## Reads the "seating_plan" setting into _plan (section id -> platform groups).
func _parse_plan() -> void:
	_plan.clear()
	var raw := String(AppState.get_setting("seating_plan")).strip_edges()
	if raw == "":
		return
	var data: Variant = JSON.parse_string(raw)
	if not data is Dictionary:
		return
	for id: String in (data as Dictionary).keys():
		var groups := PackedStringArray()
		for p in String(data[id]).split(",", false):
			var g := platform_group(p)
			if not groups.has(g):
				groups.append(g)
		if not groups.is_empty():
			_plan[id] = groups


## True when "Seat chatters by platform" (seating_by_platform) is on.
func _plan_on() -> bool:
	return bool(AppState.get_setting("seating_by_platform"))


## Ready-made plans for this room's sections:
##   "anyone"        no plan (everyone sits anywhere)
##   "twitch_apart"  Twitch on the audience's left (front + back left, the left half of every
##                   crowd level), everyone else on the right
##   "quadrant_each" Kick, Twitch, YouTube, other: a quadrant each, crowd sections taking turns
func apply_preset(preset: String) -> void:
	if preset == "anyone":
		AppState.set_setting("seating_by_platform", false)
		set_plan({})
		return
	set_plan(preset_plan(preset))
	AppState.set_setting("seating_by_platform", true)


## Would this preset throw away a seating plan someone made? False when the plan is empty or is
## already what the preset makes (the Seating tab only asks "Replace your seating plan?" then).
func preset_replaces_plan(preset: String) -> bool:
	var has_plan := false
	for id: String in _plan.keys():
		if not (_plan[id] as PackedStringArray).is_empty():
			has_plan = true
	if not has_plan:
		return false
	var want: Dictionary = {} if preset == "anyone" else preset_plan(preset)
	var ids: Dictionary = {}
	for id: String in _plan.keys():
		ids[id] = true
	for id: String in want.keys():
		ids[id] = true
	for id: String in ids.keys():
		var a: Array = Array(_plan.get(id, PackedStringArray()))
		var b: Array = Array(want.get(id, PackedStringArray()))
		a.sort()
		b.sort()
		if a != b:
			return true
	return false


## The seating plan a preset makes for this room's sections ("twitch_apart" or "quadrant_each").
func preset_plan(preset: String) -> Dictionary:
	var plan: Dictionary = {}
	var others := PackedStringArray(["kick", "youtube", "other"])
	var by_level: Dictionary = {}
	for sec in get_sections():
		var id := String(sec["id"])
		if int(sec["kind"]) == KIND_SEAT:
			if preset == "twitch_apart":
				plan[id] = PackedStringArray(["twitch"]) if id in ["Q1", "Q3"] else others
			else:
				plan[id] = PackedStringArray([PLATFORMS[clampi(int(id.substr(1)) - 1, 0, 3)]])
		else:
			@warning_ignore("integer_division")
			var level := int(id) / 100
			if not by_level.has(level):
				by_level[level] = []
			(by_level[level] as Array).append(id)
	for level: int in by_level.keys():
		var ids: Array = by_level[level]
		ids.sort_custom(func(x: String, y: String) -> bool: return int(x) < int(y))
		for k in ids.size():
			if preset == "twitch_apart":
				@warning_ignore("integer_division")
				plan[ids[k]] = PackedStringArray(["twitch"]) if k < ids.size() / 2 else others
			else:
				plan[ids[k]] = PackedStringArray([PLATFORMS[k % PLATFORMS.size()]])
	return plan


## Can a chatter of this platform group sit in this slot under the seating plan?
func slot_allows(slot: int, group: String) -> bool:
	if group.begins_with("streamer"):
		var who := int(group.trim_prefix("streamer"))
		if who >= _area_count:
			return true        # (a streamer whose part was freed: NetSession AWAY_KEEP_S) their viewers sit anywhere
		var area := _area_of_section(get_section(slot))
		return area < 0 or area == who
	if not _plan_on() or group == "":
		return true
	var id := get_section(slot)
	if id == "" or not _plan.has(id):
		return true
	return (_plan[id] as PackedStringArray).has(group)


## How many seats each platform may use in this room under the plan (all seats when it's off).
func get_platform_capacity() -> Dictionary:
	var out: Dictionary = {}
	for g in PLATFORMS:
		var n := 0
		for i in _slots.size():
			if get_slot_kind(i) != KIND_PRESENTER and slot_allows(i, g):
				n += 1
		out[g] = n
	return out


## Everything the seating chart draws: seat positions, sections, kinds, who sits where
## (platform group, "" = empty) and the stage point.
func get_chart() -> Dictionary:
	var taken := PackedStringArray()
	taken.resize(_slots.size())
	for i in _slots.size():
		taken[i] = String(_members[_slots[i]].get("platform", "other")) if _slots[i] != "" and _members.has(_slots[i]) else ""
	# reserved seats: 1 = kept for someone who isn't sitting in it, 2 = its owner sits there
	var reserved := PackedByteArray()
	reserved.resize(_slots.size())
	for r: Dictionary in get_reservations():
		reserved[int(r["slot"])] = 2 if bool(r["here"]) else 1
	return {"spots": _spots, "sections": _section, "kinds": _kind, "taken": taken, "stage": _stage_point, "reserved": reserved}


## After the plan changes: anyone sitting where their platform no longer may moves to a seat
## that allows it; with nowhere to go they wait (strict) or stay put.
func reseat_by_plan() -> void:
	if _mirror:
		EventBus.seating_changed.emit()
		return
	var changed := false
	if _plan_on() or _area_count > 1:
		for i in _slots.size():
			if _slots[i] == "" or get_slot_kind(i) == KIND_PRESENTER:
				continue
			var m: Dictionary = _members[_slots[i]]
			var g := _group_of(m)
			if slot_allows(i, g) or _owner_sits(i):
				continue          # (a reserved seat is always its owner's, whatever the plan says)
			var to := -1
			for k in [KIND_SEAT, KIND_CROWD]:
				if k == KIND_CROWD and get_slot_kind(i) != KIND_CROWD and crowd_full():
					break
				for j in _slots.size():
					if _slots[j] == "" and get_slot_kind(j) == k and not _held(j) and slot_allows(j, g):
						to = j
						break
				if to >= 0:
					break
			if to >= 0:
				_move(i, to)
				changed = true
			elif bool(AppState.get_setting("seating_strict")):
				_unseat(i, false)
				changed = true
	if _fill_from_crowd():
		changed = true
	if changed:
		_emit_count()
	EventBus.seating_changed.emit()


## True for names on the "Ignore names" list (bots).
func is_ignored(who: String) -> bool:
	return _ignore.has(who.to_lower())


## EventBus.chat_user_updated. A mirror ignores it: the host sends picture changes instead.
func _on_user_updated(info: Dictionary) -> void:
	if not _mirror:
		update_user(info)


## A chatter's picture arrived (Stream Core's user_update; on the host also a guest's, forwarded).
func update_user(info: Dictionary) -> void:
	var key := "%s:%s" % [String(info.get("platform", "")), String(info.get("user_id", ""))]
	if not _members.has(key):
		return
	var m: Dictionary = _members[key]
	if bool(info.get("hidden", false)):
		# put on Stream Core's hide list
		m["avatar"] = ""
		m["avatar_web"] = ""
	else:
		m["avatar"] = String(info.get("avatar", ""))
		var web := String(info.get("avatar_web", ""))
		if web == "" and String(m["avatar"]).begins_with("https://"):
			web = String(m["avatar"])
		if web != "":
			m["avatar_web"] = web
	if int(m["slot"]) >= 0:
		EventBus.audience_updated.emit(int(m["slot"]))


## EventBus.chat_user_hidden. A mirror ignores it: the host's roster already leaves them out.
func _on_user_hidden(info: Dictionary) -> void:
	if not _mirror:
		hide_user(info)


## Stream Core red-flagged a chatter: they leave their seat and are forgotten. Returns how many
## members went (a name flagged on every platform can match one per platform).
func hide_user(info: Dictionary) -> int:
	var gone := 0
	for k: String in _members.keys():
		var m: Dictionary = _members[k]
		if not matches_hidden(info, k, String(m.get("name", "")), String(m.get("username", ""))):
			continue
		if int(m["slot"]) >= 0:
			_unseat(int(m["slot"]), true)
		else:
			_members.erase(k)
		gone += 1
	if gone > 0:
		_fill_from_crowd()
		_emit_count()
	return gone


## Does a chat_user_hidden info ({platform, user_id, names}) mean this chatter?
## key is "platform:user_id" (members, chat window cards).
func matches_hidden(info: Dictionary, key: String, who: String, login: String) -> bool:        # (not static: callers reach it through the autoload)
	var plat := String(info.get("platform", ""))
	var key_plat := key.get_slice(":", 0)
	if plat != "" and key_plat != plat:
		return false
	var uid := String(info.get("user_id", ""))
	if uid != "" and key == "%s:%s" % [key_plat, uid]:
		return true
	var names: PackedStringArray = info.get("names", PackedStringArray())
	return (who != "" and names.has(who.to_lower())) or (login != "" and names.has(login.to_lower()))


## Asks every view to redraw its seated person (e.g. pictures switched on / off).
func _refresh_all_seats() -> void:
	for i in _slots.size():
		if _slots[i] != "":
			EventBus.audience_updated.emit(i)


## "Hide pictures of" (Audience tab), read like Stream Core's "Never show a picture for": a name
## matches the display name or the login, ignoring case and a leading "@"; "kick:name" only
## matches on that platform. Names may be on separate lines too (pasted from Core's list).
func _parse_hidden_avatars() -> void:
	_hide_avatars.clear()
	for part in String(AppState.get_setting("audience_hide_avatars")).replace("\n", ",").split(",", false):
		var p := part.strip_edges().to_lower()
		var plat := ""
		var colon := p.find(":")
		if colon > 0 and LINK_PLATFORMS.has(p.substr(0, colon).strip_edges()):
			plat = LINK_PLATFORMS[p.substr(0, colon).strip_edges()]
			p = p.substr(colon + 1).strip_edges()
		p = p.trim_prefix("@")
		if p != "":
			_hide_avatars.append({"platform": plat, "name": p})


## True when "Hide pictures of" names this chatter (display name or login; "kick:name" only on Kick).
func is_picture_hidden(platform: String, display_name: String, login: String = "") -> bool:
	if _hide_avatars.is_empty():
		return false
	var names := [display_name.strip_edges().trim_prefix("@").to_lower(), login.strip_edges().trim_prefix("@").to_lower()]
	platform = platform.to_lower()
	for h: Dictionary in _hide_avatars:
		if String(h["platform"]) != "" and String(h["platform"]) != platform:
			continue
		if String(h["name"]) != "" and names.has(String(h["name"])):
			return true
	return false


## The people seated right now (main seats and crowd), newest first: [{name, platform, username}].
## For the Audience tab's quick "Hide a picture..." list.
func get_seated_people(limit: int = 40) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var keys: Array = []
	for k: String in _members.keys():
		var m: Dictionary = _members[k]
		if int(m.get("slot", -1)) >= 0:
			keys.append(k)
	keys.sort_custom(func(a: String, b: String) -> bool:
		return float((_members[a] as Dictionary).get("last", 0.0)) > float((_members[b] as Dictionary).get("last", 0.0)))
	for k: String in keys.slice(0, limit):
		var m: Dictionary = _members[k]
		out.append({"name": String(m.get("name", "")), "platform": k.get_slice(":", 0), "username": String(m.get("username", ""))})
	return out


## Reads the "audience_ignore" setting (comma separated, lower case) into _ignore.
func _parse_ignore() -> void:
	_ignore.clear()
	for part in String(AppState.get_setting("audience_ignore")).split(",", false):
		var p := part.strip_edges().to_lower()
		if p != "":
			_ignore.append(p)


## Presenter n's spot for this member when they're linked to a presenter who is on set in
## this room, else -1.
func _presenter_spot_for(m: Dictionary) -> int:
	var n := linked_presenter(String(m.get("key", "")).get_slice(":", 0), String(m.get("name", "")), String(m.get("username", "")))
	if n <= 0 or not _presenter_slot.has(n) or not bool(AppState.get_setting(AppState.presenter_key(n, "on"))):
		return -1
	var s := int(_presenter_slot[n])
	return s if s < _slots.size() else -1


## Which presenter (1..4) a chatter is linked to (Presenters tab: "Chat name"), or 0.
## Matches the login or display name, ignoring case and a leading "@"; a link written
## "kick:name" only matches on that platform.
func linked_presenter(platform: String, display_name: String, login: String) -> int:
	var names := [display_name.strip_edges().trim_prefix("@").to_lower(), login.strip_edges().trim_prefix("@").to_lower()]
	platform = platform.to_lower()
	for n: int in _links.keys():
		for l: Dictionary in _links[n]:
			if String(l["platform"]) != "" and String(l["platform"]) != platform:
				continue
			if names.has(String(l["name"])):
				return n
	return 0


## Reads every presenter's "Chat name" setting (presenter_<n>_chat) into _links.
func _parse_links() -> void:
	_links.clear()
	for n in range(1, AppState.PRESENTER_COUNT + 1):
		var arr: Array = []
		for part in String(AppState.get_setting(AppState.presenter_key(n, "chat"))).split(",", false):
			var p := part.strip_edges().to_lower()
			var plat := ""
			var colon := p.find(":")
			if colon > 0 and LINK_PLATFORMS.has(p.substr(0, colon).strip_edges()):
				plat = LINK_PLATFORMS[p.substr(0, colon).strip_edges()]
				p = p.substr(colon + 1).strip_edges()
			p = p.trim_prefix("@")
			if p != "":
				arr.append({"platform": plat, "name": p})
		if not arr.is_empty():
			_links[n] = arr


## After a presenter's link or on-set switch changes: the right person on each spot.
func _reconcile_presenters() -> void:
	if _mirror:
		return
	var changed := false
	for n: int in _presenter_slot.keys():
		var ps := int(_presenter_slot[n])
		if ps >= _slots.size():
			continue
		var k := _slots[ps]
		if k != "" and _presenter_spot_for(_members[k]) != ps:
			_unseat(ps, false)        # a regular chatter again: seated on their next message
			changed = true
		if _slots[ps] != "":
			continue
		for m: Dictionary in _members.values():
			if _presenter_spot_for(m) == ps:
				if int(m["slot"]) >= 0:
					_unseat(int(m["slot"]), false)
				_seat(m, ps, false)
				changed = true
				break
	if _fill_from_crowd():
		changed = true
	if changed:
		_emit_count()


## Re-reads the lists and re-seats people when one of the audience settings changes.
func _on_setting_changed(key: String, _value: Variant) -> void:
	if key.begins_with("presenter_") and (key.ends_with("_chat") or key.ends_with("_on")):
		_parse_links()
		_reconcile_presenters()
	elif key == "seating_plan":
		_parse_plan()
		reseat_by_plan()
	elif key == "seating_by_platform" or key == "seating_strict":
		reseat_by_plan()
	elif key == "audience_reserved" or key == "audience_reserved_hold":
		if not _mirror:
			_parse_reserved()
			_apply_reserved()
	elif key == "audience_color_by" or key.begins_with("platform_color_"):
		_recolor_all()
		EventBus.seating_changed.emit()
	elif key == "audience_crowd_max":
		_enforce_crowd_cap()
	elif key == "audience_crowd_move_down" and bool(AppState.get_setting(key)):
		if _fill_from_crowd():
			_emit_count()
	elif key == "audience_ignore":
		_parse_ignore()
	elif key == "audience_hide_avatars":
		_parse_hidden_avatars()
		_refresh_all_seats()
	elif key == "audience_avatars":
		_refresh_all_seats()


# ── Reserved seats ───────────────────────────────────────────
## A regular's own seat (Seating tab > Reserved seats, or a guest's ask in a co-stream). When they
## chat they go straight to it, moving whoever sits there to another seat. With
## "audience_reserved_hold" on, nobody else takes it while they're away. Reservations are per room
## and live in the "audience_reserved" setting (JSON, see AppState.DEFAULTS); people are matched by
## platform group + display name or login, so they keep their seat between streams.
## In a shared co-stream audience the host seats everyone, so the host's reservations apply on
## every PC; a guest's chart shows them (mirror_reserved) and asks through NetSession.ask_reserve.

## Most reservations kept per room (the setting is saved with every change).
const RESERVE_MAX: int = 200


## "platform:name" in lower case without "@", the way reservations are looked up.
static func _who_key(platform: String, who: String) -> String:
	return "%s:%s" % [platform, who.strip_edges().trim_prefix("@").to_lower()]


## Every room's reservations from the setting: {room id: {slot text: {platform, name, by}}}.
func _all_reserved() -> Dictionary:
	var raw := String(AppState.get_setting("audience_reserved")).strip_edges()
	if raw == "":
		return {}
	var data: Variant = JSON.parse_string(raw)
	if data is Dictionary:
		return data
	return {}


## Reads this room's reservations into _reserved / _reserved_by_who (on room load and setting change).
func _parse_reserved() -> void:
	var room := _capacity_room if _capacity_room != "" else String(AppState.get_setting("room_id"))
	var mine: Variant = _all_reserved().get(room, {})
	_set_reserved(room, mine if mine is Dictionary else {})


## Fills _reserved from {slot text or int: {platform, name, by}}, checking every entry (a mirror's
## list comes from another PC).
func _set_reserved(room: String, raw: Dictionary) -> void:
	_reserved.clear()
	_reserved_by_who.clear()
	_reserved_room = room
	for k: Variant in raw.keys():
		var slot := int(k) if (k is int or String(k).is_valid_int()) else -1
		var e: Variant = raw[k]
		if slot < 0 or not e is Dictionary or _reserved.size() >= RESERVE_MAX:
			continue
		var r := {"platform": platform_group(String((e as Dictionary).get("platform", "other"))),
			"name": String((e as Dictionary).get("name", "")).strip_edges().left(40),
			"by": String((e as Dictionary).get("by", "")).left(40)}
		if String(r["name"]) == "":
			continue
		_reserved[slot] = r
		_reserved_by_who[_who_key(String(r["platform"]), String(r["name"]))] = slot
	EventBus.seating_changed.emit()


## Writes this room's reservations back to the setting (other rooms' are kept); its
## setting_changed reparses and seats anyone affected.
func _save_reserved(mine: Dictionary) -> void:
	var all := _all_reserved()
	var out := {}
	for slot: int in mine.keys():
		out[str(slot)] = mine[slot]
	if out.is_empty():
		all.erase(_capacity_room)
	else:
		all[_capacity_room] = out
	AppState.set_setting("audience_reserved", JSON.stringify(all) if not all.is_empty() else "")


## The reserved seat of member m in this room, or -1.
func _reserved_slot_of(m: Dictionary) -> int:
	var p := String(m.get("platform", "other"))
	var slot := int(_reserved_by_who.get(_who_key(p, String(m.get("name", ""))), -1))
	if slot < 0 and String(m.get("username", "")) != "":
		slot = int(_reserved_by_who.get(_who_key(p, String(m["username"])), -1))
	return slot if slot < _slots.size() else -1


## Is the person sitting in this slot the one it's reserved for?
func _owner_sits(slot: int) -> bool:
	if not _reserved.has(slot) or _slots[slot] == "" or not _members.has(_slots[slot]):
		return false
	return _reserved_slot_of(_members[_slots[slot]]) == slot


## A reserved seat kept empty for its owner (hold on): _free_slot and the re-seating skip it.
func _held(slot: int) -> bool:
	return _reserved.has(slot) and bool(AppState.get_setting("audience_reserved_hold"))


## Puts m in their reserved seat if they have one here. Whoever sits there instead moves to
## another free seat (or waits for one). Returns true when m ends up in it.
func _take_reserved(m: Dictionary) -> bool:
	if _mirror:
		return false
	var rs := _reserved_slot_of(m)
	if rs < 0 or get_slot_kind(rs) == KIND_PRESENTER:
		return false
	if int(m["slot"]) == rs:
		return true
	var bumped: Dictionary = {}
	if _slots[rs] != "":
		bumped = _members.get(_slots[rs], {})
		_unseat(rs, false)
	if int(m["slot"]) >= 0:
		_move(int(m["slot"]), rs)
	else:
		_seat(m, rs, true)
	if not bumped.is_empty():
		var s := _free_slot(_group_of(bumped))
		if s >= 0:
			_seat(bumped, s, true)
	return true


## After the reservations change: owners who are here take their seats.
func _apply_reserved() -> void:
	if _mirror or _slots.is_empty():
		return
	var moved := false
	for m: Dictionary in _members.values():
		if _reserved_slot_of(m) >= 0 and _presenter_spot_for(m) < 0 and int(m["slot"]) != _reserved_slot_of(m):
			moved = _take_reserved(m) or moved
	if moved:
		_emit_count()


## Reserves slot for the chatter sitting in it now. by: who asked ("" = this PC's streamer).
## Returns the chatter's name, or "" when the seat is empty, a podium or already theirs.
## A person has one reserved seat per room: an older one is given up.
func reserve_seat(slot: int, by: String = "") -> String:
	if _mirror or slot < 0 or slot >= _slots.size() or _slots[slot] == "" or get_slot_kind(slot) == KIND_PRESENTER:
		return ""
	var m: Dictionary = _members.get(_slots[slot], {})
	if m.is_empty():
		return ""
	var mine := _reserved.duplicate(true)
	var old := _reserved_slot_of(m)
	if old >= 0:
		mine.erase(old)
	if not mine.has(slot) and mine.size() >= RESERVE_MAX:
		return ""
	mine[slot] = {"platform": String(m.get("platform", "other")), "name": String(m["name"]), "by": by.left(40)}
	_save_reserved(mine)
	return String(m["name"])


## Reserves the seat of whoever is sitting there by this name (Seating tab's name box).
## Returns the name, or "" when nobody by that name has a seat.
func reserve_seat_of(who: String, by: String = "") -> String:
	var slot := find_slot_by_name(who)
	return reserve_seat(slot, by) if slot >= 0 else ""


## Gives up the reservation of a slot. Returns the name it was kept for ("" = none).
func unreserve_seat(slot: int) -> String:
	if _mirror or not _reserved.has(slot):
		return ""
	var mine := _reserved.duplicate(true)
	var who := String(mine[slot]["name"])
	mine.erase(slot)
	_save_reserved(mine)
	return who


## A slot's reservation {platform, name, by}, or {} when it has none.
func get_reservation(slot: int) -> Dictionary:
	return _reserved.get(slot, {}) if _reserved_room == _capacity_room else {}


## The reserved seats of the room shown, for the Seating tab's list: [{slot, platform, name, by,
## section, here}] (here = the owner sits in it now), by section and seat.
func get_reservations() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if _reserved_room != _capacity_room:
		return out
	for slot: int in _reserved.keys():
		if slot >= _slots.size():
			continue
		var r: Dictionary = _reserved[slot]
		var here := _slots[slot] != "" and _members.has(_slots[slot]) \
			and String(_members[_slots[slot]]["name"]).to_lower() == String(r["name"]).to_lower()
		out.append({"slot": slot, "platform": r["platform"], "name": r["name"], "by": r["by"],
			"section": get_section(slot), "here": here})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["slot"]) < int(b["slot"]))
	return out


## Host: this room's reservations for the guests (NetSession sends them with the roster).
func wire_reserved() -> Dictionary:
	return {"room": _capacity_room, "list": get_reservations()}


## Mirror: the host's reservations for a room (drawn on the seating chart and listed; the host
## does the seating). An entry for another room than the one shown is kept until it loads.
func mirror_reserved(room: String, list: Array) -> void:
	if not _mirror:
		return
	var raw := {}
	for e: Variant in list.slice(0, RESERVE_MAX):
		if e is Dictionary and (e as Dictionary).get("slot") is int:
			raw[int(e["slot"])] = e
	_set_reserved(room.left(80), raw)


# ── Streaming together ───────────────────────────────────────
## Guest: show the host's roster instead of seating this PC's own chat (or go back to normal).
func set_mirror(on: bool) -> void:
	if on == _mirror:
		return
	clear()
	_mirror = on
	_pending_roster = {}
	if on:
		_set_reserved("", {})       # the host's arrive with the roster
	else:
		_parse_reserved()


## True on a guest that shows the host's roster (see set_mirror).
func is_mirror() -> bool:
	return _mirror


## Host: give each of `count` streamers' viewers their own sections (0 or 1 = no areas). The main
## seats split by quadrant (2 streamers: left / right; 4: a quadrant each), each crowd level into
## `count` runs of neighbouring sections. Everyone is moved to their area right away.
func set_streamer_areas(count: int) -> void:
	count = clampi(count, 0, 4)
	if count == _area_count:
		return
	_area_count = count
	_area_cache.clear()
	reseat_by_plan()


## The streamer index whose viewers sit in this section, or -1 (no areas / unknown section).
## Worked out once per room and kept in _area_cache.
func _area_of_section(id: String) -> int:
	if _area_count < 2 or id == "":
		return -1
	if _area_cache.is_empty():
		var by_level: Dictionary = {}
		for sec in get_sections():
			var sid := String(sec["id"])
			if int(sec["kind"]) == KIND_SEAT:
				var q := clampi(int(sid.substr(1)) - 1, 0, 3)       # Q1 front left .. Q4 back right
				var quad_area := {2: [0, 1, 0, 1], 3: [0, 1, 2, 2], 4: [0, 1, 2, 3]}
				_area_cache[sid] = int((quad_area[_area_count] as Array)[q])
			else:
				@warning_ignore("integer_division")
				var level := int(sid) / 100
				if not by_level.has(level):
					by_level[level] = []
				(by_level[level] as Array).append(sid)
		for level: int in by_level.keys():
			var ids: Array = by_level[level]
			ids.sort_custom(func(x: String, y: String) -> bool: return int(x) < int(y))
			for k in ids.size():
				@warning_ignore("integer_division")
				_area_cache[ids[k]] = mini(k * _area_count / ids.size(), _area_count - 1)
	return int(_area_cache.get(id, -1))


## Host: everyone seated, for the guests: [{slot, m}] (m: wire_member()).
func get_roster() -> Array:
	var out: Array = []
	for i in _slots.size():
		if _slots[i] != "" and _members.has(_slots[i]):
			out.append({"slot": i, "m": wire_member(i)})
	return out


## A short check of who sits where in the current room (MD5 of "room|slot:key;..."), the same on
## the host and on a guest that mirrors it correctly. NetSession's audience check compares the
## host's with the guest's every few seconds (AUD_CHECK_GAP) and resends the whole roster when
## they differ. "" on a mirror that is still waiting for its room to load (a roster is pending).
func roster_fingerprint() -> String:
	if _mirror and not _pending_roster.is_empty():
		return ""
	var parts := PackedStringArray([_capacity_room])
	for i in _slots.size():
		if _slots[i] != "":
			parts.append("%d:%s" % [i, _slots[i]])
	return "|".join(parts).md5_text()


## The room this audience's seats belong to right now (a mirror ignores seating for other rooms).
func seats_room() -> String:
	return _capacity_room


## Host: what a guest needs to draw the person in a seat ({} = empty seat).
func wire_member(slot: int) -> Dictionary:
	if slot < 0 or slot >= _slots.size() or _slots[slot] == "" or not _members.has(_slots[slot]):
		return {}
	var m: Dictionary = _members[_slots[slot]]
	return {"key": String(m["key"]), "name": String(m["name"]), "username": String(m.get("username", "")),
		"platform": String(m.get("platform", "other")), "hex": String(m.get("hex", "")), "style": int(m["style"]),
		"color": m["color"], "avatar": _web_avatar(m), "title": String(m.get("title", "")),
		"roles": String(m.get("roles", "")), "streamer": int(m.get("streamer", 0))}


## Mirror: the host's whole roster for a room (it waits if this PC hasn't loaded that room yet).
func mirror_roster(room: String, list: Array) -> void:
	if not _mirror:
		return
	if room != _capacity_room or room != String(AppState.get_setting("room_id")):
		_pending_roster = {"room": room, "list": list}
		return
	for i in _slots.size():
		if _slots[i] != "":
			_unseat(i, true)
	_members.clear()
	for e: Variant in list:
		if e is Dictionary and (e as Dictionary).get("slot") is int and (e as Dictionary).get("m") is Dictionary:
			mirror_seat(room, int(e["slot"]), e["m"], false)
	_emit_count()
	EventBus.seating_changed.emit()


## Mirror: the host seated someone (wm from wire_member). Ignored if it's for another room.
## The mirror_* functions are called by NetSession's _net_aud_* RPCs; keep them in step with it.
func mirror_seat(room: String, slot: int, wm: Dictionary, notify: bool = true) -> void:
	if not _mirror or room != _capacity_room or slot < 0 or slot >= _slots.size():
		return
	var key := String(wm.get("key", "")).left(120)
	if key == "":
		return
	if _slots[slot] != "":
		_unseat(slot, true)
	if _members.has(key) and int(_members[key]["slot"]) >= 0:
		_unseat(int(_members[key]["slot"]), true)
	var m := {"key": key, "slot": -1, "last": Time.get_unix_time_from_system()}
	_apply_wire(m, wm)
	_members[key] = m
	_seat(m, slot, notify)
	if notify:
		EventBus.seating_changed.emit()


## Mirror: the host's chatter in this slot left.
func mirror_leave(room: String, slot: int) -> void:
	if _mirror and room == _capacity_room and slot >= 0 and slot < _slots.size() and _slots[slot] != "":
		_unseat(slot, true)
		_emit_count()
		EventBus.seating_changed.emit()


## Mirror: something about the person in this slot changed (picture, title ...).
func mirror_update(room: String, slot: int, wm: Dictionary) -> void:
	if not _mirror or room != _capacity_room or slot < 0 or slot >= _slots.size() or _slots[slot] == "":
		return
	_apply_wire(_members[_slots[slot]], wm)
	EventBus.audience_updated.emit(slot)


## parts: Strings and emote Dictionaries {url, name, maybe still} (only pictures on the big chat
## sites are kept, NetLinks.picture_ok; an emote from anywhere else is dropped), and
## maybe leading {tint} (how the bubble stands out) and {reply_to, quote} (who the message answers).
func mirror_speak(room: String, slot: int, parts: Array) -> void:
	if not _mirror or room != _capacity_room or slot < 0 or slot >= _slots.size() or _slots[slot] == "":
		return
	var clean: Array = []
	for part: Variant in parts.slice(0, 80):
		if part is String:
			clean.append(String(part).left(MAX_TEXT))
		elif part is Dictionary and (part as Dictionary).has("reply_to") and _only_markers(clean):
			clean.append({"reply_to": String(part["reply_to"]).left(60), "quote": String(part.get("quote", "")).left(120)})
		elif part is Dictionary and String((part as Dictionary).get("tint", "")) in TINTS and clean.is_empty():
			clean.append({"tint": String(part["tint"])})
		elif part is Dictionary and NetLinks.picture_ok(String((part as Dictionary).get("url", ""))):
			var url := String(part["url"])
			var item := {"url": url, "name": String(part.get("name", "")).left(60)}
			var still := String(part.get("still", ""))
			if NetLinks.picture_ok(still):
				EmoteCache.set_fallback(url, still)
				item["still"] = still
			clean.append(item)
		elif part is Dictionary and (part as Dictionary).has("url") and String(part.get("name", "")) != "":
			clean.append(String(part["name"]).left(60))     # (an emote from another site: its name as text)
	if not clean.is_empty():
		var words := PackedStringArray()
		for part: Variant in clean:
			if part is String:
				words.append(String(part))
		if not words.is_empty() and _members.has(_slots[slot]):
			_members[_slots[slot]]["said"] = " ".join(words).left(MAX_TEXT)
		EventBus.audience_spoke.emit(slot, clean)


## True while a parts list holds only leading markers ({tint}) so far.
func _only_markers(parts: Array) -> bool:
	return parts.all(func(p: Variant) -> bool: return p is Dictionary and (p as Dictionary).has("tint"))


## The picture link a guest's PC can download: the platform's https link, not Stream Core's local copy.
func _web_avatar(m: Dictionary) -> String:
	var web := String(m.get("avatar_web", ""))
	if web != "":
		return web
	var avatar := String(m.get("avatar", ""))
	return avatar if avatar.begins_with("https://") else ""


## Copies a wire_member dictionary from the network into member m. Everything is length-capped
## and only pictures on the big chat sites are kept (NetLinks.picture_ok), because it comes from
## another PC and this PC downloads the picture (a link to someone's own server would show it
## this PC's real address).
func _apply_wire(m: Dictionary, wm: Dictionary) -> void:
	m["name"] = String(wm.get("name", "?")).left(40)
	m["username"] = String(wm.get("username", "")).left(40)
	m["platform"] = platform_group(String(wm.get("platform", "other")))
	m["hex"] = String(wm.get("hex", "")).left(9)
	m["style"] = clampi(int(wm.get("style", 0)), 0, BUBBLE_STYLES - 1)
	m["color"] = wm["color"] if wm.get("color") is Color else color_for(String(m["name"]), String(m["hex"]), String(m["platform"]))
	var avatar := String(wm.get("avatar", ""))
	m["avatar"] = avatar if NetLinks.picture_ok(avatar) else ""
	m["title"] = String(wm.get("title", "")).left(40)
	# whose chat they came from (0 = the host): AudienceStyle draws them in that streamer's looks
	# when "Viewers keep their streamer's looks" is on
	m["streamer"] = clampi(int(wm.get("streamer", 0)), 0, 8)
	m["roles"] = roles_of({"is_mod": String(wm.get("roles", "")).contains("mod"),
		"is_vip": String(wm.get("roles", "")).contains("vip"), "is_subscriber": String(wm.get("roles", "")).contains("sub")})
