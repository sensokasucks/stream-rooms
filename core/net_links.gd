class_name NetLinks
extends RefCounted
## Which web addresses may arrive from another PC in a co-stream and then be fetched here.
## Fetching a picture or video from an address someone else picked tells that server this PC's
## real IP address. A guest could put their own server's address in a chat picture or emote, and
## so learn the host's (and the other guests') address, which "Hide my address" promises to hide.
## So an address that came over the network is only fetched when it points at one of the big chat
## and video sites below: they serve everyone's pictures, nobody in the session runs them.
## Callers:
##   NetSession._guest_chat_from / _net_guest_user (host: a guest's chatter pictures and emotes),
##   AudienceManager._apply_wire / mirror_speak (guest: the host's shared audience),
##   NetSession._host_video_request / _net_request / _guest_load_video (videos while hiding),
##   EmoteCache._on_done (follows a redirect only when it stays on these sites).
## Keep PICTURE_HOSTS in step with the picture hosts Stream Core's adapters send
## (fridge-stream-core adapters/: Twitch, Kick, YouTube, 7TV, BetterTTV, FrankerFaceZ).

## Sites chat pictures (profile pictures, emotes, badges) come from. A host matches when it is
## one of these or ends in "." + one of these (so "yt3.ggpht.com" matches "ggpht.com").
const PICTURE_HOSTS: Array[String] = [
	"jtvnw.net",               # Twitch: static-cdn.jtvnw.net (emotes, badges, profile pictures)
	"kick.com",                # Kick: files.kick.com (emotes, profile pictures)
	"ggpht.com",               # YouTube: yt3 / yt4.ggpht.com (profile pictures, member emoji)
	"googleusercontent.com",   # YouTube: yt3 / lh3.googleusercontent.com
	"ytimg.com",               # YouTube: i.ytimg.com (thumbnails)
	"gstatic.com",             # YouTube: www.gstatic.com / fonts.gstatic.com (chat emoji)
	"7tv.app",                 # 7TV: cdn.7tv.app
	"betterttv.net",           # BetterTTV: cdn.betterttv.net
	"frankerfacez.com",        # FrankerFaceZ: cdn.frankerfacez.com
]

## Sites a shared video link may point at while "Hide my address" is on. Every PC downloads the
## video itself with yt-dlp, so a link to anybody's own server would show it everyone's address.
const VIDEO_HOSTS: Array[String] = [
	"youtube.com", "youtu.be", "youtube-nocookie.com",
	"twitch.tv",
	"kick.com",
	"vimeo.com",
]

## The plain names of VIDEO_HOSTS for the streamer's message (keep in step with VIDEO_HOSTS).
const VIDEO_SITES_TEXT: String = "YouTube, Twitch, Kick or Vimeo"


## The host part of an http(s) address, lower case, without user, port or path ("" if there is
## none or the address isn't http(s)).
static func host_of(url: String) -> String:
	var rest := ""
	if url.begins_with("https://"):
		rest = url.substr(8)
	elif url.begins_with("http://"):
		rest = url.substr(7)
	else:
		return ""
	for stop in ["/", "?", "#", "\\"]:
		var i := rest.find(stop)
		if i >= 0:
			rest = rest.left(i)
	# "user:pass@host" would hide the real host behind a known-looking user part
	var at := rest.rfind("@")
	if at >= 0:
		rest = rest.substr(at + 1)
	if rest.begins_with("["):
		return ""                  # an IPv6 address is never one of the sites
	var colon := rest.find(":")
	if colon >= 0:
		rest = rest.left(colon)
	return rest.to_lower().trim_suffix(".")


## True when `host` is one of `sites` or a part of one (see PICTURE_HOSTS).
static func host_in(host: String, sites: Array[String]) -> bool:
	if host == "":
		return false
	for s in sites:
		if host == s or host.ends_with("." + s):
			return true
	return false


## True for an https address on one of the PICTURE_HOSTS, short enough and with no blanks or
## control characters. Anything else that came over the network is dropped (shown without a
## picture, or as its emote name).
static func picture_ok(url: String) -> bool:
	if not url.begins_with("https://") or url.length() > 500:
		return false
	for c in url:
		if c.unicode_at(0) <= 32:
			return false
	return host_in(host_of(url), PICTURE_HOSTS)


## True for an http(s) address on one of the VIDEO_HOSTS (see there).
static func video_ok(url: String) -> bool:
	return host_in(host_of(url), VIDEO_HOSTS)
