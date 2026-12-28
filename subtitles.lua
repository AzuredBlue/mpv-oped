-- Tells whether people talk in a part of an episode, from its own subtitles.
--
-- The index of a Matroska file lists every subtitle line, so only some of the lines have
-- to be read, not the video around them. Lyrics and signs have another style than the
-- dialogue. Without styles, every line counts as dialogue unless its text says otherwise.

local matroska = require "matroska"
local abs, floor, max = math.abs, math.floor, math.max

local M = {}

-- Fewer lines are not the dialogue of an episode.
local FEWEST = 50
-- Shorter lines are parts of an animation.
local SHORTEST = 0.3
-- Lines read to find the style of the dialogue, and at most in the part.
local SAMPLE, MOST = 20, 30
-- So few lines of dialogue can be a sign or the last words of a scene.
local FEW = 3
-- An opening still counts with a narrator on a part of it.
local FEW_IN_OPENING = 6
-- Seconds around the part whose lines are not read for the style.
local AROUND = 5
-- Seconds by which the shift between two episodes can be off, and the length and the distance
-- of lines that are the same.
local NEAR, SAME = 2, 0.05
-- Seconds at both ends of an ending where the story can still go on.
local BESIDE = 10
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
                for _, entry in ipairs(matroska.entries(info, track.number)) do
                    if entry.block and entry.duration and entry.duration >= SHORTEST then
                        lines[#lines + 1] = {
                            start = entry.time, stop = entry.time + entry.duration, cluster = entry.cluster, block = entry.block,
                        }
                    end
                end
                if #lines >= max(FEWEST, best and #best.lines + 1 or 0) then
                    best = {
                        path = path, info = info, track = track.number, lines = lines,
                        styled = track.codec:find("ASS") or track.codec:find("SSA"),
                    }
                end
            end
        end
        return best
    end)
    file:close()
    return ok and said or nil
end

-- The lines between two times that are not in the subtitles of another episode, which has the
-- same scene about `shift` seconds later. Lyrics and signs are in both, at the same distance.
-- The second result has those of them that are close to one of the ends.
function M.own(said, other, start, stop, shift)
    local lines, count, most = {}, {}, 0
    for _, line in ipairs(said.lines) do
        if line.start > start + 2 and line.stop < stop - 2 then lines[#lines + 1] = line end
    end
    local function each_match(found)
        -- The index is in the order of time. Animated lyrics can be thousands of lines.
        local first = 1
        for i, line in ipairs(lines) do
            local at = line.start + shift
            while other.lines[first] and other.lines[first].start <= at - NEAR do first = first + 1 end
            for k = first, #other.lines do
                local theirs = other.lines[k]
                if theirs.start >= at + NEAR then break end
                if abs((theirs.stop - theirs.start) - (line.stop - line.start)) < SAME then
                    found(i, floor((theirs.start - at) / SAME + 0.5))
                end
            end
        end
    end
    each_match(function(_, off) count[off] = (count[off] or 0) + 1 end)
    local best
    for off, number in pairs(count) do
        number = number + (count[off - 1] or 0) + (count[off + 1] or 0)
        if number > most then best, most = off, number end
    end
    local shared, own, beside = {}, {}, {}
    each_match(function(i, off) shared[i] = shared[i] or abs(off - best) <= 1 end)
    for i, line in ipairs(lines) do
        if not shared[i] then
            own[#own + 1] = line
            if line.start < start + BESIDE or line.stop > stop - BESIDE then beside[#beside + 1] = line end
        end
    end
    return own, beside
end

-- Calls `found(style, text, left)` for up to `most` lines, evenly spread over the list, until it
-- returns true. `left` is how many are still to come.
local function each_line(said, file, lines, most, found)
    local step = max(#lines / most, 1)
    for i = 1, #lines, step do
        local line = lines[floor(i)]
        local text, style = matroska.block(file, said.info, said.track, line.cluster, line.block), ""
        if said.styled then
            style, text = text:match("^%d+,%d+,([^,]*),[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)")
        end
        if found(style or "", text or "", floor((#lines - i) / step), line) then return end
    end
end

-- Whether a text is not marked as music, a sound in brackets, or a sign in capitals.
local function is_speech(text)
    text = text:gsub("{.-}", ""):gsub("<.->", ""):gsub("\\[Nnh]", " "):match("^%s*(.-)%s*$")
    if text:find("\226\153[\170\171]") or text:find("^%[.*%]$") or text:find("^%(.*%)$") then return false end
    return text:find("[%l\128-\255]") ~= nil
end

-- A language initial can follow OP or ED on bilingual lyrics.
local function song_style(style)
    local name = style:lower()
    return name:find("%f[%a]op%a?%f[%A]") or name:find("%f[%a]ed%a?%f[%A]")
        or name:find("lyrics") or name:find("karaoke") or name:find("song")
        or name:find("opening") or name:find("ending")
end

-- Whether more than `few` of some lines are dialogue, or nil if that cannot be read. The style
-- of the dialogue is the usual one of the lines that are not between two times.
local function spoken(said, lines, few, start, stop, strict)
    if #lines <= few then return false end
    local outside = {}
    for _, line in ipairs(said.lines) do
        if line.start < start - AROUND or line.start > stop + AROUND then outside[#outside + 1] = line end
    end
    local file = io.open(said.path, "rb")
    if not file then return nil end
    local ok, talk = pcall(function()
        local speech, most = {}, 0
        local paired, previous, prior = {}, nil, nil
        each_line(said, file, lines, MOST, function(style, text, left, line)
            if is_speech(text) then
                speech[style] = (speech[style] or 0) + 1
                -- Bilingual lyrics often repeat the same interval in
                -- two styles. Count each pair only once.
                if strict and previous and prior ~= style and previous.start == line.start
                    and previous.stop == line.stop then
                    paired[style] = (paired[style] or 0) + 1
                    paired[prior] = (paired[prior] or 0) + 1
                    previous = nil
                else
                    previous, prior = line, style
                end
            end
            most = max(most, speech[style] or 0)
            return most + left <= few or not said.styled and most > few
        end)
        if most <= few or not said.styled then return most > few end
        -- Without a matching scene or song, a different style is weak
        -- evidence. Monologues, flashbacks and narration also change style.
        if strict then
            for style, n in pairs(speech) do
                local bilingual = (paired[style] or 0) > max(few, n / 2)
                if n > few and not bilingual and not song_style(style) then return true end
            end
        end
        local count, usual, second = {}, nil, 0
        each_line(said, file, outside, SAMPLE, function(style, _, left)
            count[style] = (count[style] or 0) + 1
            if not usual or count[style] > count[usual] then
                usual, second = style, usual and usual ~= style and count[usual] or second
            elseif style ~= usual then
                second = max(second, count[style])
            end
            return count[usual] > second + left
        end)
        return not usual or (speech[usual] or 0) > few
    end)
    file:close()
    if ok then return talk end
end

-- Whether people talk between two times, or nil if that cannot be read.
function M.talk(said, start, stop, strict)
    local inside = {}
    for _, line in ipairs(said.lines) do
        if line.start > start + 2 and line.stop < stop - 2 then inside[#inside + 1] = line end
    end
    return spoken(said, inside, FEW, start, stop, strict)
end

-- The music of a long opening can continue over the episode title.
-- Keep a final caption that changes between episodes at the same time.
function M.card(path, other, stop, shift)
    local function caption(path, time)
        local said = M.open(path)
        if not said or not said.styled then return end
        local last
        for _, line in ipairs(said.lines) do
            if line.start >= time then break end
            last = line
        end
        if not last or abs(last.stop - time) > NEAR or last.stop - last.start < NEAR
            or time - last.start > BESIDE then return end
        local file = io.open(path, "rb")
        if not file then return end
        local style, text
        local ok = pcall(each_line, said, file, { last }, 1, function(s, t)
            style, text = s, t:gsub("{.-}", "")
        end)
        file:close()
        if ok and text ~= "" then return last.start, style, text end
    end
    local start, style, text = caption(path, stop)
    if start then
        local there, theirs, words = caption(other, stop + shift)
        if there and abs(there - start - shift) <= NEAR and style == theirs and text ~= words then return start end
    end
end

-- Whether nobody talks in a scene that `other` has as well, see own(). Nil if the subtitles do
-- not tell. In an `ending`, single lines close to its ends count as well.
function M.silent(path, other, start, stop, shift, ending)
    local said = M.open(path)
    if not said then return nil end
    local theirs, talk = M.open(other), nil
    if theirs then
        local own, beside = M.own(said, theirs, start, stop, shift)
        if ending and spoken(said, beside, 0, start, stop) ~= false then return false end
        talk = spoken(said, own, ending and FEW or FEW_IN_OPENING, start, stop)
    else
        talk = M.talk(said, start, stop)
    end
    if talk ~= nil then return not talk end
end

return M
