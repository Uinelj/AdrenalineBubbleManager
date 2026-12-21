--[[

    Licensed by Creative Commons Attribution-ShareAlike 4.0
   http://creativecommons.org/licenses/by-sa/4.0/

   Designed By Gdljjrod & DevDavisNunez.
   Collaborators: BaltaR4 & Wzjk.

]]

covers = {}
covers.dir = "ux0:data/ABM/covers/"
covers.cache_dir = covers.dir .. "v2/"
covers.index_path = "ux0:data/ABM/umd_discs.json"
covers.default_index_url = "https://uinelj.github.io/abm-images/umd_discs.json"
covers.bundled_index = "resources/umd_discs.json"
covers.index = nil
covers.index_attempted = false
covers.missing = {}
covers.log_path = "ux0:data/ABM/covers_log.txt"
covers.queued = {}
covers.queued_prio = {}
covers.done = {}
covers.worker_started = false
covers.norm_size = 192
covers.work_size = 256
covers.detect_size = 96
covers.disc_scale = 0.96

files.mkdir("ux0:data/ABM/")
files.mkdir(covers.dir)
files.mkdir(covers.cache_dir)

local function clog(line)
	local f = io.open(covers.log_path, "a")
	if f then
		f:write(os.date("%H:%M:%S") .. " | " .. tostring(line) .. "\n")
		f:close()
	end
end
covers.log = clog

-- Local text I/O helpers so covers.lua works in the background worker too
-- (commons.lua's files.read/files.write wrappers are main-process only).
local function read_text(path, mode)
	local fp = io.open(path, mode or "rb")
	if not fp then return nil end
	local data = fp:read("*a")
	fp:close()
	return data
end

local function write_text(path, data, mode)
	local fp = io.open(path, mode or "wb")
	if not fp then return end
	fp:write(data)
	fp:flush()
	fp:close()
end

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
	local path = covers.cache_dir .. id .. ".png"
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
		local raw = read_text(tmp)
		files.delete(tmp)
		if raw and raw ~= "" then
			return raw
		end
	end
	clog("http_get_json failed for " .. tostring(url))
	return nil
end

-- Lightweight INI reader so this module also works inside the background
-- worker process where app-level helpers are not loaded.
local function config_value(section, key, default)
	local raw = read_text(__PATHINI)
	if not raw then return default end
	raw = raw:gsub("\r", "")
	local want_section = string.lower(section)
	local want_key = string.lower(key)
	local current = nil
	for line in raw:gmatch("[^\n]+") do
		line = line:match("^%s*(.-)%s*$")
		if line ~= "" and line:sub(1, 1) ~= ";" and line:sub(1, 1) ~= "#" then
			local sec = line:match("^%[(.+)%]$")
			if sec then
				current = string.lower(sec:match("^%s*(.-)%s*$"))
			else
				local k, v = line:match("^([^=]+)=(.*)$")
				if k and current == want_section then
					k = string.lower(k:match("^%s*(.-)%s*$"))
					if k == want_key then
						v = v:match("^%s*(.-)%s*$")
						if v ~= "" then
							if (v:sub(1, 1) == '"' and v:sub(-1) == '"') or (v:sub(1, 1) == "'" and v:sub(-1) == "'") then
								v = v:sub(2, -2)
							end
							return v
						end
					end
				end
			end
		end
	end
	return default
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
		raw = read_text(covers.index_path)
	else
		local index_url = config_value("covers", "index_url", covers.default_index_url)
		if index_url and index_url ~= "" then
			clog("index: fetching " .. tostring(index_url))
			local downloaded = http_get_json(index_url)
			if downloaded and downloaded ~= "" then
				write_text(covers.index_path, downloaded)
				raw = downloaded
				clog("index: fetched bytes=" .. tostring(#downloaded))
			end
		end
	end

	if (not raw or raw == "") and files.exists(covers.bundled_index) then
		clog("index: using bundled " .. covers.bundled_index)
		raw = read_text(covers.bundled_index)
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
	if type(table_plat) ~= "table" then return nil end

	local base = idx.base or DEFAULT_LAUNCHBOX_BASE
	local candidates = { title, filename }
	for i = 1, #candidates do
		local key = covers.normalize_title(candidates[i])
		if key ~= "" and table_plat[key] then
			clog(string.format("lookup hit plat=%s key=%s file=%s", plat_key, key, tostring(table_plat[key])))
			return base .. table_plat[key]
		end
	end

	clog(string.format("lookup miss plat=%s title=%s key=%s name=%s", plat_key, tostring(title), covers.normalize_title(title), tostring(filename)))
	return nil
end

-- Read optional ScreenScraper credentials from ux0:data/ABM/config.ini [screenscraper].
local function get_ss_config()
	local devid = config_value("screenscraper", "devid", "")
	local devpassword = config_value("screenscraper", "devpassword", "")
	local softname = config_value("screenscraper", "softname", "AdrenalineBubbleManager")
	local ssid = config_value("screenscraper", "ssid", "")
	local sspassword = config_value("screenscraper", "sspassword", "")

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
	if type(medias) ~= "table" or #medias == 0 then return nil end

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
			if type(m) == "table" and m.type == wanted_type and m.url and m.url ~= "" then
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

	if cfg.ssid and cfg.ssid ~= "" and cfg.sspassword and cfg.sspassword ~= "" then
		url = url
			.. "&ssid=" .. urlencode(cfg.ssid)
			.. "&sspassword=" .. urlencode(cfg.sspassword)
	end

	local raw = http_get_json(url)
	if not raw or raw == "" then return nil end

	local ok, decoded = pcall(json.decode, raw)
	if not ok or type(decoded) ~= "table" then return nil end

	local resp = decoded.response
	if type(resp) ~= "table" or type(resp.jeu) ~= "table" then return nil end

	return select_disc_media_url(resp.jeu.medias, id)
end

---------------------------------------------------------------------------
-- Disc detection / normalization
---------------------------------------------------------------------------

local function median(values)
	local n = #values
	if n == 0 then return nil end
	table.sort(values)
	return values[math.floor((n + 1) / 2)]
end

local function is_shell_pixel(r, g, b, a)
	if a <= 128 then return false end
	local mx = r
	if g > mx then mx = g end
	if b > mx then mx = b end
	local mn = r
	if g < mn then mn = g end
	if b < mn then mn = b end
	return mx >= 195 and (mx - mn) <= 55
end

-- Find the disc circle in a small RGBA buffer. The UMD shell is the bright,
-- low-chroma plastic area outside the artwork circle; PS1 CD images have no
-- shell, in which case the detected inner radius is the disc radius itself.
local function detect_disc(buf, w, h)
	local minx, miny, maxx, maxy = w, h, -1, -1
	local row = 0
	for y = 0, h - 1 do
		for x = 0, w - 1 do
			local a = string.byte(buf, row + x * 4 + 4)
			if a and a > 128 then
				if x < minx then minx = x end
				if x > maxx then maxx = x end
				if y < miny then miny = y end
				if y > maxy then maxy = y end
			end
		end
		row = row + w * 4
	end
	if maxx < minx or maxy < miny then return nil end

	local cx = (minx + maxx + 1) / 2
	local cy = (miny + maxy + 1) / 2
	local outers, inners = {}, {}
	local max_scan = math.floor(w * 0.75)

	for deg = 0, 356, 4 do
		local rad = math.rad(deg)
		local dx, dy = math.cos(rad), math.sin(rad)
		local outer = nil
		for d = max_scan, 1, -1 do
			local x = math.floor(cx + dx * d + 0.5)
			local y = math.floor(cy + dy * d + 0.5)
			if x >= 0 and x < w and y >= 0 and y < h then
				local a = string.byte(buf, (y * w + x) * 4 + 4)
				if a and a > 128 then
					outer = d
					break
				end
			end
		end

		if outer then
			outers[#outers + 1] = outer
			for d = outer, 1, -1 do
				local x = math.floor(cx + dx * d + 0.5)
				local y = math.floor(cy + dy * d + 0.5)
				local base = (y * w + x) * 4 + 1
				local r, g, b, a = string.byte(buf, base, base + 3)
				if not is_shell_pixel(r, g, b, a) then
					local ok = true
					for k = 1, 2 do
						local d2 = d - k
						if d2 > 0 then
							local x2 = math.floor(cx + dx * d2 + 0.5)
							local y2 = math.floor(cy + dy * d2 + 0.5)
							local b2 = (y2 * w + x2) * 4 + 1
							local r2, g2, b3, a2 = string.byte(buf, b2, b2 + 3)
							if is_shell_pixel(r2, g2, b3, a2) then
								ok = false
								break
							end
						end
					end
					if ok then
						inners[#inners + 1] = d
						break
					end
				end
			end
		end
	end

	local inner = median(inners)
	if not inner then return nil end
	return cx, cy, inner, median(outers)
end

-- Center, scale and mask a cover to a uniform transparent-corner disc PNG.
local function normalize_image(src_img, dest_path)
	local SCR = covers.work_size
	local DET = covers.detect_size
	local OUT = covers.norm_size

	local work = src_img:copyscale(SCR, SCR)
	local small = work:copyscale(DET, DET)
	local ok_data, sbuf = pcall(image.data, small)
	if not ok_data or type(sbuf) ~= "string" or #sbuf < DET * DET * 4 then
		return false, "image.data unavailable"
	end

	local cx, cy, rad, outer = detect_disc(sbuf, DET, DET)
	if not cx or not rad or rad < 4 then
		return false, "disc detection failed"
	end

	local scale = SCR / DET
	local cxw = cx * scale
	local cyw = cy * scale
	local radw = rad * scale * covers.disc_scale

	local ok_work, wbuf = pcall(image.data, work)
	if not ok_work or type(wbuf) ~= "string" or #wbuf < SCR * SCR * 4 then
		return false, "image.data work unavailable"
	end

	local OUT_IMG = image.new(OUT, OUT, 0x0)
	local center = (OUT - 1) / 2
	local R = OUT / 2 - 1
	local ratio = radw / R
	local zero = "\0\0\0\0"
	local zero_row = string.rep(zero, OUT)
	local rows = {}
	local src_row_bytes = SCR * 4

	for y = 0, OUT - 1 do
		local dy = y - center
		local span2 = R * R - dy * dy
		if span2 < 0 then
			rows[y + 1] = zero_row
		else
			local span = math.sqrt(span2)
			local x0 = math.floor(center - span)
			if x0 < 0 then x0 = 0 end
			local x1 = math.ceil(center + span)
			if x1 > OUT - 1 then x1 = OUT - 1 end

			local parts = {}
			if x0 > 0 then parts[#parts + 1] = string.rep(zero, x0) end

			local sy = math.floor(cyw + dy * ratio + 0.5)
			if sy < 0 then sy = 0 elseif sy >= SCR then sy = SCR - 1 end
			local rowbase = sy * src_row_bytes

			for x = x0, x1 do
				local dx = x - center
				if dx * dx + dy * dy <= R * R then
					local sx = math.floor(cxw + dx * ratio + 0.5)
					if sx < 0 then sx = 0 elseif sx >= SCR then sx = SCR - 1 end
					local idx = rowbase + sx * 4 + 1
					parts[#parts + 1] = string.sub(wbuf, idx, idx + 3)
				else
					parts[#parts + 1] = zero
				end
			end

			if x1 < OUT - 1 then parts[#parts + 1] = string.rep(zero, OUT - 1 - x1) end
			rows[y + 1] = table.concat(parts)
		end

		if y % 16 == 15 then os.delay(1) end
	end

	local outbuf = table.concat(rows)
	local ok_set = pcall(image.data, OUT_IMG, outbuf)
	if not ok_set then
		return false, "image.data set failed"
	end

	image.save(OUT_IMG, dest_path, 1)
	return true, string.format("c=(%.1f,%.1f) r=%.1f/%.1f", cxw, cyw, radw, outer and (outer * scale) or 0)
end

local function raw_extension(url)
	local u = string.lower(tostring(url or ""))
	if u:match("%.jpe?g$") then return ".jpg" end
	return ".png"
end

local function make_temp_prefix(id)
	return covers.dir .. id .. "_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
end

-- Download, detect and normalize a disc cover into the local cache.
function covers.fetch_now(gameid, game_type, title, filename)
	local id = covers.normalize_id(gameid)
	if not id then
		clog("fetch skipped: invalid gameid=" .. tostring(gameid))
		return nil
	end

	local cached = covers.get_cached_path(id)
	if cached then return cached end

	if covers.missing[id] then return nil end

	clog(string.format("fetch id=%s type=%s title=%s name=%s", id, tostring(game_type), tostring(title), tostring(filename)))
	local dest = covers.cache_dir .. id .. ".png"
	local onNetGetFileOld = onNetGetFile
	onNetGetFile = nil

	local found = nil

	local function install_image(raw_path, url)
		local img = image.load(raw_path)
		if not img then
			clog("image.load failed id=" .. id .. " raw=" .. tostring(raw_path))
			return false
		end

		if files.exists(dest) then files.delete(dest) end
		local ok_norm, info = normalize_image(img, dest)
		if not ok_norm then
			clog("normalize failed id=" .. id .. " reason=" .. tostring(info) .. " -> raw fallback")
			local fallback = img:copyscale(covers.norm_size, covers.norm_size)
			image.save(fallback, dest, 1)
		else
			clog("normalize ok id=" .. id .. " " .. tostring(info) .. " url=" .. tostring(url))
		end
		return covers.is_valid_image(dest)
	end

	-- 1) Primary: LaunchBox compact index -> images.launchbox-app.com (no auth)
	local lb_url = lookup_launchbox_url(game_type, title, filename)
	if lb_url then
		local raw = make_temp_prefix(id) .. ".raw" .. raw_extension(lb_url)
		if download_image(lb_url, raw) then
			if install_image(raw, lb_url) then
				found = dest
			end
		end
		files.delete(raw)
	end

	-- 2) Optional fallback: ScreenScraper API v2 (if credentials configured)
	if not found then
		local cfg = get_ss_config()
		if cfg then
			-- ScreenScraper systemeid: 61 = PSP, 57 = PlayStation (PS1/PSX).
			local systemeid = (string.upper(tostring(game_type or "")) == "ME") and 57 or 61
			local dashed = covers.dash_id(id)
			local media_url = query_screenscraper(cfg, systemeid, dashed, id)
			if not media_url and dashed ~= id then
				media_url = query_screenscraper(cfg, systemeid, id, id)
			end
			if media_url then
				if not media_url:find("maxwidth=") then
					local sep = media_url:find("?") and "&" or "?"
					media_url = media_url .. sep .. "maxwidth=256&maxheight=256"
				end
				local raw = make_temp_prefix(id) .. ".raw" .. raw_extension(media_url)
				if download_image(media_url, raw) then
					if install_image(raw, media_url) then
						found = dest
					end
				end
				files.delete(raw)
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

function covers.fetch(gameid, game_type, title, filename)
	return covers.fetch_now(gameid, game_type, title, filename)
end

function covers.load(gameid, game_type, title, filename)
	local path = covers.fetch_now(gameid, game_type, title, filename)
	if not path then return nil end
	return image.load(path)
end

---------------------------------------------------------------------------
-- Asynchronous cover prefetch worker
---------------------------------------------------------------------------

function covers.start_worker()
	if covers.worker_started then return end
	covers.worker_started = true
	COVERS_PORT = channel.new("COVERS_PORT")
	COVERS_PRIORITY = channel.new("COVERS_PRIORITY")
	COVERS_DONE = channel.new("COVERS_DONE")
	clog("worker: starting")
	thread.new("system/thread_covers.lua")
end

function covers.request(entry, priority)
	if not entry then return end
	local id = covers.normalize_id(entry.gameid)
	if not id then return end
	if covers.get_cached_path(id) then return end
	if covers.done[id] == true then return end

	if priority then
		if covers.queued_prio[id] then return end
		covers.start_worker()
		covers.queued_prio[id] = true
		covers.queued[id] = true
		local msg = { gameid = id, gtype = entry.type, title = entry.title, name = entry.name }
		COVERS_PRIORITY:push(msg)
	else
		if covers.queued[id] then return end
		covers.start_worker()
		covers.queued[id] = true
		local msg = { gameid = id, gtype = entry.type, title = entry.title, name = entry.name }
		COVERS_PORT:push(msg)
	end
end

function covers.prefetch(list)
	if __COVER ~= 1 or type(list) ~= "table" or #list == 0 then return end
	for i = 1, #list do
		local e = list[i]
		if e and e.type ~= "MG" and e.type ~= "PG" then
			covers.request(e, false)
		end
	end
end

function covers.poll_done()
	if not COVERS_DONE then return end
	while COVERS_DONE:available() > 0 do
		local msg = COVERS_DONE:pop()
		if type(msg) == "table" and msg.id then
			covers.done[msg.id] = (msg.ok == 1)
			covers.queued_prio[msg.id] = nil
		end
	end
end

function covers.get_done(gameid)
	local id = covers.normalize_id(gameid)
	if not id then return nil end
	return covers.done[id]
end
