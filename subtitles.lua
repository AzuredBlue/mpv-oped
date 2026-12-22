-- Finds the parts of an episode in which nobody talks, with its own subtitles.
--
-- The index of a Matroska file lists every subtitle line, so only the lines themselves
-- have to be read, not the video around them. Lyrics and signs are told apart by their
-- style. Some releases give lyrics the style of the dialogue, but the same lyrics are in
-- other episodes too.

local matroska = require "matroska"
local max = math.max

local M = {}

-- Fewer lines are not the dialogue of an episode.
local FEWEST = 50
-- More lines than this are moving signs or karaoke, not worth reading.
local MOST = 600
-- Shorter lines are parts of an animation.
local SHORTEST = 0.3
-- Share of the lines of the most common style that another style for dialogue has.
local COMMON = 0.12
-- Seconds in which the same song can be earlier or later in another episode, in addition.
local AROUND = 60
-- Shorter lines can be the same by chance, such as "Good morning."
local LONG = 16
local NOT_DIALOGUE = { "song", "lyric", "kara", "sign", "title", "credit", "romaji", "kanji", "note", "^op", "^ed" }

local function is_one_of(text, patterns)
    text = text:lower()
    for _, pattern in ipairs(patterns) do
        if text:find(pattern) then return true end
    end
    return false
end

-- The tracks that can have the whole dialogue, the one with most lines first. Each is a
-- list of { start =, stop =, cluster =, block = }.
local function dialogue_tracks(info)
    local out = {}
    for _, track in ipairs(info.tracks) do
        if track.type == matroska.SUBTITLES and track.forced ~= 1 and not track.encoded
            and (track.codec or ""):find("^S_TEXT") and not is_one_of(track.name or "", { "sign", "song", "forced", "comment" }) then
            local lines = {}
            matroska.entries(info, track.number, function(time, cluster, block, duration)
                if block and duration and duration >= SHORTEST then
                    lines[#lines + 1] = { start = time, stop = time + duration, cluster = cluster, block = block }
                end
            end)
            if #lines >= FEWEST then out[#out + 1] = lines end
        end
    end
    table.sort(out, function(a, b) return #a > #b end)
    while #out > 0 and #out[#out] < #out[1] / 2 do out[#out] = nil end
    return out
end

local function within(lines, from, to)
    local out = {}
    for _, line in ipairs(lines) do
        if line.stop > from and line.start < to then out[#out + 1] = line end
    end
    return out
end

-- Leaves out signs, songs and what else is no dialogue. `repeated` has the lines of other
-- episodes.
local function only_dialogue(lines, repeated)
    local count, last, most = {}, {}, 0
    local function is_other(line)
        return repeated[line.text] or is_one_of(line.style, NOT_DIALOGUE)
            or is_one_of(line.text, { "\\pos", "\\move", "\226\153\170" })
    end
    for _, line in ipairs(lines) do
        local style = line.style
        -- Lines on top of each other are one animated line.
        if line.start >= (last[style] or 0) - 0.05 then
            count[style] = (count[style] or 0) + 1
            if not is_other(line) then most = max(most, count[style]) end
        end
        last[style] = max(last[style] or 0, line.stop)
    end
    local out = {}
    for _, line in ipairs(lines) do
        if not is_other(line) and count[line.style] >= COMMON * most then out[#out + 1] = line end
    end
    return out
end

local function gaps(lines, from, to, least, out)
    local at = from
    for _, line in ipairs(lines) do
        if line.start - at >= least then out[#out + 1] = { start = at, stop = line.start } end
        at = max(at, line.stop)
    end
    if to - at >= least then out[#out + 1] = { start = at, stop = to } end
end

-- The lines of an episode between two times, with style and text, and the lines of its other
-- tracks without. Nil if there are none that can be used.
local function read(path, from, to)
    local file = io.open(path, "rb")
    if not file then return nil end
    local ok, lines, others = pcall(function()
        local info = matroska.open(file)
        local tracks = info and dialogue_tracks(info) or {}
        for i, track in ipairs(tracks) do tracks[i] = within(track, from, to) end
        local lines = table.remove(tracks, 1)
        if not lines or #lines > MOST then return nil end
        for _, line in ipairs(lines) do
            local data = matroska.block(file, info, line.cluster, line.block)
            line.style, line.text = data:match("^%d+,%d+,([^,]*),[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)")
            if not line.style then line.style, line.text = "", data end
        end
        return lines, tracks
    end)
    file:close()
    if ok then return lines, others end
end

local function texts(lines, out)
    for _, line in ipairs(lines) do
        if #line.text >= LONG then out[line.text] = true end
    end
    return out
end

-- The parts between two times that are without dialogue for `least` seconds or longer, or
-- nil if the subtitles do not tell. `others` are the nearest episodes. If all of them seem
-- to have dialogue throughout as well, it is only that lyrics look like dialogue here.
function M.quiet(path, from, to, least, others)
    local lines, tracks = read(path, from, to)
    if not lines then return nil end
    local out, repeated, theirs = {}, {}, {}
    for _, track in ipairs(tracks) do gaps(track, from, to, least, out) end
    for _, other in ipairs(others) do
        theirs[#theirs + 1] = read(other, from - AROUND, to + AROUND)
        texts(theirs[#theirs] or {}, repeated)
    end
    gaps(only_dialogue(lines, repeated), from, to, least, out)
    if #out > 0 then return out end
    local mine = texts(lines, {})
    for _, lines in ipairs(theirs) do
        gaps(only_dialogue(lines, mine), from, to, least, out)
        if #out > 0 then return {} end
    end
    return nil
end

return M
