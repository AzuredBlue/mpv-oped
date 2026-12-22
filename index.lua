-- Guesses where two episodes have the same scene without decoding or even reading them.
--
-- Matroska files end with an index of the places to seek to. Its times and positions
-- tell how many bytes each second takes, and the same scene takes about the same in
-- every episode. The index is a few kilobytes, the audio of a song is spread over a
-- hundred megabytes of video. It is only a hint: the audio still has to agree.
--
-- Most encoders also put a keyframe on every cut, so the index has the exact times.

local matroska = require "matroska"
local abs, ceil, floor, log = math.abs, math.ceil, math.floor, math.log
local max, min, sqrt = math.max, math.min, math.sqrt

local M = {}

-- Seconds that have to be alike, and their correlation. Of 460 openings, 82% have such a
-- scene in the next episode, and it was the wrong one for 0.6% of them.
local LENGTH, ALIKE = 60, 0.94
-- Differences below SAME (as a logarithm) are for the same scene, and none counts more
-- than MOST. That finds the ends of it: 9 of 10 were less than 8 seconds off.
local SAME, MOST = 0.12, 0.6
-- Shorter scenes are no opening.
local SHORTEST = 55
-- Silent credits at the end of a file take this much less than its usual seconds, and
-- are the same in every episode.
local EMPTY = 0.8
-- Seconds that a cut can be away from a time found in the audio, if there is one at both
-- ends of a section with its length between them, and for each end alone.
local NEAR_BOTH, NEAR = 1, 0.6
-- Times and positions in the index, for the video.
local function read(file)
    local info = matroska.open(file)
    if not info then return nil end
    for _, track in ipairs(info.tracks) do
        if track.type == matroska.VIDEO then
            local times, positions = {}, {}
            matroska.entries(info, track.number, function(time, cluster)
                if #times == 0 or time > times[#times] + 0.05 then
                    times[#times + 1], positions[#positions + 1] = time, cluster
                end
            end)
            return times, positions
        end
    end
end

-- The keyframes that are there for a cut. The others follow at a fixed distance, which
-- more than COMMON of them have.
local COMMON = 0.15
local function cuts_of(times)
    local count, common = {}, {}
    local function gap(i) return floor((times[i] - times[i - 1]) * 100 + 0.5) end
    for i = 2, #times do count[gap(i)] = (count[gap(i)] or 0) + 1 end
    for distance, number in pairs(count) do
        if number > COMMON * #times then
            for near = distance - 2, distance + 2 do common[near] = true end
        end
    end
    local out = { times[1] }
    for i = 2, #times do
        if not common[gap(i)] then out[#out + 1] = times[i] end
    end
    return out
end

-- Logarithm of the bytes in every second of a file, or false, and how many seconds there
-- are before silent credits. Kept, since the opening and the ending need it.
local rates = {}
local function rate_of(path)
    if rates[path] ~= nil then return rates[path] end
    rates[path] = false
    local file = io.open(path, "rb")
    if not file then return false end
    local ok, times, positions = pcall(read, file)
    file:close()
    if not ok or not times or #times < 20 then return false end
    local out, i = {}, 1
    local last
    for second = 0, floor(times[#times]) do
        while i < #times - 1 and times[i + 1] < second do i = i + 1 end
        local part = max(min((second - times[i]) / (times[i + 1] - times[i]), 1), 0)
        local position = positions[i] + part * (positions[i + 1] - positions[i])
        if last then out[#out + 1] = log(max(position - last, 2000)) end
        last = position
    end
    local sorted = {}
    for k, v in ipairs(out) do sorted[k] = v end
    table.sort(sorted)
    out.used = #out
    while out.used > 0 and out[out.used] < sorted[ceil(#out / 2)] - EMPTY do out.used = out.used - 1 end
    out.cuts = cuts_of(times)
    rates[path] = out
    return out
end

-- Moves the ends of a section to the cuts next to them, where the index has them.
function M.snap(path, section)
    local rate = rate_of(path)
    if not rate then return section end
    local function near(time, reach)
        local out = {}
        for _, cut in ipairs(rate.cuts) do
            if abs(cut - time) <= reach then out[#out + 1] = cut end
        end
        table.sort(out, function(a, b) return abs(a - time) < abs(b - time) end)
        return out
    end
    local stops = near(section.stop, NEAR_BOTH)
    for _, start in ipairs(near(section.start, NEAR_BOTH)) do
        for _, stop in ipairs(stops) do
            if abs(stop - start - (section.stop - section.start)) <= 0.09 then return { start = start, stop = stop } end
        end
    end
    return {
        start = near(section.start, NEAR)[1] or section.start,
        stop = near(section.stop, NEAR)[1] or section.stop,
    }
end

-- Sums of the first values, or of their products with those of `b`.
local function sums(a, from, count, b)
    local out, sum = { [0] = 0 }, 0
    for i = 1, count do
        sum = sum + a[from + i] * (b and b[from + i] or 1)
        out[i] = sum
    end
    return out
end

-- The start and the stop of the scene around the seconds that are alike, on the clock of
-- `a`. Counts from `first` to `last`.
local function extent(a, b, from, shift, first, last)
    local list = {}
    for i = 1, LENGTH do list[i] = a[from + i] - b[from + i + shift] end
    table.sort(list)
    local usual = list[LENGTH / 2]
    -- Moves an end to where most of what is on the way speaks for the same scene.
    local function move(at, way, limit)
        local sum, best, found = 0, 0, 0
        for step = 1, (limit - at) * way do
            local i = way > 0 and at + step or at - step + 1
            sum = sum + SAME - min(abs(a[i] - b[i + shift] - usual), MOST)
            if sum > best then best, found = sum, step end
        end
        if found > 0 then return at + way * found end
        sum = 0
        for step = 1, LENGTH / 3 do
            local i = way > 0 and at - step + 1 or at + step
            sum = sum + SAME - min(abs(a[i] - b[i + shift] - usual), MOST)
            if sum < best then best, found = sum, step end
        end
        return at - way * found
    end
    return move(from, -1, first), move(from + LENGTH, 1, last)
end

-- A scene that `path` and `other` both have in the first or last `reach` seconds, or nil:
-- { start =, stop =, shift = how much later it is in the other one, alike = 0 to 1,
--   length =, other_length = of the files }
function M.same(path, other, at_end, reach)
    local a, b = rate_of(path), rate_of(other)
    if not a or not b then return nil end
    local n = LENGTH
    local first_a, first_b = at_end and max(#a - reach, 0) or 0, at_end and max(#b - reach, 0) or 0
    local count_a, count_b = min(reach, a.used - first_a), min(reach, b.used - first_b)
    if count_a < n or count_b < n then return nil end
    local sum_a, square_a = sums(a, first_a, count_a), sums(a, first_a, count_a, a)
    local sum_b, square_b = sums(b, first_b, count_b), sums(b, first_b, count_b, b)
    local best, at, shift = ALIKE, nil, nil
    for d = n - count_a, count_b - n do
        local product = 0
        local from, to = max(0, -d), min(count_a, count_b - d)
        for i = from + 1, to do
            product = product + a[first_a + i] * b[first_b + i + d]
            local j = i - n
            if j >= from then
                if j > from then product = product - a[first_a + j] * b[first_b + j + d] end
                local x, y = sum_a[i] - sum_a[j], sum_b[i + d] - sum_b[j + d]
                local xx = square_a[i] - square_a[j] - x * x / n
                local yy = square_b[i + d] - square_b[j + d] - y * y / n
                local alike = (product - x * y / n) / sqrt(max(xx * yy, 1e-6))
                if alike > best then best, at, shift = alike, j, d end
            end
        end
    end
    if not at then return nil end
    local first, last = first_a + max(0, -shift), first_a + min(count_a, count_b - shift)
    shift = first_b - first_a + shift
    local start, stop = extent(a, b, first_a + at, shift, first, last)
    if stop - start < SHORTEST then return nil end
    return { start = start, stop = stop, shift = shift, alike = best, length = #a, other_length = #b }
end

return M
