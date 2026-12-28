-- Guesses where two episodes have the same scene without decoding or even reading them.
--
-- Matroska files end with an index of the places to seek to. Its times and positions
-- tell how many bytes each second takes, and the same scene takes about the same in
-- every episode. The index is a few kilobytes, the audio of a song is spread over a
-- hundred megabytes of video. It is only a hint: the audio still has to agree.
--
-- Most encoders also put a keyframe on every cut, so the index has the exact times. In the
-- same scene the cuts are the same number of frames apart, which happens nowhere else.

local matroska = require "matroska"
local abs, ceil, floor, log = math.abs, math.ceil, math.floor, math.log
local max, min, sqrt = math.max, math.min, math.sqrt

local M = {}

-- Seconds that have to be alike, and their correlation. Streaming services put a keyframe
-- every two seconds, whatever the picture shows, so their files only get that close.
local LENGTH, ALIKE = 75, 0.8
-- Differences below SAME (as a logarithm) are for the same scene, and none counts more
-- than MOST. That finds the ends of it: 9 of 10 were less than 8 seconds off.
local SAME, MOST = 0.12, 0.6
-- Length of nearly all openings and endings, and how much a scene has to be the same over
-- that length: the mean of what SAME leaves per second. Above 0, only 1 % of 1900 scenes
-- in openings and endings were wrong ones.
local USUAL, FIT = 90, -0.04
-- Silent credits at the end of a file take this much less than its usual seconds, and
-- are the same in every episode.
local EMPTY = 0.8
-- And a scene does not take less than this, compared to the median in the same way.
local SCENE = -0.1
-- Seconds that a cut can be away from a time found in the audio, if there is one at both
-- ends of a section with its length between them, and for each end alone. OFF is how much
-- the length can be off.
local NEAR_BOTH, NEAR, OFF = 1.2, 0.6, 0.12
-- Cuts per minute in an index that has them. Others have less than 1, and these 10.
local FEWEST = 3
-- So many cuts at the same distance, to the millisecond, are the same pictures. Of 7000 pairs of
-- episodes, scenes of the story had up to 8, and the few with more were flashbacks. Others
-- belong to them if they are less than GAP seconds away.
local AGREE, GAP = 9, 15
-- How much the cuts at both ends of a scene can be off its usual length, and the length of
-- short openings.
local EXACT, SHORT = 0.04, 60.05

-- Times and positions in the index, for the video.
local function read(file)
    local info = matroska.open(file)
    for _, track in ipairs(info and info.tracks or {}) do
        if track.type == matroska.VIDEO then
            local times, positions = {}, {}
            for _, entry in ipairs(matroska.entries(info, track.number)) do
                if #times == 0 or entry.time > times[#times] + 0.05 then
                    times[#times + 1], positions[#positions + 1] = entry.time, entry.cluster
                end
            end
            return times, positions, info.duration, info.entries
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

-- Logarithm of the bytes in the two seconds around every second of a file, or false, and
-- how many seconds there are before silent credits. Shorter times differ where the
-- keyframes of two files fall differently. `root` has the square roots instead, which are
-- better for finding a scene. Kept, since the opening and the ending need it.
local rates = {}
local function rate_of(path)
    if rates[path] ~= nil then return rates[path] end
    rates[path] = false
    local file = io.open(path, "rb")
    if not file then return false end
    local ok, times, positions, duration, entries = pcall(read, file)
    file:close()
    if not ok or not times or #times < 20 then return false end
    local at, i = {}, 1 -- positions every half second
    local count = floor(times[#times])
    -- A corrupt timestamp must not size an array. Even a full day is
    -- far beyond the episode windows.
    if count < 1 or count > 24 * 3600 then return false end
    for half = 0, 2 * count do
        while i < #times - 1 and times[i + 1] < half / 2 do i = i + 1 end
        local part = max(min((half / 2 - times[i]) / (times[i + 1] - times[i]), 1), 0)
        at[half] = positions[i] + part * (positions[i + 1] - positions[i])
    end
    local out = { root = {}, entries = entries }
    for k = 1, count do
        local bytes = max(at[min(2 * k + 1, 2 * count)] - at[max(2 * k - 3, 0)], 4000)
        out[k], out.root[k] = log(bytes), sqrt(bytes)
    end
    local sorted = {}
    for k, v in ipairs(out) do sorted[k] = v end
    table.sort(sorted)
    out.used, out.median = #out, sorted[ceil(#out / 2)]
    while out.used > 0 and out[out.used] < out.median - EMPTY do out.used = out.used - 1 end
    out.cuts, out.duration = cuts_of(times), duration
    rates[path] = out
    return out
end

-- matroska.entries shares a table only for byte-identical cue indexes.
-- Two copies must not confirm each other's story scenes.
function M.duplicate(path, other)
    local a = rate_of(path)
    local b = a and rate_of(other)
    return b and a.entries == b.entries
end

-- Times of the cuts in a file, or nil if its index does not have them.
function M.cuts(path)
    local rate = rate_of(path)
    return rate and #rate.cuts > FEWEST * #rate / 60 and rate.cuts or nil
end

-- Length of a file, or nil.
function M.duration(path)
    local rate = rate_of(path)
    return rate and rate.duration
end

-- Whether the `seconds` after a time take as many bytes as a scene. Silent credits take less.
function M.goes_on(path, time, seconds)
    local rate = rate_of(path)
    local first, sum = floor(time) + 3, 0 -- the picture before it counts for two seconds more
    if not rate or first + seconds > #rate then return false end
    for i = first + 1, first + seconds do sum = sum + rate[i] - rate.median end
    return sum / seconds > SCENE
end

-- Whether a file has a cut at a time, give or take `reach` seconds.
local function cut_at(cuts, time, reach)
    for _, cut in ipairs(cuts) do
        if abs(cut - time) <= reach then return true end
    end
    return false
end

-- How many cuts the two files have at the ends of a scene of the usual length.
local function ends_at(path, other, shift, start)
    local out = 0
    for _, time in ipairs { start, start + USUAL } do
        if cut_at(M.cuts(path) or {}, time, EXACT) then out = out + 1 end
        if cut_at(M.cuts(other) or {}, time + shift, EXACT) then out = out + 1 end
    end
    return out
end

-- Where such a scene starts between two times: at the place with most cuts at its ends, or if
-- there are several, at the one next to `time`. Then how many cuts there are, up to 4.
function M.start_between(path, other, shift, from, to, time)
    local best, most = time, 0
    local function try(start)
        if start < from or start > to then return end
        local number = ends_at(path, other, shift, start)
        if number > most or number == most and abs(start - time) < abs(best - time) then best, most = start, number end
    end
    if from <= 0 then try(0) end
    for _, cut in ipairs(M.cuts(path) or {}) do
        try(cut)
        try(cut - USUAL)
    end
    for _, cut in ipairs(M.cuts(other) or {}) do
        try(cut - shift)
        try(cut - shift - USUAL)
    end
    return max(best, 0), most
end

-- The scene of the usual length with the most cuts that `other` has as well, all by the same
-- number of seconds later. Only looks at the first or last `reach` seconds. False if there is
-- none, or nil if the files do not tell:
-- { first =, last = the first and the last of the cuts, count =, shift =,
--   from =, to = the same with the ones around that belong to it,
--   start = where the scene starts if the cuts tell exactly, or
--   maybe = where it does if there is silence,
--   short = where a short opening starts if there is silence }
function M.shared(path, other, at_end, reach)
    local function part(path)
        local cuts, rate, out = M.cuts(path), rate_of(path), {}
        if not cuts then return nil end
        for _, time in ipairs(cuts) do
            if at_end and time >= #rate - reach or not at_end and time <= reach then
                out[#out + 1] = floor(time * 1000 + 0.5)
            end
        end
        return out
    end
    local a, b = part(path), part(other)
    if not a or not b then return nil end
    if M.duplicate(path, other) then return false end
    local count = {}
    for _, x in ipairs(a) do
        for _, y in ipairs(b) do count[y - x] = (count[y - x] or 0) + 1 end
    end
    local most, shift = 0, nil
    for at, number in pairs(count) do
        -- Times are rounded, so the same distance can be one off.
        number = number + (count[at - 1] or 0) + (count[at + 1] or 0)
        if number > most or number == most and at < shift then most, shift = number, at end
    end
    if most < AGREE then return false end
    local there, both = {}, {}
    for _, y in ipairs(b) do there[y] = true end
    for _, x in ipairs(a) do
        local y = x + shift
        if there[y - 1] or there[y] or there[y + 1] then both[#both + 1] = x / 1000 end
    end
    shift = shift / 1000
    -- Single cuts elsewhere agree by chance. What follows can be the same as well, so cuts at both
    -- ends of the usual length count more than another one.
    local from, to, best = 1, 0, 0
    for i = 1, #both do
        local last = i
        while both[last + 1] and both[last + 1] <= both[i] + USUAL + EXACT do last = last + 1 end
        local worth = last - i + 1
        if worth >= AGREE then
            if both[last] - both[i] >= USUAL - EXACT then worth = worth + 1.5 end
            if worth > best then from, to, best = i, last, worth end
        end
    end
    if best == 0 then return false end
    local scene = { first = both[from], last = both[to], count = to - from + 1, shift = shift }
    while from > 1 and both[from] - both[from - 1] < GAP do from = from - 1 end
    while to < #both and both[to + 1] - both[to] < GAP do to = to + 1 end
    scene.from, scene.to = both[from], both[to]
    if abs(scene.last - scene.first - USUAL) <= EXACT then
        scene.start = scene.first
    else
        -- The cut at one end can be missing, or be a frame earlier in one of them.
        local function files(time)
            return (cut_at(M.cuts(path), time, EXACT) and 1 or 0) + (cut_at(M.cuts(other), time + shift, EXACT) and 1 or 0)
        end
        local after, before = files(scene.first + USUAL), files(scene.last - USUAL)
        if after ~= before then
            local start = after > before and scene.first or scene.last - USUAL
            scene[max(after, before) == 2 and "start" or "maybe"] = start
        else
            -- A card next to it can be the same too, while some cuts inside of it are not.
            local start, number = M.start_between(path, other, shift, scene.last - USUAL - GAP, scene.first + GAP, scene.first)
            if number == 4 then scene.maybe = start end
        end
        if scene.last - scene.first < LENGTH then
            local after, before = files(scene.first + SHORT), files(scene.last - SHORT)
            if max(after, before) > 0 then scene.short = after >= before and scene.first or scene.last - SHORT end
        end
    end
    return scene
end

-- Moves the ends of a section to the cuts next to them. With one of `lengths`, both ends
-- are that far apart, so a cut at one of them is enough.
function M.snap(section, cuts, lengths)
    local function near(time, reach)
        local out = {}
        for _, cut in ipairs(cuts) do
            if abs(cut - time) <= reach then out[#out + 1] = cut end
        end
        table.sort(out, function(a, b) return abs(a - time) < abs(b - time) end)
        return out
    end
    local length, standard = section.stop - section.start, nil
    for _, usual in ipairs(lengths) do
        if abs(length - usual) < 0.16 then length, standard = usual, true end
    end
    local best, least
    local function try(start, stop)
        local moved = abs(start - section.start) + abs(stop - section.stop)
        if not least or moved < least then best, least = { start = max(start, 0), stop = stop }, moved end
    end
    local starts, stops = near(section.start, NEAR_BOTH), near(section.stop, NEAR_BOTH)
    if section.start <= NEAR_BOTH then starts[#starts + 1] = 0 end
    for _, start in ipairs(starts) do
        for _, stop in ipairs(stops) do
            if abs(stop - start - length) <= OFF then try(start, stop) end
        end
    end
    if best then return best end
    starts, stops = near(section.start, NEAR), near(section.stop, NEAR)
    if standard then
        for _, start in ipairs(starts) do try(start, start + length) end
        for _, stop in ipairs(stops) do try(stop - length, stop) end
        return best or section
    end
    -- Audio tends to start late, and an opening can have another cut right after the first.
    return {
        start = #starts > 0 and min(unpack(starts)) or section.start,
        stop = stops[1] or section.stop,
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
-- `a`, then the start of the usual length that fits best, and how well. Counts from
-- `first` to `last`.
local function extent(a, b, from, shift, first, last)
    local list = {}
    for i = 1, LENGTH do list[i] = a[from + i] - b[from + i + shift] end
    table.sort(list)
    local usual = list[ceil(LENGTH / 2)]
    local function same(i) return SAME - min(abs(a[i] - b[i + shift] - usual), MOST) end
    -- Moves an end to where most of what is on the way speaks for the same scene.
    local function move(at, way, limit)
        local sum, best, found = 0, 0, 0
        for step = 1, (limit - at) * way do
            local i = way > 0 and at + step or at - step + 1
            sum = sum + same(i)
            if sum > best then best, found = sum, step end
        end
        if found > 0 then return at + way * found end
        sum = 0
        for step = 1, LENGTH / 3 do
            local i = way > 0 and at - step + 1 or at + step
            sum = sum + same(i)
            if sum < best then best, found = sum, step end
        end
        return at - way * found
    end
    local box, most
    local reach = USUAL - LENGTH
    for start = max(from - reach, first), min(from + reach, last - USUAL) do
        local sum = 0
        for i = start + 1, start + USUAL do sum = sum + same(i) end
        if not most or sum > most then box, most = start, sum end
    end
    return move(from, -1, first), move(from + LENGTH, 1, last), box, (most or -USUAL) / USUAL
end

local function find_same(path, other, at_end, reach)
    local a, b = rate_of(path), rate_of(other)
    if not a or not b then return nil end
    if M.duplicate(path, other) then return false end
    local n, x, y = LENGTH, a.root, b.root
    local first_a, first_b = at_end and max(#a - reach, 0) or 0, at_end and max(#b - reach, 0) or 0
    local count_a, count_b = min(reach, a.used - first_a), min(reach, b.used - first_b)
    if count_a < n or count_b < n then return nil end
    local sum_a, square_a = sums(x, first_a, count_a), sums(x, first_a, count_a, x)
    local sum_b, square_b = sums(y, first_b, count_b), sums(y, first_b, count_b, y)
    local best, at, shift = ALIKE, nil, nil
    for d = n - count_a, count_b - n do
        local product = 0
        local from, to = max(0, -d), min(count_a, count_b - d)
        for i = from + 1, to do
            product = product + x[first_a + i] * y[first_b + i + d]
            local j = i - n
            if j >= from then
                if j > from then product = product - x[first_a + j] * y[first_b + j + d] end
                local mine, theirs = sum_a[i] - sum_a[j], sum_b[i + d] - sum_b[j + d]
                local xx = square_a[i] - square_a[j] - mine * mine / n
                local yy = square_b[i + d] - square_b[j + d] - theirs * theirs / n
                local alike = (product - mine * theirs / n) / sqrt(max(xx * yy, 1e-6))
                if alike > best then best, at, shift = alike, j, d end
            end
        end
    end
    if not at then return false end
    shift = first_b - first_a + shift
    -- The scene can go on outside of the seconds that were searched.
    local first, last = max(0, -shift), min(a.used, b.used - shift)
    local start, stop, box, fit = extent(a, b, first_a + at, shift, first, last)
    if fit < FIT then return false end
    return { start = start, stop = stop, box = box, shift = shift, fit = fit, length = #a, other_length = #b }
end

-- A scene that `path` and `other` both have in the first or last `reach` seconds, false
-- if there is none, or nil if the files do not tell:
-- { start =, stop =, box = where it starts if it has the usual length, shift = how much
--   later it is in the other one, fit = above 0 if that is surely the same scene,
--   length =, other_length = of the files }
-- Kept, since a search that finds nothing asks for the same files several times.
local compared = {}
function M.same(path, other, at_end, reach)
    local key = table.concat({ path, other, at_end and "end" or "start", reach }, "\0")
    if compared[key] == nil then compared[key] = find_same(path, other, at_end, reach) end
    return compared[key]
end

return M
