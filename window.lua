-- One contiguous stretch of an episode that has been read:
-- { start = time of the first sample, items = fingerprint values,
--   loud = loudness in dB every 25 ms (0 for digital silence),
--   to_end = whether the audio ends with it }
-- Positions of values count from 0.

local fingerprint = require "fingerprint"
local floor, max = math.floor, math.max

local M = {}

local LOUD_PER_ITEM = 5
local LOUD_HOP = floor(fingerprint.HOP / LOUD_PER_ITEM)
local LOUD_STEP = LOUD_HOP / fingerprint.RATE

-- Seconds between two values.
M.ITEM = fingerprint.HOP / fingerprint.RATE
-- Seconds between two loudness values, and how many there are per value.
M.LOUD_STEP, M.LOUD_PER_ITEM = LOUD_STEP, LOUD_PER_ITEM
-- Seconds of audio that one value needs.
M.CONTEXT = fingerprint.CONTEXT / fingerprint.RATE
-- Middle of that audio without the frames that only smooth, from its first sample.
-- The rules for exact times in detect.lua are made for this offset.
M.CENTER = M.CONTEXT / 2 - 2 * M.ITEM

-- Time at the middle of a value.
function M.time(w, item) return w.start + item * M.ITEM + M.CENTER end

function M.stop(w) return w.start + #w.loud * LOUD_STEP end

-- Loudness around a time, averaged over 0.1 s. Silent outside the window.
function M.loudness(w, time)
    local at, loud = floor((time - w.start) / LOUD_STEP + 0.5), w.loud
    return ((loud[at - 1] or 0) + (loud[at] or 0) + (loud[at + 1] or 0) + (loud[at + 2] or 0)) / 4
end

-- Where decoding has to resume to add to the end of a window. The last values need
-- audio beyond it, so that audio is decoded once more.
function M.resume(w) return w.start + #w.items * M.ITEM end

local function drop_after(list, count)
    for i = #list, count + 1, -1 do list[i] = nil end
end

-- Takes samples that start at `resume(w)` and adds them to the window.
function M.writer(w)
    drop_after(w.loud, #w.items * LOUD_PER_ITEM)
    w.to_end = false
    return fingerprint.new(w.items, w.loud, LOUD_HOP)
end

-- Joins the first `count` values of a window and the one that follows them.
function M.join(w, count, next)
    drop_after(w.items, count)
    drop_after(w.loud, count * LOUD_PER_ITEM)
    for i = 1, #next.items do w.items[count + i] = next.items[i] end
    for i = 1, #next.loud do w.loud[count * LOUD_PER_ITEM + i] = next.loud[i] end
    w.to_end = next.to_end
    return w
end

function M.new(start) return { start = max(start, 0), items = {}, loud = {}, to_end = false } end

return M
