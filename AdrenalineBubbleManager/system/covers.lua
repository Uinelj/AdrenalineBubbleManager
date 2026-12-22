--[[

    Licensed by Creative Commons Attribution-ShareAlike 4.0
   http://creativecommons.org/licenses/by-sa/4.0/

   Designed By Gdljjrod & DevDavisNunez.
   Collaborators: BaltaR4 & Wzjk.

]]

covers = {}
covers.dir = "ux0:data/ABM/covers/"
covers.cache_dir = covers.dir .. "v10/"
covers.index_path = "ux0:data/ABM/umd_discs_v2.json"
covers.index_schema = 2
covers.default_index_url = "https://uinelj.github.io/abm-images/umd_discs.json"
covers.bundled_index = "resources/umd_discs.json"
covers.crops_path = "resources/umd_crops.json"
covers.crops = nil
covers.crops_attempted = false
covers.index = nil
covers.index_attempted = false
covers.missing = {}
covers.log_path = "ux0:data/ABM/covers_log.txt"
covers.norm_size = 128
covers.work_size = 384
covers.detect_size = 128
covers.disc_scale = 0.985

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

-- Precomputed per-image crop ellipses (work_size square coordinates) produced
-- from the central UMD label circle detection pass.
local function get_crops()
	if covers.crops then return covers.crops end
	if covers.crops_attempted then return nil end
	covers.crops_attempted = true
	local raw = read_text(covers.crops_path)
	if not raw or raw == "" then return nil end
	local ok, decoded = pcall(json.decode, raw)
	if ok and type(decoded) == "table" then
		covers.crops = decoded
		return covers.crops
	end
	clog("crops: json.decode failed: " .. tostring(decoded))
	return nil
end

-- Lazy-load the compact LaunchBox disc index (ux0:data/ABM/umd_discs.json,
-- remote [covers] index_url from config.ini, or bundled resources/umd_discs.json).
local function decode_index(raw, origin)
	if not raw or raw == "" then return nil end
	local ok, decoded = pcall(json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		clog("index: json.decode failed (" .. tostring(origin) .. "): " .. tostring(decoded))
		return nil
	end
	if decoded.schema ~= covers.index_schema or type(decoded.serials) ~= "table" then
		clog(string.format("index: incompatible schema=%s origin=%s", tostring(decoded.schema), tostring(origin)))
		return nil
	end
	return decoded
end

local function load_index()
	if covers.index then return covers.index end
	if covers.index_attempted then return nil end
	covers.index_attempted = true

	if files.exists(covers.index_path) then
		clog("index: using cached " .. covers.index_path)
		local idx = decode_index(read_text(covers.index_path), "cached")
		if idx then
			covers.index = idx
			return idx
		end
		clog("index: cached index unusable, refreshing")
	end

	local index_url = config_value("covers", "index_url", covers.default_index_url)
	if index_url and index_url ~= "" then
		clog("index: fetching " .. tostring(index_url))
		local downloaded = http_get_json(index_url)
		if downloaded and downloaded ~= "" then
			local idx = decode_index(downloaded, "remote")
			if idx then
				write_text(covers.index_path, downloaded)
				clog("index: fetched bytes=" .. tostring(#downloaded))
				covers.index = idx
				return idx
			end
			clog("index: remote index unusable, trying bundled")
		end
	end

	if files.exists(covers.bundled_index) then
		clog("index: using bundled " .. covers.bundled_index)
		local idx = decode_index(read_text(covers.bundled_index), "bundled")
		if idx then
			covers.index = idx
			return idx
		end
	end

	clog("index: no usable data")
	return nil
end

-- Look up a disc image URL from the compact LaunchBox index.
local ARABIC_TO_ROMAN = {
	["1"] = "i", ["2"] = "ii", ["3"] = "iii", ["4"] = "iv", ["5"] = "v",
	["6"] = "vi", ["7"] = "vii", ["8"] = "viii", ["9"] = "ix", ["10"] = "x",
	["11"] = "xi", ["12"] = "xii",
}
local ROMAN_TO_ARABIC = {
	i = "1", ii = "2", iii = "3", iv = "4", v = "5", vi = "6",
	vii = "7", viii = "8", ix = "9", x = "10", xi = "11", xii = "12",
}

-- Render a title with standalone numerals swapped, e.g.
-- "BREATH OF FIRE 4" -> "BREATH OF FIRE iv" -> key "breathoffireiv".
local function numeral_variant(s, map)
	if not s then return nil end
	local out, changed = {}, false
	for tok in tostring(s):gmatch("[%w]+") do
		local rep = map[string.lower(tok)]
		if rep then
			out[#out + 1] = rep
			changed = true
		else
			out[#out + 1] = tok
		end
	end
	if not changed then return nil end
	return table.concat(out)
end

local function lookup_launchbox_url(game_type, title, filename, gameid)
	local idx = load_index()
	if not idx then return nil end

	local plat_key = (string.upper(tostring(game_type or "")) == "ME") and "ps1" or "psp"
	local base = idx.base or DEFAULT_LAUNCHBOX_BASE
	local serial = covers.normalize_id(gameid)

	-- Primary lookup: Sony disc ID / title ID (e.g. ULUS10383 -> image).
	local serials = idx.serials and idx.serials[plat_key]
	if serial and type(serials) == "table" and serials[serial] then
		clog(string.format("lookup hit plat=%s serial=%s file=%s", plat_key, serial, tostring(serials[serial])))
		return base .. serials[serial]
	end

	-- Fallback lookup: normalized title / alternate title when serial is absent.
	local table_plat = idx[plat_key]
	if type(table_plat) ~= "table" then
		clog(string.format("lookup miss plat=%s serial=%s title=%s name=%s (no title table)", plat_key, tostring(serial), tostring(title), tostring(filename)))
		return nil
	end

	local candidates = { title, filename }
	local function try_key(raw, variant)
		local key = covers.normalize_title(raw)
		if key ~= "" and table_plat[key] then
			clog(string.format("lookup hit plat=%s serial=%s key=%s file=%s%s", plat_key, tostring(serial), key, tostring(table_plat[key]), variant and (" via " .. variant) or ""))
			return base .. table_plat[key]
		end
		return nil
	end

	-- Exact title / filename keys first.
	for i = 1, #candidates do
		local url = try_key(candidates[i])
		if url then return url end
	end

	-- Fallback for Arabic <-> Roman numeral title differences (e.g. "4" vs "IV").
	for i = 1, #candidates do
		local v = numeral_variant(candidates[i], ARABIC_TO_ROMAN)
		if v then
			local url = try_key(v, "roman-numeral")
			if url then return url end
		end
		local v2 = numeral_variant(candidates[i], ROMAN_TO_ARABIC)
		if v2 then
			local url = try_key(v2, "arabic-numeral")
			if url then return url end
		end
	end

	clog(string.format("lookup miss plat=%s serial=%s title=%s key=%s name=%s", plat_key, tostring(serial), tostring(title), covers.normalize_title(title), tostring(filename)))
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

-- Analyze the opaque alpha bounding box of a small RGBA buffer.
local function analyze_alpha(buf, w, h, work_size, game_type)
	local minx, miny, maxx, maxy = w, h, -1, -1
	local opaque = 0
	local row = 0
	for y = 0, h - 1 do
		for x = 0, w - 1 do
			local a = string.byte(buf, row + x * 4 + 4)
			if a and a > 128 then
				opaque = opaque + 1
				if x < minx then minx = x end
				if x > maxx then maxx = x end
				if y < miny then miny = y end
				if y > maxy then maxy = y end
			end
		end
		row = row + w * 4
	end
	if opaque == 0 or maxx < minx or maxy < miny then return nil end

	local bw_det = maxx - minx + 1
	local bh_det = maxy - miny + 1
	local coverage = opaque / (bw_det * bh_det)
	local scale = work_size / w
	local bw = bw_det * scale
	local bh = bh_det * scale
	local bx = (minx + maxx + 1) * scale / 2
	local by = (miny + maxy + 1) * scale / 2
	local is_shell = (string.upper(tostring(game_type or "")) ~= "ME") and coverage >= 0.80
	local gcx, gcy, grx, gry
	if is_shell then
		gcx = bx - 0.0024 * bw
		gcy = by - 0.0074 * bh
		grx = 0.469 * bw
		gry = 0.5 * math.min(bw, bh)
	else
		gcx, gcy, grx, gry = bx, by, 0.5 * bw, 0.5 * bh
	end
	return {
		bw = bw, bh = bh, bx = bx, by = by, coverage = coverage,
		is_shell = is_shell, gcx = gcx, gcy = gcy, grx = grx, gry = gry,
	}
end

local function fallback_geometry(abuf, DET, W, src_w, src_h, game_type)
	local a = analyze_alpha(abuf, DET, DET, W, game_type)
	if not a then return nil end
	local cx, cy, rx, ry, mode
	if a.is_shell then
		cx, cy = a.gcx, a.gcy
		rx = 0.469 * a.bw
		ry = rx * (src_w / src_h)
		mode = "fallback_shell"
	else
		cx, cy = a.bx, a.by
		rx, ry = 0.5 * a.bw, 0.5 * a.bh
		mode = "fallback_circle"
	end
	local k = covers.disc_scale
	return cx, cy, rx * k, ry * k, mode, a.coverage
end

-- Center, scale and mask a cover to a uniform transparent-corner disc PNG.
local function normalize_image(src_img, dest_path, game_type, image_key)
	local SCR = covers.work_size
	local DET = covers.detect_size
	local OUT = covers.norm_size
	local src_w, src_h = src_img:getw(), src_img:geth()
	if not src_w or not src_h or src_w <= 0 or src_h <= 0 then
		src_w, src_h = SCR, SCR
	end
	-- ONElua copyscale can return a 24-bit buffer unchanged for a 1:1 resize;
	-- nudge the target size to always produce a proper RGBA work buffer.
	if src_w == SCR and src_h == SCR then SCR = SCR - 2 end

	local work = src_img:copyscale(SCR, SCR)
	local ok_work, wbuf = pcall(image.data, work)
	if not ok_work or type(wbuf) ~= "string" or #wbuf < SCR * SCR * 4 then
		return false, "image.data work unavailable"
	end

	local cx, cy, rx, ry, mode, coverage
	local crops = get_crops()
	local meta = image_key and crops and crops[image_key]
	if type(meta) == "table" and type(meta[1]) == "number" then
		-- Metadata coordinates are stored in the canonical 320x320 square.
		local mscale = SCR / 320
		cx = meta[1] * mscale
		cy = meta[2] * mscale
		rx = meta[3] * mscale
		ry = meta[4] * mscale
		mode = "meta_" .. tostring(meta[5] or "")
		coverage = 1
	else
		local small = work:copyscale(DET, DET)
		local ok_data, sbuf = pcall(image.data, small)
		if not ok_data or type(sbuf) ~= "string" or #sbuf < DET * DET * 4 then
			return false, "image.data unavailable"
		end
		cx, cy, rx, ry, mode, coverage = fallback_geometry(sbuf, DET, SCR, src_w, src_h, game_type)
		if not cx then
			return false, "geometry detection failed"
		end
	end

	-- Crop/zoom/aspect-warp at the higher-res work buffer, then downsample to
	-- the normalized icon size using a 2x2 box filter.
	local OUT_IMG = image.new(OUT, OUT, 0x0)
	local center = (OUT - 1) / 2
	local R = OUT / 2 - 1
	local ratio_x = rx / R
	local ratio_y = ry / R
	local src_row_bytes = SCR * 4

	for y = 0, OUT - 1 do
		local dy = y - center
		local span2 = R * R - dy * dy
		if span2 >= 0 then
			local span = math.sqrt(span2)
			local x0 = math.floor(center - span)
			if x0 < 0 then x0 = 0 end
			local x1 = math.ceil(center + span)
			if x1 > OUT - 1 then x1 = OUT - 1 end

			local sy_a = math.floor(cy + (dy - 0.25) * ratio_y + 0.5)
			local sy_b = math.floor(cy + (dy + 0.25) * ratio_y + 0.5)
			if sy_a < 0 then sy_a = 0 elseif sy_a >= SCR then sy_a = SCR - 1 end
			if sy_b < 0 then sy_b = 0 elseif sy_b >= SCR then sy_b = SCR - 1 end
			local row_a = sy_a * src_row_bytes
			local row_b = sy_b * src_row_bytes

			for x = x0, x1 do
				local dx = x - center
				if dx * dx + dy * dy <= R * R then
					local sxa = math.floor(cx + (dx - 0.25) * ratio_x + 0.5)
					local sxb = math.floor(cx + (dx + 0.25) * ratio_x + 0.5)
					if sxa < 0 then sxa = 0 elseif sxa >= SCR then sxa = SCR - 1 end
					if sxb < 0 then sxb = 0 elseif sxb >= SCR then sxb = SCR - 1 end

					local idx1 = row_a + sxa * 4 + 1
					local r1, g1, b1, a1 = string.byte(wbuf, idx1, idx1 + 3)
					local idx2 = row_a + sxb * 4 + 1
					local r2, g2, b2, a2 = string.byte(wbuf, idx2, idx2 + 3)
					local idx3 = row_b + sxa * 4 + 1
					local r3, g3, b3, a3 = string.byte(wbuf, idx3, idx3 + 3)
					local idx4 = row_b + sxb * 4 + 1
					local r4, g4, b4, a4 = string.byte(wbuf, idx4, idx4 + 3)

					local suma = a1 + a2 + a3 + a4
					if suma > 0 then
						local sr = r1 * a1 + r2 * a2 + r3 * a3 + r4 * a4
						local sg = g1 * a1 + g2 * a2 + g3 * a3 + g4 * a4
						local sbl = b1 * a1 + b2 * a2 + b3 * a3 + b4 * a4
						local aa = math.floor(suma / 4 + 0.5)
						if aa > 0 then
							OUT_IMG:pixel(x, y, color.new(
								math.floor(sr / suma + 0.5),
								math.floor(sg / suma + 0.5),
								math.floor(sbl / suma + 0.5),
								aa))
						end
					end
				end
			end
		end
		if y % 16 == 15 then os.delay(1) end
	end

	image.save(OUT_IMG, dest_path, 1)
	return true, string.format("%s c=(%.1f,%.1f) r=(%.1f,%.1f) cov=%.2f", mode, cx, cy, rx, ry, coverage or 1)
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

	local function install_image(raw_path, url, image_key)
		local img = image.load(raw_path)
		if not img then
			clog("image.load failed id=" .. id .. " raw=" .. tostring(raw_path))
			return false
		end

		if files.exists(dest) then files.delete(dest) end
		local ok_call, ok_norm, info = pcall(normalize_image, img, dest, game_type, image_key)
		if not ok_call then
			clog("normalize error id=" .. id .. " err=" .. tostring(ok_norm))
			ok_norm = false
			info = "error"
		end
		if not ok_norm then
			clog("normalize failed id=" .. id .. " reason=" .. tostring(info) .. " -> raw fallback")
			local fallback = img:copyscale(covers.norm_size, covers.norm_size)
			image.save(fallback, dest, 1)
		else
			clog("normalize ok id=" .. id .. " " .. tostring(info) .. " url=" .. tostring(url))
		end
		return covers.is_valid_image(dest)
	end

	-- 1) Primary: LaunchBox serial-first index -> images.launchbox-app.com (no auth)
	local lb_url = lookup_launchbox_url(game_type, title, filename, id)
	if lb_url then
		local image_key = lb_url:match("([^/]+)$")
		local fetch_url = lb_url
		local proxied = false
		if lb_url:match("%.jpe?g$") then
			local u = lb_url:gsub("^https?://", "")
			fetch_url = "https://images.weserv.nl/?url=" .. u .. "&output=png&w=512"
			proxied = true
		end
		local raw = make_temp_prefix(id) .. ".raw" .. (proxied and ".png" or raw_extension(lb_url))
		if download_image(fetch_url, raw) then
			if install_image(raw, fetch_url, image_key) then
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
-- Blocking prefetch with progress callback (used before the game list)
---------------------------------------------------------------------------

function covers.prefetch(list, on_progress)
	if type(list) ~= "table" or #list == 0 then return end
	local todo = {}
	for i = 1, #list do
		local e = list[i]
		if e and e.type ~= "MG" and e.type ~= "PG" and not covers.get_cached_path(e.gameid) then
			todo[#todo + 1] = e
		end
	end

	local total = #todo
	if total == 0 then return end

	for i = 1, total do
		local e = todo[i]
		if on_progress then on_progress(i - 1, total, e) end
		covers.fetch_now(e.gameid, e.type, e.title, e.name)
		if on_progress then on_progress(i, total, e) end
	end
end
