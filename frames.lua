-- Finds the cuts in a few seconds of video, for files whose index does not have them.

local mp = require "mp"
local cache = require "cache"
local utils = require "mp.utils"

local M = {}

-- Average change of a pixel from one frame to the next, in percent, and how much more
-- than in the frames before or after it, that make a cut.
local CHANGE, MORE = 2.4, 3
-- Seconds before and after a time that are searched, as far as `index.snap` moves an end.
local REACH = 1.2
-- Frames before and after it that are compared.
local AROUND = 6
local max, min = math.max, math.min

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

-- Times of the cuts around both ends of a section.
function M.cuts(path, section)
    local out = {}
    find(path, section.start, out)
    find(path, section.stop, out)
    return out
end

return M
