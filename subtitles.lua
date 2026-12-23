-- Tells whether people talk in a part of an episode, from its own subtitles.
--
-- The index of a Matroska file lists every subtitle line, so only some of the lines have
-- to be read, not the video around them. Lyrics and signs have another style than the
-- dialogue. Without styles, every line counts as dialogue.

local matroska = require "matroska"
local floor, max = math.floor, math.max

local M = {}

-- Fewer lines are not the dialogue of an episode.
local FEWEST = 50
-- Shorter lines are parts of an animation.
local SHORTEST = 0.3
-- Lines read to find the style of the dialogue, and at most in the part.
local SAMPLE, MOST = 20, 30
-- So few lines of dialogue can be a sign or the last words of a scene.
local FEW = 3
-- Seconds around the part whose lines are not read for the style.
local AROUND = 5
local NOT_DIALOGUE = { "sign", "song", "forced", "comment" }

local function is_dialogue(track)
    if track.type ~= matroska.SUBTITLES or track.forced == 1 or track.encoded then return false end
    local name = (track.name or ""):lower()
    for _, word in ipairs(NOT_DIALOGUE) do
        if name:find(word) then return false end
    end
    return (track.codec or ""):find("^S_TEXT") ~= nil
end

-- What talk() needs to know about a file, or nil if its subtitles do not tell.
function M.open(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local ok, said = pcall(function()
        local info, best = matroska.open(file), nil
        for _, track in ipairs(info and info.tracks or {}) do
            if is_dialogue(track) then
                local lines = {}
                matroska.entries(info, track.number, function(time, cluster, block, duration)
                    if block and duration and duration >= SHORTEST then
                        lines[#lines + 1] = { start = time, stop = time + duration, cluster = cluster, block = block }
                    end
                end)
                if #lines >= max(FEWEST, best and #best.lines + 1 or 0) then
                    best = { path = path, info = info, lines = lines, styled = track.codec:find("ASS") or track.codec:find("SSA") }
                end
            end
        end
        return best
    end)
    file:close()
    return ok and said or nil
end

-- How many of up to `most` lines, evenly spread over the list, have each style.
local function styles(file, info, lines, most)
    local count, step = {}, max(#lines / most, 1)
    for i = 1, #lines, step do
        local line = lines[floor(i)]
        local style = matroska.block(file, info, line.cluster, line.block):match("^%d+,%d+,([^,]*),") or ""
        count[style] = (count[style] or 0) + 1
    end
    return count
end

-- Whether people talk between two times, or nil if that cannot be read.
function M.talk(said, start, stop)
    local inside, outside = {}, {}
    for _, line in ipairs(said.lines) do
        if line.start > start + 2 and line.stop < stop - 2 then
            inside[#inside + 1] = line
        elseif line.start < start - AROUND or line.start > stop + AROUND then
            outside[#outside + 1] = line
        end
    end
    if not said.styled or #inside <= FEW then return #inside > FEW end
    local file = io.open(said.path, "rb")
    if not file then return nil end
    local ok, talk = pcall(function()
        local usual, most = nil, 0
        for style, count in pairs(styles(file, said.info, outside, SAMPLE)) do
            if count > most then usual, most = style, count end
        end
        return (styles(file, said.info, inside, MOST)[usual] or 0) > FEW
    end)
    file:close()
    if ok then return talk end
end

return M
