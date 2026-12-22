-- Guesses where two episodes have the same scene without decoding or even reading them.
--
-- Matroska files end with an index of the places to seek to. Its times and positions
-- tell how many bytes each second takes, and the same scene takes about the same in
-- every episode. The index is a few kilobytes, the audio of a song is spread over a
-- hundred megabytes of video. It is only a hint: the audio still has to agree.
--
-- Most encoders also put a keyframe on every cut, so the index has the exact times.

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
-- Seconds that a cut can be away from a time found in the audio, if there is one at both
-- ends of a section with its length between them, and for each end alone. OFF is how much
-- the length can be off.
local NEAR_BOTH, NEAR, OFF = 1.2, 0.6, 0.12
-- Cuts per minute in an index that has them. Others have less than 1, and these 10.
local FEWEST = 3
-- Everything in front of the first cluster fits in here, apart from attachments.
local HEAD = 65536
local SEGMENT, SEEK_HEAD, SEEK, SEEK_ID, SEEK_POSITION = 0x18538067, 0x114D9B74, 0x4DBB, 0x53AB, 0x53AC
local INFO, TIMESTAMP_SCALE, TRACKS, TRACK = 0x1549A966, 0x2AD7B1, 0x1654AE6B, 0xAE
local TRACK_NUMBER, TRACK_TYPE, VIDEO = 0xD7, 0x83, 1
local CUES, CUE, CUE_TIME, CUE_PLACE, CUE_TRACK, CUE_CLUSTER = 0x1C53BB6B, 0xBB, 0xB3, 0xB7, 0xF7, 0xF1

-- A number of variable length at `at`, and where it ends. Ids keep their length bits.
local function number(data, at, id)
    local value = data:byte(at)
    if not value or value == 0 then error("damaged") end
    local length, bit = 1, 128
    while value < bit do length, bit = length + 1, bit / 2 end
    if not id then value = value - bit end
    for i = at + 1, at + length - 1 do value = value * 256 + (data:byte(i) or error("cut off")) end
    return value, at + length
end

local function unsigned(data, from, to)
    local value = 0
    for i = from, to do value = value * 256 + data:byte(i) end
    return value
end

-- Calls `found(id, first, last)` for the elements in data[from..to] that are complete.
local function each(data, from, to, found)
    while from < to do
        local id, size
        id, from = number(data, from, true)
        size, from = number(data, from)
        if from + size - 1 > #data then return end
        found(id, from, from + size - 1)
        from = from + size
    end
end

-- Times and positions in the index, for the video.
local function read(file)
    local data = file:read(HEAD) or ""
    local _, at = number(data, 1, true)
    local size
    size, at = number(data, at)
    local id
    id, at = number(data, at + size, true)
    if id ~= SEGMENT then return nil end
    _, at = number(data, at)

    local places, scale, video = {}, 1000000, nil
    local function top(id, from, to, data)
        if id == SEEK_HEAD then
            each(data, from, to, function(id, from, to)
                if id ~= SEEK then return end
                local target, place
                each(data, from, to, function(id, from, to)
                    if id == SEEK_ID then target = unsigned(data, from, to) end
                    if id == SEEK_POSITION then place = unsigned(data, from, to) end
                end)
                if target and place then places[target] = at - 1 + place end
            end)
        elseif id == INFO then
            each(data, from, to, function(id, from, to)
                if id == TIMESTAMP_SCALE then scale = unsigned(data, from, to) end
            end)
        elseif id == TRACKS then
            each(data, from, to, function(id, from, to)
                if id ~= TRACK or video then return end
                local track, kind
                each(data, from, to, function(id, from, to)
                    if id == TRACK_NUMBER then track = unsigned(data, from, to) end
                    if id == TRACK_TYPE then kind = unsigned(data, from, to) end
                end)
                if kind == VIDEO then video = track end
            end)
        end
    end
    each(data, at, #data, function(id, from, to) top(id, from, to, data) end)
    -- One element that stands somewhere else, whole.
    local function fetch(id)
        if not places[id] or not file:seek("set", places[id]) then return nil end
        local head = file:read(12) or ""
        local _, from = number(head, 1, true)
        local size
        size, from = number(head, from)
        file:seek("set", places[id] + from - 1)
        return file:read(size)
    end
    if not video then
        local tracks = fetch(TRACKS)
        if tracks then top(TRACKS, 1, #tracks, tracks) end
    end
    local cues = fetch(CUES)
    if not cues or not video then return nil end
    local times, positions = {}, {}
    each(cues, 1, #cues, function(id, from, to)
        if id ~= CUE then return end
        local time, position
        each(cues, from, to, function(id, from, to)
            if id == CUE_TIME then time = unsigned(cues, from, to) * scale / 1e9 end
            if id ~= CUE_PLACE then return end
            local track, cluster
            each(cues, from, to, function(id, from, to)
                if id == CUE_TRACK then track = unsigned(cues, from, to) end
                if id == CUE_CLUSTER then cluster = unsigned(cues, from, to) end
            end)
            if track == video then position = cluster end
        end)
        if time and position and (#times == 0 or time > times[#times] + 0.05) then
            times[#times + 1], positions[#positions + 1] = time, position
        end
    end)
    return times, positions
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
    local ok, times, positions = pcall(read, file)
    file:close()
    if not ok or not times or #times < 20 then return false end
    local at, i = {}, 1 -- positions every half second
    local count = floor(times[#times])
    for half = 0, 2 * count do
        while i < #times - 1 and times[i + 1] < half / 2 do i = i + 1 end
        local part = max(min((half / 2 - times[i]) / (times[i + 1] - times[i]), 1), 0)
        at[half] = positions[i] + part * (positions[i + 1] - positions[i])
    end
    local out = { root = {} }
    for k = 1, count do
        local bytes = max(at[min(2 * k + 1, 2 * count)] - at[max(2 * k - 3, 0)], 4000)
        out[k], out.root[k] = log(bytes), sqrt(bytes)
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

-- Times of the cuts in a file, or nil if its index does not have them.
function M.cuts(path)
    local rate = rate_of(path)
    return rate and #rate.cuts > FEWEST * #rate / 60 and rate.cuts or nil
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

-- A scene that `path` and `other` both have in the first or last `reach` seconds, false
-- if there is none, or nil if the files do not tell:
-- { start =, stop =, box = where it starts if it has the usual length, shift = how much
--   later it is in the other one, fit = above 0 if that is surely the same scene,
--   length =, other_length = of the files }
function M.same(path, other, at_end, reach)
    local a, b = rate_of(path), rate_of(other)
    if not a or not b then return nil end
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

return M
