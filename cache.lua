-- Fingerprints, results and the known songs of each show, on disk.
--
-- Files are keyed by name, size and modification time, not by folder, so a moved
-- episode keeps its entry and a changed one gets a new one. Damaged or missing
-- entries count as absent.

local mp = require "mp"
local utils = require "mp.utils"
local bit = bit or bit32 or require "bit"
local band, rshift = bit.band, bit.rshift

local M = {}

-- Entries not used for this long are removed, and decoded audio that was left
-- behind when the player was closed.
local KEEP, KEEP_AUDIO = 120 * 24 * 3600, 3600
-- Songs kept per show, the most recently used ones.
local SONGS = 12
-- First words of the files. A new number makes older entries count as absent.
local TRACK, SHOW, RESULT = "oped-track-2", "oped-show-3", "oped-result-3"

local folder

function M.open(path)
    folder = path
end

-- Lua cannot create folders itself.
function M.create()
    if utils.file_info(folder) then return end
    local windows = mp.get_property("platform") == "windows"
    mp.command_native({
        name = "subprocess",
        playback_only = false,
        args = windows and { "cmd", "/c", "mkdir", (folder:gsub("/", "\\")) } or { "mkdir", "-p", folder },
    })
end

function M.path(name)
    return utils.join_path(folder, name)
end

-- 64 bits as two polynomial hashes, enough to name cache files.
function M.hash(text)
    local x, y = 7, 11
    for i = 1, #text do
        local c = text:byte(i)
        x, y = (x * 263 + c) % 4294967291, (y * 269 + c) % 4294967279
    end
    return ("%08x%08x"):format(x, y)
end

local function read(name)
    local file = io.open(M.path(name), "rb")
    if not file then return nil end
    local data = file:read("*a")
    file:close()
    return data
end

-- Written under another name first, so that nobody sees half a file.
local function write(name, data)
    local path = M.path(name)
    local temporary = path .. ".tmp" .. utils.getpid()
    local file = io.open(temporary, "wb")
    if not file then return end
    file:write(data)
    file:close()
    if not os.rename(temporary, path) then
        os.remove(path) -- Windows does not replace files
        if not os.rename(temporary, path) then os.remove(temporary) end
    end
end

local function pack(items)
    local out = {}
    for i = 1, #items do
        local v = items[i]
        out[i] = string.char(band(v, 255), band(rshift(v, 8), 255), band(rshift(v, 16), 255), rshift(v, 24))
    end
    return table.concat(out)
end

local function unpack_items(data, at, count)
    local items = {}
    for i = 1, count do
        local a, b, c, d = data:byte(at, at + 3)
        items[i] = band(d * 16777216 + c * 65536 + b * 256 + a, 0xffffffff)
        at = at + 4
    end
    return items, at
end

-- Cache name of one audio track of a file, or nil if the file is gone.
function M.key(path, language, id)
    local info = utils.file_info(path)
    if not info then return nil end
    local _, name = utils.split_path(path)
    return M.hash(table.concat({ name, info.size, info.mtime, language, id or 0 }, "|"))
end

-- Everything known about one audio track: { duration =, head =, tail = }.
function M.track(key)
    local data = read(key .. ".fp")
    local magic, duration, at = (data or ""):match("^(%S+) (%S+)\n()")
    if magic ~= TRACK then return nil end
    local track = { duration = tonumber(duration) }
    while at <= #data do
        local name, start, items, loud, to_end, body = data:match("^(%a+) (%S+) (%d+) (%d+) (%d)\n()", at)
        items, loud = tonumber(items), tonumber(loud)
        if not name or body + items * 4 + loud - 1 > #data then return nil end
        local window = { start = tonumber(start), loud = {}, to_end = to_end == "1" }
        window.items, at = unpack_items(data, body, items)
        for i = 1, loud do window.loud[i] = data:byte(at + i - 1) end
        at = at + loud
        track[name] = window
    end
    return track
end

function M.save_track(key, track)
    local out = { ("%s %.17g\n"):format(TRACK, track.duration) }
    for _, name in ipairs({ "head", "tail" }) do
        local w = track[name]
        if w then
            out[#out + 1] = ("%s %.17g %d %d %d\n"):format(name, w.start, #w.items, #w.loud, w.to_end and 1 or 0)
            out[#out + 1] = pack(w.items)
            for i = 1, #w.loud do out[#out + 1] = string.char(w.loud[i]) end
        end
    end
    write(key .. ".fp", table.concat(out))
end

-- Result for one part: a section, false for nothing, or nil if not known. "Nothing"
-- is forgotten when `evidence` has changed.
function M.outcome(key, kind, evidence)
    local magic, text = (read(key .. "." .. kind) or ""):match("^(%S+) (.*)\n")
    if magic ~= RESULT then return nil end
    local start, stop = text:match("^found (%S+) (%S+)")
    if start then return { start = tonumber(start), stop = tonumber(stop) } end
    if text == "nothing " .. evidence then return false end
end

function M.save_outcome(key, kind, evidence, section)
    write(key .. "." .. kind, RESULT .. (section and (" found %.3f %.3f\n"):format(section.start, section.stop)
        or " nothing " .. evidence .. "\n"))
end

local function show_name(show, language) return M.hash(show .. "|" .. language) .. ".show" end

-- Known openings and endings of a show, most recently used first:
-- { kind = what it was found as (it can still turn up as the other one),
--   lead = seconds from the start of the section to the first value, length =, items = }
function M.songs(show, language)
    local data = read(show_name(show, language))
    local magic, at = (data or ""):match("^(%S+)\n()")
    if magic ~= SHOW then return {} end
    local songs = {}
    while at <= #data do
        local kind, lead, length, items, body = data:match("^(%a+) (%S+) (%S+) (%d+)\n()", at)
        items = tonumber(items)
        if not kind or body + items * 4 - 1 > #data then return {} end
        local song = { kind = kind, lead = tonumber(lead), length = tonumber(length) }
        song.items, at = unpack_items(data, body, items)
        songs[#songs + 1] = song
    end
    return songs
end

-- Also shortens the list to what is kept.
function M.save_songs(show, language, songs)
    while #songs > SONGS do table.remove(songs) end
    local out = { SHOW .. "\n" }
    for _, s in ipairs(songs) do
        out[#out + 1] = ("%s %.17g %.17g %d\n"):format(s.kind, s.lead, s.length, #s.items)
        out[#out + 1] = pack(s.items)
    end
    write(show_name(show, language), table.concat(out))
end

-- Drops entries of files that have not been played for months. Songs stay: they are
-- small, and a show can come back after a long break.
function M.prune()
    for _, name in ipairs(utils.readdir(folder, "files") or {}) do
        local info = utils.file_info(M.path(name))
        local keep = name:match("%.pcm$") and KEEP_AUDIO or KEEP
        if info and not name:match("%.show$") and os.time() - info.mtime > keep then os.remove(M.path(name)) end
    end
end

return M
