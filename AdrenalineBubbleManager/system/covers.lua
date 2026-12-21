--[[

    Licensed by Creative Commons Attribution-ShareAlike 4.0
   http://creativecommons.org/licenses/by-sa/4.0/

   Designed By Gdljjrod & DevDavisNunez.
   Collaborators: BaltaR4 & Wzjk.

]]

covers = {}
covers.dir = "ux0:data/ABM/covers/"
covers.index_path = "ux0:data/ABM/umd_discs.json"
covers.default_index_url = "https://uinelj.github.io/abm-images/umd_discs.json"
covers.bundled_index = "resources/umd_discs.json"
covers.index = nil
covers.index_attempted = false
covers.missing = {}
covers.log_path = "ux0:data/ABM/covers_log.txt"

files.mkdir(covers.dir)

local function clog(line)
	local f = io.open(covers.log_path, "a")
	if f then
		f:write(os.date("%H:%M:%S") .. " | " .. tostring(line) .. "\n")
		f:close()
	end
end
covers.log = clog

-- Optional ScreenScraper fallback media types for UMD / CD disc art.
local DISC_MEDIA_TYPES = { "support-2D", "support-texture" }
local SS_API_URL = "https://api.screenscraper.fr/api2/jeuInfos.php"
local DEFAULT_LAUNCHBOX_BASE = "https://images.launchbox-app.com/"

-- Normalize a game serial/DISC_ID (e.g. "ULUS-10041" -> "ULUS10041").
function covers.normalize_id(gameid)
	if not gameid then return nil end
	local id = tostring(gameid):upper():gsub("[%s%-_]", "")
	if not id:match("^[A-Z0-9]+$") or #id < 9 or #id > 10 then
		return nil
	end
	return id
end

-- Normalize a game title to match keys produced by tools/build_disc_index.py.
function covers.normalize_title(s)
	if not s then return "" end
	local t = tostring(s):lower()
	-- Strip file extension if caller passed a filename
	t = t:gsub("%.iso$", ""):gsub("%.cso$", ""):gsub("%.pbp$", ""):gsub("%.dax$", ""):gsub("%.zso$", "")
	-- Strip parenthetical / bracketed tags such as "(USA)", "(En,Fr,De)", "[v1.01]"
	t = t:gsub("%s*%b()", "")
	t = t:gsub("%s*%b[]", "")
	-- Remove punctuation and whitespace
	t = t:gsub("[^a-z0-9]+", "")
	return t
end

-- Convert "ULUS10041" -> "ULUS-10041" (ScreenScraper's standard serialnum format).
function covers.dash_id(id)
	if not id or #id < 9 then return id end
	local prefix, num = id:match("^([A-Z]+)(%d+)$")
	if prefix and num then
		return prefix .. "-" .. num
	end
	return id
end

-- Guess preferred ScreenScraper region code from Sony disc ID prefix.
local function preferred_regions(id)
	local c = id and id:sub(3, 3) or ""
	if c == "U" then return { "us", "wor", "eu", "ss", "jp" }
	elseif c == "E" then return { "eu", "fr", "en", "de", "es", "wor", "us", "ss", "jp" }
	elseif c == "J" then return { "jp", "asi", "wor", "us", "eu", "ss" }
	elseif c == "K" then return { "kr", "asi", "jp", "wor", "us", "ss" }
	elseif c == "A" or c == "H" then return { "asi", "jp", "wor", "us", "ss" }
	end
	return { "wor", "us", "eu", "jp", "ss" }
end

local function urlencode(str)
	if not str then return "" end
	str = tostring(str):gsub("\n", "\r\n")
	str = str:gsub("([^%w%-_%.~])", function(c)
		return string.format("%%%02X", string.byte(c))
	end)
	return str
end

-- Check that a downloaded file is a real PNG or JPEG image (not a 404/error text body).
function covers.is_valid_image(path)
	if not path or not files.exists(path) then return false end
	local sz = files.size(path)
	if not sz or sz < 128 then return false end

	local fp = io.open(path, "rb")
	if not fp then return false end
	local header = fp:read(4)
	fp:close()

	if not header or #header < 3 then return false end
	return header == "\137PNG" or header:sub(1, 3) == "\255\216\255"
end

function covers.get_cached_path(gameid)
	local id = covers.normalize_id(gameid)
	if not id then return nil end
	local path = covers.dir .. id .. ".png"
	if covers.is_valid_image(path) then
		return path
	end
	return nil
end

function covers.get_cached(gameid)
	local path = covers.get_cached_path(gameid)
	if not path then return nil end
	return image.load(path)
end

-- Download an image URL to dest and validate its magic header.
local function download_image(url, dest)
	if not url or url == "" then return false end
	files.delete(dest)
	local ok, res = pcall(http.download, url, dest)
	if not ok then
		clog("download exception: " .. tostring(res))
		files.delete(dest)
		return false
	end
	local status_ok = true
	local status = "?"
	if type(res) == "table" and res.headers and res.headers.status_code then
		status = tostring(res.headers.status_code)
		status_ok = (res.headers.status_code == 200)
	end
	local valid = status_ok and covers.is_valid_image(dest)
	clog(string.format("download status=%s size=%s valid=%s url=%s", status, tostring(files.size(dest)), tostring(valid), tostring(url)))
	if valid then
		return true
	end
	files.delete(dest)
	return false
end

-- Fetch JSON text into RAM (with disk fallback, matching ABM v6.24 resources.lua).
local function http_get_json(url)
	local ok, data, size = pcall(http.down, url)
	if ok and data and size and size > 0 then
		return data
	end
	clog("http.down failed for " .. tostring(url) .. " -> " .. tostring(ok and size or data))

	local tmp = (__PATH_TMP or "ux0:data/ABM/tmp/") .. "disc_lookup.json"
	files.delete(tmp)
	pcall(http.download, url, tmp)
	if files.exists(tmp) then
		local raw = files.read(tmp)
		files.delete(tmp)
		if raw and raw != "" then
			return raw
		end
	end
	clog("http_get_json failed for " .. tostring(url))
	return nil
end

-- Lazy-load the compact LaunchBox disc index (ux0:data/ABM/umd_discs.json,
-- remote [covers] index_url from config.ini, or bundled resources/umd_discs.json).
local function load_index()
	if covers.index then return covers.index end
	if covers.index_attempted then return nil end
	covers.index_attempted = true

	local raw = nil
	if files.exists(covers.index_path) then
		clog("index: using cached " .. covers.index_path)
		raw = files.read(covers.index_path)
	else
		local index_url = ini.read(__PATHINI, "covers", "index_url", covers.default_index_url)
		if index_url and index_url != "" then
			clog("index: fetching " .. tostring(index_url))
			local downloaded = http_get_json(index_url)
			if downloaded and downloaded != "" then
				files.write(covers.index_path, downloaded)
				raw = downloaded
				clog("index: fetched bytes=" .. tostring(#downloaded))
			end
		end
	end

	if (not raw or raw == "") and files.exists(covers.bundled_index) then
		clog("index: using bundled " .. covers.bundled_index)
		raw = files.read(covers.bundled_index)
	end

	if not raw or raw == "" then
		clog("index: no data")
		return nil
	end

	local ok, decoded = pcall(json.decode, raw)
	if ok and type(decoded) == "table" then
		covers.index = decoded
		return covers.index
	end
	clog("index: json.decode failed: " .. tostring(decoded))
	return nil
end

-- Look up a disc image URL from the compact LaunchBox index.
local function lookup_launchbox_url(game_type, title, filename)
	local idx = load_index()
	if not idx then return nil end

	local plat_key = (string.upper(tostring(game_type or "")) == "ME") and "ps1" or "psp"
	local table_plat = idx[plat_key]
	if type(table_plat) != "table" then return nil end

	local base = idx.base or DEFAULT_LAUNCHBOX_BASE
	local candidates = { title, filename }
	for i = 1, #candidates do
		local key = covers.normalize_title(candidates[i])
		if key != "" and table_plat[key] then
			clog(string.format("lookup hit plat=%s key=%s file=%s", plat_key, key, tostring(table_plat[key])))
			return base .. table_plat[key]
		end
	end

	clog(string.format("lookup miss plat=%s title=%s key=%s name=%s", plat_key, tostring(title), covers.normalize_title(title), tostring(filename)))
	return nil
end

-- Read optional ScreenScraper credentials from ux0:data/ABM/config.ini [screenscraper].
local function get_ss_config()
	local devid = ini.read(__PATHINI, "screenscraper", "devid", "")
	local devpassword = ini.read(__PATHINI, "screenscraper", "devpassword", "")
	local softname = ini.read(__PATHINI, "screenscraper", "softname", "AdrenalineBubbleManager")
	local ssid = ini.read(__PATHINI, "screenscraper", "ssid", "")
	local sspassword = ini.read(__PATHINI, "screenscraper", "sspassword", "")

	if devid == "" or devpassword == "" then
		return nil
	end
	if softname == "" then
		softname = "AdrenalineBubbleManager"
	end

	return {
		devid = devid,
		devpassword = devpassword,
		softname = softname,
		ssid = ssid,
		sspassword = sspassword,
	}
end

local function select_disc_media_url(medias, id)
	if type(medias) != "table" or #medias == 0 then return nil end

	local regions = preferred_regions(id)
	local region_rank = {}
	for i = 1, #regions do
		region_rank[regions[i]] = i
	end

	for t = 1, #DISC_MEDIA_TYPES do
		local wanted_type = DISC_MEDIA_TYPES[t]
		local best_url, best_rank = nil, 999

		for i = 1, #medias do
			local m = medias[i]
			if type(m) == "table" and m.type == wanted_type and m.url and m.url != "" then
				local r = string.lower(tostring(m.region or ""))
				local rank = region_rank[r] or 100
				if rank < best_rank then
					best_rank = rank
					best_url = m.url
				end
			end
		end

		if best_url then
			return best_url
		end
	end

	return nil
end

local function query_screenscraper(cfg, systemeid, serial, id)
	local url = SS_API_URL
		.. "?devid=" .. urlencode(cfg.devid)
		.. "&devpassword=" .. urlencode(cfg.devpassword)
		.. "&softname=" .. urlencode(cfg.softname)
		.. "&output=json"
		.. "&systemeid=" .. tostring(systemeid)
		.. "&serialnum=" .. urlencode(serial)

	if cfg.ssid and cfg.ssid != "" and cfg.sspassword and cfg.sspassword != "" then
		url = url
			.. "&ssid=" .. urlencode(cfg.ssid)
			.. "&sspassword=" .. urlencode(cfg.sspassword)
	end

	local raw = http_get_json(url)
	if not raw or raw == "" then return nil end

	local ok, decoded = pcall(json.decode, raw)
	if not ok or type(decoded) != "table" then return nil end

	local resp = decoded.response
	if type(resp) != "table" or type(resp.jeu) != "table" then return nil end

	return select_disc_media_url(resp.jeu.medias, id)
end

-- Download the UMD/CD disc cover for gameid into the local cache if missing.
-- Primary: compact LaunchBox index (no auth).
-- Optional fallback: ScreenScraper API v2 (only if [screenscraper] creds exist).
function covers.fetch(gameid, game_type, title, filename)
	local id = covers.normalize_id(gameid)
	if not id then
		clog("fetch skipped: invalid gameid=" .. tostring(gameid))
		return nil
	end

	local cached = covers.get_cached_path(id)
	if cached then return cached end

	if covers.missing[id] then return nil end

	clog(string.format("fetch id=%s type=%s title=%s name=%s", id, tostring(game_type), tostring(title), tostring(filename)))
	local dest = covers.dir .. id .. ".png"
	local onNetGetFileOld = onNetGetFile
	onNetGetFile = nil

	local found = nil

	-- 1) Primary: LaunchBox compact index -> images.launchbox-app.com (no auth)
	local lb_url = lookup_launchbox_url(game_type, title, filename)
	if lb_url and download_image(lb_url, dest) then
		found = dest
	end

	-- 2) Optional fallback: ScreenScraper API v2 (if credentials configured)
	if not found then
		local cfg = get_ss_config()
		if cfg then
			-- ScreenScraper systemeid: 61 = PSP, 57 = PlayStation (PS1/PSX).
			local systemeid = (string.upper(tostring(game_type or "")) == "ME") and 57 or 61
			local dashed = covers.dash_id(id)
			local media_url = query_screenscraper(cfg, systemeid, dashed, id)
			if not media_url and dashed != id then
				media_url = query_screenscraper(cfg, systemeid, id, id)
			end
			if media_url then
				if not media_url:find("maxwidth=") then
					local sep = media_url:find("?") and "&" or "?"
					media_url = media_url .. sep .. "maxwidth=256&maxheight=256"
				end
				if download_image(media_url, dest) then
					found = dest
				end
			end
		end
	end

	onNetGetFile = onNetGetFileOld

	if not found then
		clog("fetch failed id=" .. id)
		covers.missing[id] = true
	else
		clog("fetch ok id=" .. id .. " path=" .. tostring(found))
	end
	return found
end

function covers.load(gameid, game_type, title, filename)
	local path = covers.fetch(gameid, game_type, title, filename)
	if not path then return nil end
	return image.load(path)
end
