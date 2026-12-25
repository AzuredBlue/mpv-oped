-- Finds the cuts in a few seconds of video, for files whose index does not have them.
--
-- The first frame after a cut is mostly a whole picture, like those that are there every two
-- seconds. The file tells that without decoding, but not for every cut.

local mp = require "mp"
local cache = require "cache"
local matroska = require "matroska"
local utils = require "mp.utils"

local M = {}

-- Average change of a pixel from one frame to the next, in percent, and how much more
-- than in the frames before or after it, that make a cut.
local CHANGE, MORE = 2.4, 3
-- Seconds before and after a time that are searched, as far as `index.snap` moves an end.
local REACH = 1.2
-- Frames before and after it that are compared.
local AROUND = 6
-- How much the start of a section, or its length, can be off to need no decoding.
local CLOSE = 0.35
-- Some encoders add a whole picture this long after a cut, and this long before the next one.
local AFTER, BEFORE, SAME = 1.001, 1.043, 0.01
-- How much the distance between two cuts can be off.
local OFF = 0.06
local abs, max, min = math.abs, math.max, math.min

-- Plays a part without showing it, and has a filter write the changes to a file.
local function changes(path, start, length)
    local name = ("%d.cuts"):format(utils.getpid())
    local report = cache.path(name)
    -- Colons and backslashes mean something in filters, and Windows paths have both.
    local escaped = report:gsub("\\", "/"):gsub("([:'])", "\\\\\\%1")
    for option, value in pairs({
        vid = "auto", aid = "no", vo = "null", untimed = "yes", hwdec = "no", framedrop = "no", demuxer = "",
        start = ("%.6f"):format(start), length = ("%.6f"):format(length),
        vf = ("lavfi=[scale=48:27:flags=area,format=gray,scdet=threshold=100,metadata=print:key=lavfi.scd.mafd:file=%s]")
            :format(escaped),
    }) do
        mp.set_property(option, value)
    end
    mp.commandv("loadfile", path)
    repeat
        local event = mp.wait_event(1)
        if event.event == "hook" then mp.raw_hook_continue(event.hook_id) end
    until event.event == "end-file"
    mp.set_property("vf", "")
    mp.set_property("vid", "no")

    local out, time = {}, nil
    local file = io.open(report, "r")
    if not file then return out end
    for line in file:lines() do
        time = tonumber(line:match("pts_time:([%d.]+)")) or time
        local change = tonumber(line:match("mafd=([%d.]+)"))
        if time and change then out[#out + 1] = { time = time, change = change } end
    end
    file:close()
    os.remove(report)
    return out
end

local function find(path, time, out)
    local list = changes(path, max(time - REACH, 0), 2 * REACH)
    -- The mean of the two largest, as there can be a flash.
    local function usual(from, to)
        local first, second = 0, 0
        for i = max(from, 2), min(to, #list) do
            first, second = max(first, list[i].change), max(second, min(first, list[i].change))
        end
        return (first + second) / 2
    end
    for i = 2, #list do
        -- One side can be a scene that flickers.
        local calm = min(usual(i - AROUND, i - 1), usual(i + 1, i + AROUND))
        if list[i].change > max(CHANGE, MORE * calm) then out[#out + 1] = list[i].time end
    end
end

-- The cuts near a time that whole pictures show. `video` is the file.
local function find_whole(video, time)
    local reach = REACH + BEFORE + SAME
    local whole = matroska.whole(video.file, video.info, video.track, max(time - reach, 0), time + reach)
    local function is_cut(at)
        for _, other in ipairs(whole) do
            if abs(at - other - AFTER) < SAME or abs(other - at - BEFORE) < SAME then return false end
        end
        for _, entry in ipairs(matroska.entries(video.info, video.track.number)) do
            if abs(entry.time - at) < SAME then return false end
        end
        return true
    end
    local out = {}
    for _, at in ipairs(whole) do
        if abs(at - time) < REACH and is_cut(at) then out[#out + 1] = at end
    end
    return out
end

local function open(path)
    local file = io.open(path, "rb")
    local ok, info = pcall(matroska.open, file)
    for _, track in ipairs(ok and info and info.tracks or {}) do
        if track.type == matroska.VIDEO and not track.encoded then return { file = file, info = info, track = track } end
    end
    if file then file:close() end
end

-- Times of the cuts around both ends of a section. `lengths` are the usual ones.
function M.cuts(path, section, lengths)
    local usual
    for _, length in ipairs(lengths) do
        if abs(section.stop - section.start - length) < CLOSE then usual = length end
    end
    -- The only cuts that are the usual length apart, or nil.
    local function pair(starts, stops)
        local found
        for _, start in ipairs(starts) do
            for _, stop in ipairs(stops) do
                if abs(start - section.start) < 2 * CLOSE and abs(stop - start - usual) < OFF then
                    if found then return nil end
                    found = { start, stop }
                end
            end
        end
        return found
    end
    local starts, stops = {}, {}
    local video = usual and open(path)
    if video then
        local ok, first, last = pcall(function() return find_whole(video, section.start), find_whole(video, section.stop) end)
        video.file:close()
        if ok then
            starts, stops = first, last
            if section.start < REACH then table.insert(starts, 1, 0) end
            local found = pair(starts, stops)
            if found then return found end
            -- An ending often fades out, or the silent credits follow.
            if #stops == 0 and #starts == 1 and abs(starts[1] - section.start) < CLOSE then return starts end
        end
    end
    -- If one end has a single cut, decoding the other one is enough when that has its counterpart.
    local at_stop = #stops ~= 1 and #starts == 1
    local out = {}
    find(path, at_stop and section.stop or section.start, out)
    local found = at_stop and pair(starts, out) or #stops == 1 and pair(out, stops)
    if found then return found end
    find(path, at_stop and section.start or section.stop, out)
    return out
end

return M
