--[[

    Licensed by Creative Commons Attribution-ShareAlike 4.0
   http://creativecommons.org/licenses/by-sa/4.0/

   Background UMD / CD disc cover prefetch worker.

]]

__PATHINI = "ux0:data/ABM/config.ini"
__PATH_TMP = "ux0:data/ABM/tmp/"

COVERS_PORT = channel.new("COVERS_PORT")
COVERS_PRIORITY = channel.new("COVERS_PRIORITY")
COVERS_DONE = channel.new("COVERS_DONE")

dofile("system/covers.lua")
covers.log("worker libs files=" .. type(files) .. " http=" .. type(http) .. " json=" .. type(json) .. " image=" .. type(image) .. " image_data=" .. type(image and image.data))

while true do
	local entry = nil
	if COVERS_PRIORITY:available() > 0 then
		entry = COVERS_PRIORITY:pop()
	elseif COVERS_PORT:available() > 0 then
		entry = COVERS_PORT:pop()
	end

	if entry then
		local id = covers.normalize_id(entry.gameid)
		local ok_call, path = pcall(covers.fetch_now, entry.gameid, entry.gtype, entry.title, entry.name)
		if not ok_call then
			covers.log("worker error id=" .. tostring(id) .. " err=" .. tostring(path))
		end
		COVERS_DONE:push({ id = id, ok = (ok_call and path) and 1 or 0 })
		collectgarbage()
	else
		os.delay(30)
	end
end
