-- Finds the opening or the ending of one episode.
--
-- Order of work, cheapest first: the result cache, the pictures that other episodes have as
-- well, the known songs of the show, then comparing the sound with other episodes. Reading the
-- files takes nearly all of the time, so audio is read in steps and only until the answer is
-- certain.

local cache = require "cache"
local decode = require "decode"
local frames = require "frames"
local index = require "index"
local match = require "match"
local show = require "show"
local subtitles = require "subtitles"
local window = require "window"
local ITEM, CENTER = window.ITEM, window.CENTER
local LOUD_STEP, LOUD_PER_ITEM = window.LOUD_STEP, window.LOUD_PER_ITEM
local abs, ceil, floor, max, min = math.abs, math.ceil, math.floor, math.max, math.min

-- trace: gets what happens on the way, as for string.format. For debugging.
-- hurry: whether to answer as soon as possible, which leaves out keeping the song of an
--   opening.
local M = { trace = function() end, hurry = true }

-- part: which part of a file it is in.
-- windows: seconds to read there: near, normal and wide. Of 501 openings and 526
--   endings with known chapters, the normal window holds 95% and the wide one more
--   than 98%.
local KINDS = {
    op = { part = "head", other = "tail", windows = { 200, 360, 720 } },
    ed = { part = "tail", other = "head", windows = { 150, 240, 480 } },
}
local NORMAL = 2
-- Films have no OP and are not worth reading; clips are too short to have one.
M.SHORTEST_EPISODE, M.LONGEST_EPISODE = 240, 4200
-- Lengths a section can have. Shorter shared audio is a logo, a sponsor card, an
-- eyecatch or reused background music, longer is the same episode twice.
local SHORTEST, LONGEST = 50, 240
-- TV sections are cut to these lengths, give or take a few frames.
local STANDARD = { 90, 60.05 }
-- Loudness of the gap between two programme parts, in dB. Dialogue is above 50.
local QUIET = 25
-- An end this close to the end of the file is the end of the file: what is left is a
-- second or two of black.
local LEFTOVER = 4
-- Streaming services put minutes of silent credits for the dubs behind the episode,
-- after a jingle. With no more sound than JINGLE and at least CARDS seconds left,
-- nothing worth watching follows.
local JINGLE, CARDS = 5, 20
-- Other episodes to compare with in each window, and in the last one if those have the
-- song, but do not settle it. Some shows have several cuts of a song, or often talk
-- over it.
local EPISODES, MOST_EPISODES = { 1, 2, 4 }, 10
-- Mean bit errors up to which music is still recognisable under speech. Unrelated
-- audio stays above 13 over a few seconds.
local AUDIBLE = 12
-- Mean bit errors of music that nothing covers.
local CLEAN = 5
-- Values averaged for both (3 s).
local BLOCK = 24
-- Share of a known song that has to match clearly. The rest has to be audible.
local CLEAR = 0.6
-- Largest share of an opening that may have voices or effects on top of the music.
local OBSCURED = 0.3
-- An ending with those plays over a scene, which must not be skipped. The loudness
-- shows them best: two copies of a song differ by about 0.5 dB, a voice on one of them
-- makes that VOICE or more over VOICE_SPAN seconds. Differences below FLOOR dB are
-- inaudible.
local VOICE, VOICE_SPAN, FLOOR = 3, 2, 30
-- For an epilogue without voices the song is turned down by DUCKED dB or more up to its
-- end, for at least DUCKED_SPAN seconds. If that is most of the song, only the mix is
-- another one.
local DUCKED, DUCKED_SPAN = 1.1, 8
-- Seconds around the ends of a section in which the exact cut is looked for.
local EDGE = 4
-- Smallest share of an ending without voices. It is cut to that share, so that one
-- can start while the last scene goes on, or the next scene before it is over.
local ALONE = 0.7
-- Less than PIECE seconds of an ending song with more than FAR seconds after it are no
-- ending, unless they have a standard length: characters sing it, or it is one of several
-- songs in long credits. Of 787 endings, that was only true for two wrong ones.
local PIECE, FAR = 75, 60
-- Seconds read before and after a scene that index.lua finds. If less than REST is left
-- of the file, that is read too. Other episodes to try that with, and to listen to. The
-- best of the first NEARLY is taken, or at once one that fits by CLEARLY or more.
local AROUND, REST = 10, 30
local HINTS, NEARLY, LISTEN, CLEARLY = 14, 6, 2, 0.05
-- Seconds that are listened to around the places where a section can start, how many of those
-- are too many, and how far outside of a silence its cut can be.
local MARGIN, CARD, WIDEST, BESIDE = 1, 6, 40, 0.5
-- Seconds that the section can be off between the pictures and the sound, and of sound that
-- separate two silences.
local AGREED, PAUSE = 0.7, 0.1
-- Of an opening, only this much on the inside of its ends is read, if the scene has the
-- length of one, give or take PARTS_OFF seconds.
local INSIDE, PARTS_OFF = 8, 10
local BETWEEN = 60 -- loudness of the rest, in dB
-- Seconds by which the audio that two episodes share can begin before a section.
local LATE = 10
-- Seconds around a guess in which the silence at the start of a section is looked for, and
-- by how much that can correct a section that the audio of one other episode gives.
local GUESS, CORRECT = 6, 5
-- Loudness of the silence before and after a song, in dB, seconds of it that a song can have
-- itself, and by how much the length between the two can be off.
local SILENT, PAUSES, OFF = 15, 0.3, 0.1
-- Seconds of audio between two looks for known songs and for other matches.
local ASK_SONGS, ASK_EPISODES = 4, 12

-- Sections -------------------------------------------------------------------

local function length(s) return s.stop - s.start end

local function overlap(a, b) return min(a.stop, b.stop) - max(a.start, b.start) end

local function in_place(section, kind, duration)
    if kind == "op" then return section.start < duration / 2 end
    return section.stop > duration / 2
end

-- Turns the span of a run into exact times, and says whether they are certain.
--
-- The cuts around a section are short silences, which belong to neither side's
-- audio, so the run alone is up to a second off. It can also go on into a jingle or
-- a card that follows in both episodes. A standard length whose ends fall on a gap in
-- both episodes settles all of that. `loudness` is that of the louder episode.
--
-- Some shows play the same prologue before every opening. The opening is then the
-- last part of the run. Endings are the other way round: more credits follow them.
--
-- `edges` gives the times at which the two episodes start and stop being the same, or
-- nil where that is not clear.
function M.place(kind, run, duration, loudness, edges)
    local STEP = 0.025
    local first, last
    if edges then first, last = edges() end
    local best, best_cost
    for _, standard in ipairs(STANDARD) do
        local reach = kind == "op" and standard == 90 and max(length(run) - standard + 3, 12) or 12
        for k = -120, floor(reach / STEP) do
            local start = run.start + k * STEP
            for extra = -2, 2 do
                local stop = start + standard + extra * 0.05
                if start >= 0 and stop <= duration + 0.1 and stop >= run.stop - 20 and stop <= run.stop + 4.5 then
                    local at_start, at_stop = loudness(start), loudness(stop)
                    -- Audio can run right up to a cut on one side, but not on a side
                    -- where the run goes on, and not for the less common length.
                    local strict = standard < 90 or start > run.start + 12
                    local start_ok = at_start <= QUIET or not strict and start < max(run.start, first or 0) + 1
                    local stop_ok = at_stop <= QUIET or not strict and stop > run.stop - 1.5
                    if start_ok and stop_ok and min(at_start, at_stop) <= QUIET then
                        local cost = at_start + at_stop + abs(stop - run.stop)
                            + (first and 10 * abs(start - first) or 3 * abs(start - (run.start - 0.5)))
                        -- The silence before a cut belongs to the part before it.
                        for k = 1, 4 do
                            if loudness(start + k * 0.5) <= QUIET then cost = cost + 3 end
                        end
                        if not best or cost < best_cost then
                            best, best_cost = { start = start, stop = stop }, cost
                        end
                    end
                end
            end
        end
    end
    if best then
        best.start = max(best.start, 0)
        return best, true
    end

    local function gap(from, to)
        local quietest, at = QUIET, nil
        for k = 0, floor((to - from) / STEP) do
            local level = loudness(from + k * STEP)
            if level < quietest or level == quietest and not at then quietest, at = level, from + k * STEP end
        end
        return at
    end
    local start = gap(run.start - 1.5, run.start + 0.3)
    local stop = gap(run.stop - 1, run.stop + 1)
    if not start and first then
        for _, standard in ipairs(STANDARD) do
            local counted = first + standard
            if last and abs(last - counted) < 0.3 then return { start = first, stop = counted }, true end
            -- A title card that all episodes have can follow an opening.
            if kind == "op" and run.stop > counted - 1 and run.stop < counted + 10 then
                return { start = first, stop = counted }, false
            end
        end
    end
    if not start and stop then
        -- A song that starts under the last scene has no gap in front of it. The
        -- section starts later then, a standard length before its end. That is the first
        -- of the gaps, because a logo can follow in both episodes.
        local counted = (first or run.start) + STANDARD[1]
        local ending = gap(counted, min(run.stop + 1, counted + LATE))
        if ending then start, stop = ending - STANDARD[1], ending end
    end
    return { start = max(start or first or run.start - 0.5, 0), stop = stop or run.stop }, false
end

-- Sections of the usual length between two silences of one episode, with sound in between.
local function between_silences(w, kind, duration, path)
    local loud, silent, out = w.loud, { [0] = 0 }, {}
    for i, level in ipairs(loud) do silent[i] = silent[i - 1] + (level <= SILENT and 1 or 0) end
    local edge, usual = floor(1 / LOUD_STEP), STANDARD[1]
    -- Whether there is silence `usual` seconds after a value, and sound up to there.
    local function closes(i)
        for at = i + floor((usual - OFF) / LOUD_STEP), min(i + ceil((usual + OFF) / LOUD_STEP), #loud) do
            if loud[at] <= SILENT and (silent[at - edge] - silent[i + edge]) * LOUD_STEP <= PAUSES then return true end
        end
        return false
    end
    for i = 1, #loud do
        if loud[i] <= SILENT and closes(i) then
            local start = w.start + (i - 1) * LOUD_STEP
            local section = { start = start, stop = start + usual }
            if in_place(section, kind, duration) then
                -- The silence belongs to what is before it, so its last value counts.
                local same = #out > 0 and start - out[#out].start < 1.5
                out[same and #out or #out + 1] = section
            end
        end
    end
    -- An opening at the start can lose a few frames when the file is cut.
    -- Require a real cut with silence just before it, and keep that exact
    -- frame rather than counting a full song into the first scene.
    if #out == 0 and kind == "op" and w.start == 0 and loud[1] and loud[1] <= SILENT then
        for _, cut in ipairs(index.cuts(path) or {}) do
            if cut > usual then break end
            local at = floor(cut / LOUD_STEP)
            if cut >= usual - BESIDE and loud[at] and loud[at] <= SILENT
                and (silent[at - edge] - silent[edge]) * LOUD_STEP <= PAUSES then
                out[#out + 1] = { start = 0, stop = cut, exact = true }
            end
        end
    end
    return out
end

-- The one of them that starts nearest to one of the times, if it is as near as GUESS.
local function nearest(sections, times)
    local best, least = nil, GUESS
    for _, section in ipairs(sections) do
        for _, time in ipairs(times) do
            if abs(section.start - time) < least then best, least = section, abs(section.start - time) end
        end
    end
    return best
end

-- Runs -----------------------------------------------------------------------

-- Grows a run over neighbouring audio where the same music goes on under speech.
local function extend(run, a, b)
    local x, y, count = run.a, run.b, run.len
    local function goes_on(i, j)
        if match.errors(a, i, b, j, BLOCK) >= AUDIBLE * BLOCK then return false end
        -- Silence is the same everywhere.
        for k = i + 1, i + BLOCK do
            if a[k] ~= match.SILENCE then return true end
        end
        return false
    end
    while x >= BLOCK and y >= BLOCK and goes_on(x - BLOCK, y - BLOCK) do
        x, y, count = x - BLOCK, y - BLOCK, count + BLOCK
    end
    while x + count + BLOCK <= #a and y + count + BLOCK <= #b and goes_on(x + count, y + count) do
        count = count + BLOCK
    end
    return { a = x, b = y, len = count }
end

-- Share of a run in which other sound covers the music.
local function obscured(run, a, b)
    local blocks, covered = floor(run.len / BLOCK), 0
    for i = 0, blocks - 1 do
        if match.errors(a, run.a + i * BLOCK, b, run.b + i * BLOCK, BLOCK) > CLEAN * BLOCK then
            covered = covered + 1
        end
    end
    return covered / max(blocks, 1)
end

-- How much two copies of a section differ in loudness, in dB: a list with a value every
-- LOUD_STEP seconds, and the number of values up to the end of the section. It goes on
-- for EDGE seconds before and after it. `shift` is how far the clock of `b` is ahead.
-- The last result is how much lower `a` is, in the same way.
local function differences(section, a, b, shift)
    -- Averaged over 0.1 s, because the two are never aligned exactly.
    local function level(w, i)
        local loud, sum = w.loud, 0
        if not loud[i - 2] or not loud[i + 2] then return false end
        for k = i - 2, i + 2 do sum = sum + max(loud[k], FLOOR) end
        return floor(sum / 5 + 0.5)
    end
    local count, edge = floor(length(section) / LOUD_STEP), floor(EDGE / LOUD_STEP)
    local first = floor((section.start - a.start) / LOUD_STEP + 0.5)
    local second = floor((section.start + shift - b.start) / LOUD_STEP + 0.5)
    local mine, theirs = {}, {}
    for i = 1 - edge, count + edge do mine[i] = level(a, first + i) end
    for i = -5 - edge, count + edge + 6 do theirs[i] = level(b, second + i) end
    -- Nothing is known outside of the windows.
    local function between(i, offset)
        return mine[i] and theirs[i + offset] and mine[i] - theirs[i + offset] or nil
    end
    local best, best_offset, best_gain
    -- The shift of a run is only known to a tenth of a second.
    for offset = -6, 6 do
        local seen, total = {}, 0
        for i = 1, count do
            local d = between(i, offset) or 0
            seen[d] = (seen[d] or 0) + 1
        end
        -- One of them can be louder throughout.
        local gain, below = -100, 0
        while below < count / 2 do gain, below = gain + 1, below + (seen[gain + 1] or 0) end
        for d, times in pairs(seen) do total = total + min(abs(d - gain), 10) * times end
        if not best or total < best then best, best_offset, best_gain = total, offset, gain end
    end
    local list, lower = {}, {}
    for i = 1 - edge, count + edge do
        lower[i] = best_gain - (between(i, best_offset) or best_gain)
        list[i] = min(abs(lower[i]), 10)
    end
    return list, count, lower
end

-- Where two copies start (`way` = 1) or stop (-1) being the same, as an index into the
-- list that differences() gives, near index `at`. Nil if that is not clear.
local function change(list, at, way)
    local reach, span = floor(EDGE / LOUD_STEP), floor(VOICE_SPAN / LOUD_STEP)
    local best, found
    local cost = 0
    for i = at - way * (reach - 1), at + way * reach, way do
        -- What is outside should differ, what is inside should not.
        cost = cost + VOICE / 2 - min(list[i] or 0, VOICE)
        if not best or cost < best then best, found = cost, i + way end
    end
    local outside, inside = 0, 0
    for i = 1, span do
        outside, inside = outside + (list[found - way * i] or 0), inside + (list[found + way * (i - 1)] or 0)
    end
    return outside > VOICE / 2 * span and inside < outside / 2 and found or nil
end

-- How many of the values up to `stop` belong to an epilogue that plays over the song.
local function epilogue(lower, start, stop)
    local sum, best, found = 0, 0, 0
    for i = stop, start + 1, -1 do
        sum = sum + max(min(lower[i], VOICE), -VOICE) - DUCKED
        if sum > best then best, found = sum, stop - i + 1 end
    end
    return found * LOUD_STEP >= DUCKED_SPAN and found < (stop - start) / 2 and found or 0
end

-- The part of an ending in which the song is alone, or nil if that is too little.
-- Leaves an end as it is when the song is alone up to there.
local function alone(section, a, b, shift)
    local difference, count, lower = differences(section, a, b, shift)
    local span, sum = floor(VOICE_SPAN / LOUD_STEP), 0
    local half = floor(span / 2)
    local from, start, stop = 0, 0, 0
    for i = 1, count + 1 do
        sum = sum + (i <= count and difference[i] or 0) - (i > span and difference[i - span] or 0)
        if i > count or i >= span and sum >= VOICE * span then
            local to = i > count and count or i - half
            if to - from > stop - start then start, stop = from, to end
            from = i - half
        end
    end
    stop = stop - epilogue(lower, start, stop)
    if (stop - start) * LOUD_STEP < max(ALONE * length(section), SHORTEST) then return nil end
    return {
        start = start * LOUD_STEP > 2 and section.start + start * LOUD_STEP or section.start,
        stop = (count - stop) * LOUD_STEP > 2 and section.start + stop * LOUD_STEP or section.stop,
    }
end

-- Audio that `a` shares with another episode, on `a`'s clock. A list of
-- { section =, shift = how far the other clock is ahead, first =, last = the values
--   that matched, certain = cut like a TV section, so one other episode is enough,
--   trimmed = only the part of an ending in which nothing else is heard }
-- and a list of the parts that have something else on top in one of the two. The last result is
-- whether more of `b` has to be read, since something goes on where it was cut off.
local function shared(a, b, kind, duration, probes)
    local runs = match.runs(a.items, b.items, floor(SHORTEST / 2 / ITEM), nil, probes)
    for _, run in ipairs(runs) do
        if run.len * ITEM > LONGEST then return {}, {} end -- the same episode twice
    end
    local out, covered, open = {}, {}, false
    for _, run in ipairs(runs) do
        run = extend(run, a.items, b.items)
        -- Cut off by the edge of what has been read, not by the episode.
        local function cut(w, first)
            return first < BLOCK and w.start > 0 or first + run.len + BLOCK > #w.items and not w.to_end
        end
        open = open or cut(b, run.b)
        if not cut(a, run.a) and not cut(b, run.b) then
            local shift = window.time(b, run.b) - window.time(a, run.a)
            local last = run.a + run.len
            local span = {
                start = run.a == 0 and a.start == 0 and 0 or window.time(a, run.a),
                stop = last == #a.items and a.to_end and duration or window.time(a, last),
            }
            local section, certain = M.place(kind, span, duration, function(t)
                return max(window.loudness(a, t), window.loudness(b, t + shift))
            end, function()
                local list, count = differences(span, a, b, shift)
                local first, last = change(list, 1, 1), change(list, count, -1)
                return first and max(span.start + (first - 1) * LOUD_STEP, 0), last and span.start + last * LOUD_STEP
            end)
            local whole = section
            if kind == "ed" then
                section = alone(whole, a, b, shift)
                -- If the story in front of it was left out, some of it can still be there.
                if section and section.start > whole.start and section.stop == whole.stop then
                    local over = length(section) - STANDARD[1]
                    local after = max(window.loudness(a, section.stop), window.loudness(b, section.stop + shift))
                    if over > 0 and over < LATE and after <= QUIET then section.start = section.start + over end
                end
            elseif obscured(run, a.items, b.items) > OBSCURED then
                section = nil
            end
            if not section then covered[#covered + 1] = whole end
            if section and length(section) >= SHORTEST and length(section) < LONGEST then
                local trimmed = section.start ~= whole.start or section.stop ~= whole.stop
                out[#out + 1] = {
                    section = section, shift = shift, first = run.a, last = last,
                    certain = certain and not trimmed, trimmed = trimmed,
                }
            end
        end
    end
    return out, covered, open
end

-- Known songs ----------------------------------------------------------------

-- Keeps the values that lie inside the section and matched another episode.
local function make_song(kind, w, section, found)
    local first = max(ceil((section.start - w.start) / ITEM), found.first)
    local last = max(min(floor((section.stop - w.start - 2 * CENTER) / ITEM), found.last), first)
    local items, loud = {}, {}
    for i = first + 1, last do items[#items + 1] = w.items[i] end
    for i = first * LOUD_PER_ITEM + 1, last * LOUD_PER_ITEM do loud[#loud + 1] = w.loud[i] end
    return {
        kind = kind, lead = w.start + first * ITEM - section.start, length = length(section),
        items = items, loud = loud,
    }
end

-- A song counts only as a whole, because an insert song in the middle of a scene would
-- match in part. Only an ending can be cut, see ALONE. `checked` values of the window
-- have been searched before.
function M.match_song(w, song, kind, duration, checked)
    -- Credits can go on in silence, which never counts as a match.
    local audible = 0
    for _, v in ipairs(song.items) do
        if v ~= match.SILENCE then audible = audible + 1 end
    end
    local from = max((checked or 0) - #song.items - 2 * BLOCK, 0)
    local run = match.runs(w.items, song.items, floor(audible * CLEAR), from)[1]
    if not run then return nil end
    local grown = extend(run, w.items, song.items)
    local start = w.start + (run.a - run.b) * ITEM - song.lead
    local section = { start = max(start, 0), stop = min(start + song.length, duration) }
    if kind == "ed" then
        if start < w.start - 1 or section.stop > window.stop(w) + 1 and not w.to_end then return nil end
        section = alone(section, w, { start = 0, loud = song.loud }, -start - song.lead)
        if not section then return nil end
    elseif grown.b > BLOCK or grown.b + grown.len + BLOCK < #song.items
        or obscured(grown, w.items, song.items) > OBSCURED then
        return nil
    end
    return in_place(section, kind, duration) and section or nil
end

-- Whether this shared audio is a piece of a known opening or ending.
local function only_part_of(found, w, song)
    for _, run in ipairs(match.runs(w.items, song.items)) do
        local known = { start = window.time(w, run.a), stop = window.time(w, run.a + run.len) }
        if overlap(known, found.section) > length(found.section) / 2 then return true end
    end
    return false
end

-- Reading --------------------------------------------------------------------

local pick = { language = "" } -- the audio track, see decode.lua
local tracks = {}              -- what is known about each file, by path
local decoded = 0              -- seconds

-- Decodes from the end of a window on. `enough` is asked every few seconds, and at
-- the end, whether to stop; it gets the number of values it has seen before.
local function read_on(path, track, w, from, seconds, enough, every)
    local writer
    local asked, checked, stopped = 0, 0, false
    local got = 0
    local meta, problem = decode.decode(path, pick, from, seconds, function(meta, data)
        if not writer then
            if from < 0 then w.start = max(meta.duration + from, 0) end
            track.duration = meta.duration
            writer = window.writer(w)
        end
        writer:push(data)
        got = got + #data / 22050
        if got >= asked + every then
            asked = got
            stopped = enough(w, meta.duration, checked)
            checked = #w.items
            return stopped
        end
    end)
    if not meta then return nil, problem end
    if not writer then return nil, "no audio" end
    decoded = decoded + got
    w.to_end = not stopped and not seconds
    if not stopped then enough(w, meta.duration, checked) end
    return w
end

local function read_head(path, track, want, enough, every)
    -- A scene saved for comparison with an ending can miss the cold open.
    -- Only a window from zero is a prefix we can resume here.
    local w = track.head
    if w and w.start > 0 then w = nil end
    if w and (enough(w, track.duration, 0) or window.stop(w) >= want - 1 or w.to_end) then return w end
    w = w or window.new(0)
    local from = window.resume(w)
    track.head = nil
    local problem
    track.head, problem = read_on(path, track, w, from, want - from, enough, every)
    return track.head, problem, true
end

-- Adds what is missing before a window, back to `from`, by a whole number of values.
local function widen(path, track, w, from)
    local count = min(ceil((w.start - from) / ITEM), floor(w.start / ITEM))
    if count <= 0 then return w end
    local wide = window.new(w.start - count * ITEM)
    local ok, problem = read_on(path, track, wide, wide.start, count * ITEM + window.CONTEXT,
        function() return false end, math.huge)
    if not ok then return nil, problem end
    return window.join(wide, count, w)
end

local function read_tail(path, track, want, enough, every)
    local w = track.tail
    if not w then
        local problem
        track.tail, problem = read_on(path, track, window.new(0), -want, nil, enough, every)
        return track.tail, problem, true
    end
    if enough(w, track.duration, 0) then return w end
    local added = false
    -- Read on to the end if an earlier search stopped before it.
    if not w.to_end then
        local problem
        track.tail = nil
        -- Silence alone would look like a failed seek, see decode.lua.
        while w.items[#w.items] == match.SILENCE do w.items[#w.items] = nil end
        w, problem = read_on(path, track, w, window.resume(w), nil, enough, every)
        if not w then return nil, problem end
        track.tail, added = w, true
    end
    if track.duration - w.start < want - 1 and w.start > 0 then
        local wide, problem = widen(path, track, w, track.duration - want)
        if not wide then return nil, problem end
        track.tail, added = wide, true
        enough(track.tail, track.duration, 0)
    end
    return track.tail, nil, added
end

local function key_of(path) return cache.key(path, pick.language, pick.id) end

-- Seconds at the end of a window without sound, such as silent credits.
local function silent_end(w)
    local last = #w.loud
    while last > 0 and w.loud[last] <= QUIET do last = last - 1 end
    return (#w.loud - last) * LOUD_STEP
end

-- The first or last `want` seconds of a file, from the cache as far as possible. The
-- last ones are counted from where the sound ends.
local function read(path, kind, want, enough, every)
    local key = key_of(path)
    if not key then return nil, "cannot read the file" end
    local track = tracks[path] or cache.track(key) or {}
    tracks[path] = track
    if track.duration then want = min(want, track.duration / 2) end
    local reader = kind == "op" and read_head or read_tail
    local w, problem, added = reader(path, track, want, enough, every)
    local rules = KINDS[kind].windows
    local silent = kind == "ed" and w and w.to_end and silent_end(w) or 0
    if silent > LEFTOVER then
        local more
        w, problem, more = reader(path, track, min(want + silent, rules[#rules], track.duration / 2), enough, every)
        added = added or more
    end
    if w and added then cache.save_track(key, track) end
    return w, problem
end

-- Search ---------------------------------------------------------------------

-- Whether the episodes sharing a section have nothing more than it in common there.
-- If they do, this episode only has part of an opening or ending.
local function confirmed(candidate, kind)
    local votes = candidate.votes
    local first, second = votes[1], votes[#votes]
    local a, b = tracks[first.path][KINDS[kind].part], tracks[second.path][KINDS[kind].part]
    if not a or not b then return true end
    local here = { start = candidate.section.start + first.shift, stop = candidate.section.stop + first.shift }
    for _, run in ipairs(match.runs(a.items, b.items)) do
        run = extend(run, a.items, b.items)
        local between = { start = window.time(a, run.a), stop = window.time(a, run.a + run.len) }
        if overlap(between, here) > length(here) / 2 and length(between) > length(here) + 5 then return false end
    end
    return true
end

-- The candidate that a section found with another episode belongs to.
local function candidate_for(candidates, section)
    for _, c in ipairs(candidates) do
        if abs(c.section.start - section.start) < 4 and abs(c.section.stop - section.stop) < 4 then
            -- Each episode can share a second or two more, such as a sound that
            -- varies. Only what all have is the section.
            c.section = {
                start = max(c.section.start, section.start),
                stop = min(c.section.stop, section.stop),
            }
            return c
        end
    end
    candidates[#candidates + 1] = { section = section, votes = {} }
    return candidates[#candidates]
end

-- Adds the song that the two nearest episodes share with each other. They have been
-- read already, `heard` has what, and a first episode often goes without the usual opening.
local function learn(kind, siblings, songs, heard)
    local a, b = heard[siblings[1].path], heard[siblings[2].path]
    if not a or not b then return end
    local duration = tracks[siblings[1].path].duration
    for _, found in ipairs(shared(a, b, kind, duration)) do
        if found.certain and in_place(found.section, kind, duration) then
            M.trace("%s: episodes %g and %g share a song", kind, siblings[1].number, siblings[2].number)
            table.insert(songs, 1, make_song(kind, a, found.section, found))
            return songs[1]
        end
    end
end

local function is_piece(section, duration)
    for _, standard in ipairs(STANDARD) do
        if abs(length(section) - standard) < 0.5 then return false end
    end
    return length(section) < PIECE and duration - section.stop > FAR
end

-- Whether the episode is over after a section, see CARDS. Nil if more has to be read.
local function nothing_follows(w, time, duration)
    if duration - time < LEFTOVER then return true end
    if duration - time < CARDS or not w then return false end
    local sound = 0
    for i = max(floor((time - w.start) / LOUD_STEP), 0) + 1, #w.loud do
        if w.loud[i] > QUIET then sound = sound + LOUD_STEP end
        if sound > JINGLE then return false end
    end
    return w.to_end or nil
end

-- For read(): looks for known songs on the way, and stops when one is there. The second
-- function returns where it is, and moves the song to the front.
local function look_for(songs, kind)
    local hit, hit_song
    return function(w, duration, checked)
        for i, song in ipairs(songs) do
            if hit then break end
            hit, hit_song = M.match_song(w, song, kind, duration, checked), i
        end
        -- What follows an ending decides where it stops.
        return hit and (kind == "op" or nothing_follows(w, hit.stop, duration) ~= nil)
    end, function()
        if hit then table.insert(songs, 1, table.remove(songs, hit_song)) end
        return hit
    end
end

local function is_episode(track)
    return track.duration >= M.SHORTEST_EPISODE and track.duration < M.LONGEST_EPISODE
end

-- Audio from `from` to `to`, or to the end without it. All pieces that have been read are kept,
-- and start at multiples of ITEM, so that only what is missing next to them is read.
local function hear(path, track, from, to, enough, every)
    if to and to >= (track.duration or math.huge) then to = nil end
    local kept = track.kept or {}
    track.kept = kept
    local at, w = #kept + 1, nil
    for i, piece in ipairs(kept) do
        if piece.start < (to or math.huge) and window.stop(piece) > from then at, w = i, piece end
    end
    local before = w and max(w.start - from, 0)
    local after = w and (w.to_end and 0 or max((to or math.huge) - window.stop(w), 0))
    local problem
    -- With something missing on both sides, one long read can be less than two.
    if not w or before > 0 and after > 0 and before + after > window.stop(w) - w.start then
        if w then from, to = min(from, w.start), to and max(to, window.stop(w)) end
        from = floor(from / ITEM) * ITEM
        w, problem = read_on(path, track, window.new(from), from, to and to - from + 0.1, enough, every)
    else
        if after > 0 then
            -- Silence alone would look like a failed seek, see decode.lua.
            while w.items[#w.items] == match.SILENCE do w.items[#w.items] = nil end
            local resume = window.resume(w)
            w, problem = read_on(path, track, w, resume, to and to - resume + 0.1, enough, every)
        end
        if w and before > 0 then w, problem = widen(path, track, w, from) end
        if w then enough(w, track.duration, 0) end
    end
    if w then kept[at] = w else table.remove(kept, at) end
    return w, problem
end

local function all() return false end

-- The same, also from what the cache has of the beginning or the end of the file.
local function read_scene(path, kind, from, to, enough, every)
    local key = key_of(path)
    if not key then return nil end
    local track, part = tracks[path] or cache.track(key) or {}, KINDS[kind].part
    tracks[path] = track
    local w = track[part]
    if w and w.start <= from and (w.to_end or to and window.stop(w) >= to) then
        enough(w, track.duration, 0)
        return w
    end
    local read = hear(path, track, from, to, enough, every)
    -- Keep openings after a cold open too. A premiere can play the usual
    -- opening as its ending, and the ED worker can reuse this comparison.
    if read and (not w or read.start <= w.start and window.stop(read) >= window.stop(w)) then
        track[part] = read
        cache.save_track(key, track)
    end
    return read
end

-- Reads two parts, given as { from, to }. What is between them counts as silence, which
-- never decides whether two episodes match.
local function read_parts(path, first, second)
    local track = tracks[path] or {}
    local a = hear(path, track, first[1], first[2], all, math.huge)
    local b = a and hear(path, track, second[1], second[2], all, math.huge)
    if not b then return nil end
    tracks[path] = track
    if b.start <= a.start then return b end
    local count = floor((b.start - a.start) / ITEM + 0.5)
    local w = window.new(a.start)
    for i = 1, count do w.items[i] = a.items[i] or match.SILENCE end
    for i = 1, count * LOUD_PER_ITEM do w.loud[i] = a.loud[i] or BETWEEN end
    return window.join(w, count, b)
end

-- Compares only the ends of a scene that is as long as an opening or ending. They have to be
-- the same in both episodes, a standard length apart, with a cut on both sides.
local function ends_match(path, other, kind, scene)
    local start, stop = scene.start, scene.stop
    if abs(stop - start - STANDARD[1]) > PARTS_OFF then start, stop = scene.box, scene.box + STANDARD[1] end
    local off = stop - start - STANDARD[1]
    local first = { min(start, start + off) - AROUND, max(start, start + off) + INSIDE }
    local second = { min(stop, stop - off) - INSIDE, max(stop, stop - off) + AROUND }
    local function parts(path, shift)
        return read_parts(path, { max(first[1] + shift, 0), first[2] + shift }, { second[1] + shift, second[2] + shift })
    end
    local mine = parts(path, 0)
    local theirs = mine and parts(other, scene.shift)
    if not theirs then return nil end
    local duration = tracks[path].duration
    for _, found in ipairs(shared(mine, theirs, kind, duration)) do
        if found.certain and in_place(found.section, kind, duration) then return found.section end
    end
end

-- Tries the places where the files themselves look the same. Returns the same as
-- search(), or nil if that does not settle it, and then whether no file looks alike.
local function search_scenes(path, kind, siblings, songs)
    local rules = KINDS[kind]
    local mine, mine_from, mine_to, unsure
    local function listen(sibling, scene)
        local other = sibling.path
        M.trace("%s: the file looks like episode %g from %.0f to %.0f s (%+.2f)", kind, sibling.number,
            scene.start, scene.stop, scene.fit)
        local section = kind == "op" and M.hurry and ends_match(path, other, kind, scene)
        if section then return section, "episodes" end
        -- One of the ends can be some seconds off.
        local from, to = scene.start, scene.stop
        if to - from < STANDARD[1] + 40 then
            from, to = min(from, to - STANDARD[1]), max(to, from + STANDARD[1])
        end
        from, to = from - AROUND, to + AROUND
        local function till(length, to) return length - to >= REST and to or nil end
        if not mine or from < mine_from or to > mine_to then
            local look, known_hit = look_for(songs, kind)
            mine = read_scene(path, kind, max(from, 0), till(scene.length, to), look, ASK_SONGS)
            if not mine then return nil end
            mine_from, mine_to = from, to
            if not is_episode(tracks[path]) then return false, "not an episode" end
            local hit = known_hit()
            if hit then return hit, "template" end
        end
        local duration = tracks[path].duration
        local sure
        local function compare(w)
            for _, found in ipairs(shared(mine, w, kind, duration)) do
                if in_place(found.section, kind, duration) then
                    if found.certain then sure = found end
                    return found
                end
            end
        end
        local there = max(from + scene.shift, 0)
        local theirs = read_scene(other, kind, there, till(scene.other_length, to + scene.shift), function(w)
            return compare(w) and sure
        end, ASK_EPISODES)
        local found = sure or theirs and compare(theirs)
        if sure then
            table.insert(songs, 1, make_song(kind, mine, sure.section, sure))
            return sure.section, "episodes"
        elseif found and kind == "ed" then
            if unsure and candidate_for(unsure, found.section) == unsure[1] then return unsure[1].section, "episodes" end
            unsure = unsure or { { section = found.section, votes = {} } }
        end
    end

    local listened, unlike, later = 0, 0, {}
    local function listen_later()
        table.sort(later, function(a, b) return a.scene.fit > b.scene.fit end)
        for _, one in ipairs(later) do
            if listened == LISTEN then break end
            listened = listened + 1
            local section, how = listen(one.sibling, one.scene)
            if section ~= nil then return section, how end
        end
        later = {}
    end
    for i, sibling in ipairs(siblings) do
        if i > HINTS or listened == LISTEN then break end
        local scene = index.same(path, sibling.path, rules.part == "tail", rules.windows[#rules.windows])
        -- Short episodes can have the ending inside the opening search
        -- window (or vice versa). Do not decode a scene in the wrong half.
        local duration = index.duration(path)
        if scene and duration and not in_place(scene, kind, duration) then scene = false end
        if scene and (i <= NEARLY or scene.fit > 0) then
            later[#later + 1] = { sibling = sibling, scene = scene }
        else
            if scene == false then unlike = unlike + 1 end
            M.trace("%s: the file does not look like episode %g", kind, sibling.number)
        end
        if i >= NEARLY or i == #siblings or scene and scene.fit > CLEARLY then
            local section, how = listen_later()
            if section ~= nil then return section, how end
        end
    end
    return nil, unlike == min(HINTS, #siblings)
end

-- The same pictures ------------------------------------------------------------

-- Loudness from `from` to `to`, or nil. Outside of the file it is silent.
local function listen(path, from, to)
    local duration = tracks[path].duration
    local w = window.new(from)
    if from < duration then w = hear(path, tracks[path], w.start, to, all, math.huge) end
    if not w then return nil end
    return function(time)
        if time < 0 or time > duration - 0.3 then return 0 end
        return w.loud[floor((time - w.start) / LOUD_STEP + 0.5) + 1] or 100
    end
end

-- The silence between two times that has another one `usual` seconds later: its first and last
-- moment. If there is none, adds where one of the two is silent to `half`, and whether that is
-- the later one. Only reads some seconds of this file.
local function silent_ends(path, from, to, usual, half)
    from, to = max(from, 0), max(to, 0)
    local at_stop = listen(path, from + usual - 0.2, to + usual + 0.2)
    if not at_stop then return nil end
    -- The quietest of some values, since the length can be off a little.
    local function quietest(time)
        local out = 100
        for k = -4, 4 do out = min(out, at_stop(time + usual + k * LOUD_STEP)) end
        return out
    end
    local count = floor((to - from) / LOUD_STEP)
    local low, high
    for i = 0, count do
        if quietest(from + i * LOUD_STEP) <= QUIET then low, high = low or i, i end
    end
    if low then
        -- Only what is a usual length before the silence matters.
        local at_start = listen(path, from + low * LOUD_STEP, from + high * LOUD_STEP + ITEM)
        if not at_start then return nil end
        for _, level in ipairs { { SILENT, SILENT }, { QUIET, SILENT }, { SILENT, QUIET }, { QUIET, QUIET } } do
            local first, found, best_first, best
            for i = low, high do
                local start = from + i * LOUD_STEP
                if (at_start(start) <= level[1] or start == 0) and quietest(start) <= level[2] then
                    if found and start - found > 1.5 then return nil end
                    -- The start of a song can have short pauses, so the longest silence counts.
                    if not found or start - found > PAUSE then first = start end
                    found = start
                    if not best or found - first >= best - best_first then best_first, best = first, found end
                end
            end
            if best then return best_first, best end
        end
    end
    local at_start = listen(path, from, to)
    if not at_start then return nil end
    local last
    for i = 0, count do
        local start = from + i * LOUD_STEP
        local at_end = at_stop(start + usual) <= SILENT
        if at_end or at_start(start) <= SILENT then
            if last and start - last < 0.5 and half[#half].at_end == at_end then
                half[#half].last = start
            else
                half[#half + 1] = { first = start, last = start, at_end = at_end }
            end
            last = start
        end
    end
end

-- The section that starts between `gap.first` and `gap.last`, where only one of its ends is
-- silent. Both episodes have to sound the same inside of both ends, and differ outside of the
-- other one, as the song can be a longer one.
local function one_silence(path, other, shift, gap)
    local usual = STANDARD[1]
    local function parts(path, shift)
        return read_parts(path, { max(gap.first + shift - EDGE - 1, 0), gap.last + shift + INSIDE },
            { gap.first + shift + usual - INSIDE, gap.last + shift + usual + EDGE + 1 })
    end
    local mine = parts(path, 0)
    local theirs = mine and parts(other, shift)
    if not theirs then return nil end
    local section = { start = gap.first, stop = gap.last + usual }
    local list, count = differences(section, mine, theirs, shift)
    local span, inside = floor(VOICE_SPAN / LOUD_STEP), floor((INSIDE - 1) / LOUD_STEP)
    local wide = floor((gap.last - gap.first) / LOUD_STEP)
    local function mean(from)
        local sum, known = 0, 0
        for i = from, from + span - 1 do
            if list[i] then sum, known = sum + list[i], known + 1 end
        end
        return known > span / 2 and sum / known or 0
    end
    for i = 0, inside - span, floor(span / 4) do
        if mean(1 + wide + i) >= VOICE or mean(count - wide - span + 1 - i) >= VOICE then return nil end
    end
    if mean(gap.at_end and 1 - span or count + 1) < VOICE then return nil end
    local function loudness(time) return max(window.loudness(mine, time), window.loudness(theirs, time + shift)) end
    local begins = change(list, 1, 1)
    begins = begins and section.start + (begins - 1) * LOUD_STEP
    local best, least
    for i = 0, wide do
        local start = gap.first + i * LOUD_STEP
        local cost = loudness(start) + loudness(start + usual) + (begins and 10 * abs(start - begins) or 0)
        for k = 1, 4 do
            if loudness(start + k * 0.5) <= QUIET then cost = cost + 3 end
        end
        if not best or cost < least then best, least = start, cost end
    end
    return { start = best, stop = best + usual }
end

-- Where the sound of another episode is the same around a scene that has the same pictures. It
-- has to be cut like an opening or ending, to go around all of the pictures, or to be as long
-- as an opening or ending and have most of them. Then whether it is the first of these.
local function same_sound(path, other, kind, scene)
    local usual = STANDARD[1]
    local from = min(scene.from, scene.last - usual) - AROUND
    local to = max(scene.to, scene.first + usual) + AROUND
    local function read(path, shift)
        local duration = index.duration(path)
        return read_scene(path, kind, max(from + shift, 0), to + shift < duration - REST and to + shift or nil,
            function() end, math.huge)
    end
    -- A long song can go on outside of that.
    for _ = 1, scene.count and 2 or 1 do
        local mine = read(path, 0)
        local theirs = mine and read(other, scene.shift)
        for _, found in ipairs(theirs and shared(mine, theirs, kind, tracks[path].duration) or {}) do
            local section = found.section
            local common = overlap(section, { start = scene.first, stop = scene.last })
            local around = section.start < scene.first + 1 and section.stop > scene.last - 1
                or length(section) > usual - 1 and common > (scene.last - scene.first) / 2
            local certain = found.certain and common > length(section) / 2
            -- All of 52 parts with the usual length were openings or endings.
            local whole = abs(length(section) - usual) < BESIDE and common > usual / 2
            if certain or whole or scene.count and around and not found.trimmed then return section, certain end
        end
        from, to = from - REST, to + REST
    end
end

-- The scene of an opening or ending that two files have by their index, and whether that is
-- certain. Nil if they do not show one.
local function same_pictures(path, other, kind)
    local at_end, windows, usual = KINDS[kind].part == "tail", KINDS[kind].windows, STANDARD[1]
    local scene = index.shared(path, other, at_end, windows[#windows])
    -- An ending can have too few cuts, while another episode has more of the same.
    local certain = scene ~= false
    if not scene then
        local alike = index.same(path, other, at_end, windows[#windows])
        scene = alike and alike.fit > (certain and 0 or CLEARLY)
            and { first = alike.box, last = alike.box + usual, shift = alike.shift, fit = alike.fit,
                from = min(alike.start, alike.stop - usual), to = max(alike.stop, alike.start + usual) }
    end
    if not scene or not in_place({ start = scene.first, stop = scene.last }, kind, index.duration(path)) then return nil end
    return scene, certain and (scene.count or scene.fit > CLEARLY)
end

-- The quickest way: the index of the files shows that another episode has the same pictures,
-- often with the exact cuts at both ends. Else the sound there tells where they are. Returns
-- the same as search(), or nil if that does not settle it, and then who has the same cuts.
local function search_pictures(path, kind, siblings)
    local duration = index.duration(path)
    if not duration then return nil end
    local usual = STANDARD[1]
    -- The section, and what settled it.
    local function place(other, scene)
        if scene.start then
            return { start = scene.start, stop = scene.start + usual, exact = true }, "the cuts"
        end
        local function try(from, to, narrow)
            if to - from > WIDEST then return nil end
            local half = {}
            local first, last = silent_ends(path, from, to, usual, half)
            if first then
                -- The silence belongs to what is before it, unless there is a cut in it.
                local start, cuts = last, 0
                if scene.count then
                    start, cuts = index.start_between(path, other, scene.shift, first - BESIDE, last + BESIDE, last)
                    -- Around a fade it can be silent for long. None of 77 sections had no cut at all.
                    if cuts == 0 then return nil end
                end
                return { start = start, stop = start + usual, exact = cuts > 1 }, "the pictures and silences"
            end
            -- Music or voices can go right up to a cut on one side. That needs all of the other
            -- silence, as it can be a long one.
            if narrow then return nil end
            table.sort(half, function(a, b) return abs(a.last - scene.first) < abs(b.last - scene.first) end)
            for i = 1, min(#half, LISTEN) do
                local section = one_silence(path, other, scene.shift, half[i])
                if section then return section, "the pictures and the sound" end
            end
        end
        local section, how
        if scene.short and silent_ends(path, scene.short - MARGIN, scene.short + MARGIN, STANDARD[2], {}) then
            return { start = scene.short, stop = scene.short + STANDARD[2] }, "the pictures and silences"
        end
        if scene.count then
            if scene.maybe then section, how = try(scene.maybe - MARGIN, scene.maybe + MARGIN, true) end
            if not section then section, how = try(scene.last - usual - MARGIN, scene.first + MARGIN) end
            -- A card with a cut can be there in both episodes as well.
            if not section then section, how = try(scene.last - usual - CARD, scene.first + CARD, true) end
        else
            section, how = try(scene.first - GUESS, scene.first + GUESS)
            if not section then
                local from, to = min(scene.first, scene.from), max(scene.first, scene.to - usual)
                section, how = try(from - GUESS, to + GUESS, true)
            end
        end
        if not section then section, how = same_sound(path, other, kind, scene), "the pictures and the sound" end
        return section, how
    end
    local function settle(sibling, scene)
        local other = sibling.path
        M.trace("%s: the same pictures as episode %g from %.2f to %.2f s%s", kind, sibling.number, scene.first, scene.last,
            scene.count and (", %d cuts"):format(scene.count) or (" (%+.2f)"):format(scene.fit))
        local track = tracks[path] or cache.track(key_of(path)) or {}
        track.duration = track.duration or duration
        tracks[path] = track
        if not is_episode(track) then return false, "not an episode" end
        local section, how = place(other, scene)
        if not section or not in_place(section, kind, duration) then return nil end
        section.start, section.stop = max(section.start, 0), min(section.stop, duration)
        local silent = subtitles.silent(path, other, section.start, section.stop, scene.shift, kind == "ed")
        if silent == false or silent == nil and kind == "ed" then
            M.trace("%s:   %.2f to %.2f s, but somebody may talk there", kind, section.start, section.stop)
            -- The sound tells that as well, if it has the same section.
            local heard, certain = same_sound(path, other, kind, scene)
            if not certain or abs(heard.start - section.start) > AGREED
                or abs(heard.stop - section.stop) > AGREED then
                return nil
            end
            return heard, "the pictures and the sound"
        end
        return section, how
    end
    local best, with
    for i = 1, min(NEARLY, #siblings) do
        local scene, certain = same_pictures(path, siblings[i].path, kind)
        if scene then
            if certain or not best or scene.fit > best.fit then best, with = scene, siblings[i] end
            if certain then break end
        end
    end
    if not best then return nil end
    local section, how = settle(with, best)
    if section == nil then return nil, best.count and with end
    if section and kind == "op" and length(section) > usual + BESIDE then
        local card = subtitles.card(path, with.path, section.stop, best.shift)
        if card then section.stop = card end
    end
    return section, how
end

-- Where the files show that an episode has the usual section, or nil: from, to.
local function usual_place(path, kind, siblings)
    if not index.duration(path) then return nil end
    local weak = {}
    for i = 1, min(NEARLY, #siblings) do
        if siblings[i].path ~= path then
            local scene, certain = same_pictures(path, siblings[i].path, kind)
            if certain then return scene.from, scene.to end
            for _, other in ipairs(scene and weak or {}) do
                if abs(other.first - scene.first) < 8 then return min(other.from, scene.from), max(other.to, scene.to) end
            end
            weak[#weak + 1] = scene
        end
    end
end

-- Compares another episode, and reads its first or last `want` seconds for that. As it only has
-- one opening or ending, the place of that is enough if the files show it. Returns what was read,
-- the same as shared(), and whether it was only that place.
local function compare(mine_path, mine, other, kind, siblings, want, duration)
    if index.duplicate(mine_path, other) then return nil, {}, {} end
    -- Each successful read calls enough on its final window, including
    -- cached and widened windows. Keep that comparison for the caller.
    local settled, probes, list, covered, open
    local function enough(w, _, checked)
        if checked == 0 then probes = {} end
        list, covered, open = shared(mine, w, kind, duration, probes)
        for _, found in ipairs(list) do
            if found.certain and in_place(found.section, kind, duration) then
                settled = { found }
                return true
            end
        end
    end
    local from, to = usual_place(other, kind, siblings)
    if from then
        to = to + AROUND < index.duration(other) - REST and to + AROUND or nil
        local theirs = read_scene(other, kind, max(from - AROUND, 0), to, enough, ASK_EPISODES)
        if settled then return theirs, settled, {} end
        if theirs and not open then return theirs, list, covered, true end
    end
    local theirs = read(other, kind, want, enough, ASK_EPISODES)
    if settled or not theirs then return theirs, settled or {}, {} end
    return theirs, list, covered
end

-- When the sound does not settle it --------------------------------------------

-- A section that only one other episode has and whose ends are not certain. It counts if this
-- episode has silences around it, if it has the usual length, or if the picture is the same
-- there as well. All of 26 such sections were endings, but some lacked a few seconds.
local function second_sign(candidate, kind, exact, look_alike)
    local section = candidate.section
    local whole = nearest(exact, { section.start, section.stop - STANDARD[1] })
    if whole and abs(whole.start - section.start) < CORRECT and abs(whole.stop - section.stop) < CORRECT then
        return whole, "silences around it"
    end
    if abs(length(section) - STANDARD[1]) < 1 then return section, "the usual length" end
    local scene = look_alike(candidate.votes[1].path)
    if scene and scene.fit > 0 and overlap(scene, section) > length(section) / 2 then
        return section, "the same picture"
    end
end

-- What else shows an opening or ending, if comparing the sound does not. `candidates` are
-- sections that another episode shares, and `covered` those with voices.
local function without_the_sound(path, kind, siblings, candidates, covered)
    local track, rules = tracks[path], KINDS[kind]
    local w = track[rules.part]
    local exact = between_silences(w, kind, track.duration, path)
    local function look_alike(other)
        return index.same(path, other, rules.part == "tail", rules.windows[#rules.windows])
    end
    for _, c in ipairs(candidates) do
        if #c.votes == 1 then
            local section, sign = second_sign(c, kind, exact, look_alike)
            if section then return section, "one episode and " .. sign end
        end
    end
    if #exact == 0 then return nil end

    local said = subtitles.open(path)
    local function has_one_of(list, section)
        for _, c in ipairs(list) do
            if overlap(c.section, section) > length(c.section) / 2 then return true end
        end
        return false
    end
    -- Some shows have the same pictures with another song in every episode. No scene of a
    -- story is that much alike: 3035 of them were openings and endings, and none was not.
    local best
    for i = 1, min(HINTS, #siblings) do
        local scene = look_alike(siblings[i].path)
        if scene and scene.fit > max(CLEARLY, best and best.fit or 0) then best = scene end
    end
    if best then
        local section = nearest(exact, { best.box, best.start, best.stop - STANDARD[1] })
        if section and not has_one_of(candidates, section) and not has_one_of(covered, section)
            and not (said and subtitles.talk(said, section.start, section.stop)) then
            return section, "the picture"
        end
    end
    -- Scenes with credits on top can be between two silences as well, but people talk there.
    -- If the sound says that it starts or stops somewhere else, that counts more.
    if #exact == 1 and said and not has_one_of(candidates, exact[1])
        and subtitles.talk(said, exact[1].start, exact[1].stop, true) == false then
        return exact[1], "silences"
    end
end

-- Whether the episode is over after an ending. Reads what follows if that is not known.
local function is_over(path, stop)
    local track = tracks[path]
    local over = nothing_follows(track.tail, stop, track.duration)
    if over == nil or over == false and not track.tail and track.duration - stop >= CARDS then
        if index.goes_on(path, stop, CARDS - 5) then return false end
        read_scene(path, "ed", max(stop - 1, 0), nil, function(w, duration)
            over = nothing_follows(w, stop, duration)
            return over ~= nil
        end, ASK_SONGS)
    end
    return over
end

-- Returns the section and what settled it. Updates the list of songs.
local function search(path, kind, siblings, songs)
    local track = tracks[path] or cache.track(key_of(path) or "")
    local saved = track and track[KINDS[kind].part]
    local section, how = search_pictures(path, kind, siblings)
    if section ~= nil then return section, how end
    if how then
        -- That one is the most likely to have the same song.
        local first = { how }
        for _, sibling in ipairs(siblings) do
            if sibling ~= how then first[#first + 1] = sibling end
        end
        siblings, how = first, nil
    end
    if not saved or kind == "op" and saved.start > 0 then section, how = search_scenes(path, kind, siblings, songs) end
    if section ~= nil then return section, how end
    local rules, unlike = KINDS[kind], how
    local candidates = {} -- sections that are not certain yet, with who shares them
    local heard = {} -- what was read of other episodes
    local usual = {} -- those of which only the usual song was read, or that have the same one
    -- With the same pictures as an episode that was heard, another one has the same song as well.
    local function same_song(other)
        for _, one in ipairs(usual) do
            if one ~= other and heard[one] and select(2, same_pictures(other, one, kind)) then return true end
        end
        return false
    end
    local covered = {} -- the same music with voices on it, in this or in another episode
    -- How far from the start or the end of the episode those reach.
    local function farthest()
        local far = 0
        for _, list in ipairs { candidates, covered } do
            for _, c in ipairs(list) do
                far = max(far, kind == "op" and c.section.stop or tracks[path].duration - c.section.start)
            end
        end
        return far
    end
    for stage, want in ipairs(rules.windows) do
        -- Parts of the song say where it is, and it can be a long one.
        if stage == #rules.windows and #candidates + #covered > 0 then want = min(farthest() + LONGEST - SHORTEST, want) end
        -- Known songs first, while the audio is being decoded.
        local look, known_hit = look_for(songs, kind)
        local mine, problem = read(path, kind, want, look, ASK_SONGS)
        if not mine then return nil, problem end
        local hit = known_hit()
        M.trace("%s: read %.0f to %.0f s, %s", kind, mine.start, window.stop(mine),
            hit and "known song found" or "none of " .. #songs .. " known songs")
        if hit then return hit, "template" end
        if not is_episode(tracks[path]) then return false, "not an episode" end
        local duration = tracks[path].duration

        -- When the show's usual song is known and not here, only a new one is left to
        -- find. Some neighbour has that not much later than usual, so the wide window of
        -- all of them is not worth reading. The same goes if no file looks alike: of 1650
        -- sections, 4 were outside of the normal window then.
        local known = #usual >= EPISODES[NORMAL]
        for _, song in ipairs(songs) do known = known or song.kind == kind end
        local last = stage == #rules.windows or want >= duration / 2
        local reach = min((known or unlike) and rules.windows[NORMAL] * 4 / 3 or want, duration / 2)
        -- The usual ending is as far from the end everywhere.
        if kind == "ed" then reach = min(reach, want) end
        -- Another song that only some episodes have comes with its pictures.
        local others = known and {} or siblings
        for i = 1, known and min(HINTS, #siblings) or 0 do
            if i <= EPISODES[NORMAL]
                or index.same(path, siblings[i].path, rules.part == "tail", rules.windows[#rules.windows]) ~= false then
                others[#others + 1] = siblings[i]
            end
        end
        local compared = min(EPISODES[stage], #others)
        -- More likely the usual song is just outside this window.
        if known and not last then compared = 0 end
        -- When the usual song is known, others with the same music do not tell more.
        for i = 1, last and not known and min(MOST_EPISODES, #others) or compared do
            -- A piece of a song stays one, however many have it.
            local open = #covered > 0
            for _, c in ipairs(candidates) do open = open or kind == "op" or not is_piece(c.section, duration) end
            if i > compared and not open then break end
            local other = others[i].path
            -- Only those are left to settle, so further episodes are read just that far.
            local extent = i > compared and min(farthest() + STANDARD[1] - SHORTEST + AROUND, reach, rules.windows[NORMAL]) or reach
            local theirs, list, some, only = nil, {}, {}, true
            if #candidates + #covered > 0 or not same_song(other) then
                theirs, list, some, only = compare(path, mine, other, kind, siblings, extent, duration)
                heard[other] = theirs
            end
            if only and not usual[other] then usual[other], usual[#usual + 1] = true, other end
            for _, section in ipairs(some) do covered[#covered + 1] = { path = other, section = section } end
            -- An opening can be played as the ending and the other way round.
            local opposite = theirs and tracks[other][rules.other]
            if #list == 0 and opposite then
                list = shared(mine, opposite, kind, duration)
                -- A short excerpt of the opening could be an insert song.
                if kind == "ed" and opposite.start > 0 then
                    for j = #list, 1, -1 do
                        if not list[j].certain then table.remove(list, j) end
                    end
                end
            end
            M.trace("%s: compared with episode %g, %d shared parts", kind, others[i].number, #list)
            for _, found in ipairs(list) do
                M.trace("%s:   %.2f to %.2f s, %s%s", kind, found.section.start, found.section.stop,
                    found.trimmed and "other sound next to it, " or "",
                    found.certain and "cut like an opening or ending" or "needs a second episode")
                local section, wanted = found.section, in_place(found.section, kind, duration)
                if wanted and found.certain then
                    -- A known longer match means this is a cut inside it.
                    for _, c in ipairs(candidates) do
                        if c.section.start - 2 < section.start and section.stop < c.section.stop + 2
                            and length(c.section) > length(section) + 5 then
                            wanted = false
                        end
                    end
                    if wanted then
                        table.insert(songs, 1, make_song(kind, mine, section, found))
                        return section, "episodes"
                    end
                    wanted = true
                elseif wanted then
                    for _, song in ipairs(songs) do wanted = wanted and not only_part_of(found, mine, song) end
                end
                if wanted then
                    local c = candidate_for(candidates, section)
                    local voted = false
                    for _, vote in ipairs(c.votes) do voted = voted or vote.path == other end
                    if not voted then c.votes[#c.votes + 1] = { path = other, shift = found.shift } end
                    if #c.votes >= 2 then
                        local whole = not found.trimmed and confirmed(c, kind)
                        if whole then table.insert(songs, 1, make_song(kind, mine, c.section, found)) end
                        if whole or kind == "ed" then return c.section, "episodes" end
                    end
                end
            end
            -- One episode shows where nobody talks, and a second one with voices still
            -- shows that this is the song of the show.
            for _, c in ipairs(kind == "ed" and candidates or {}) do
                for _, heard in ipairs(covered) do
                    if heard.path ~= c.votes[1].path and overlap(heard.section, c.section) > length(c.section) / 2 then
                        return c.section, "episodes"
                    end
                end
            end
        end
        if last then break end
        local song = compared >= 2 and learn(kind, siblings, songs, heard)
        hit = song and M.match_song(mine, song, kind, duration)
        if hit then return hit, "template" end
    end
    section, how = without_the_sound(path, kind, siblings, candidates, covered)
    if section then return section, how end
    return false, "no match"
end

-- The same for an episode without anything to compare it with.
local function search_alone(path, kind)
    if not subtitles.open(path) then return false, "nothing to compare with" end
    local w, problem = read(path, kind, KINDS[kind].windows[NORMAL], function(_, duration)
        return duration >= M.LONGEST_EPISODE
    end, ASK_SONGS)
    if not w then return nil, problem end
    if not is_episode(tracks[path]) then return false, "not an episode" end
    local section, how = without_the_sound(path, kind, {}, {}, {})
    return section or false, how or "nothing to compare with"
end

-- What a "nothing" depends on: the episodes and songs there are.
local function evidence_of(siblings, songs)
    -- Only the nearest HINTS files can be consulted. A remux or a
    -- replacement at the same path can supply a previously missing match.
    local parts = { cache.song_set(songs) }
    for i = 1, min(HINTS, #siblings) do
        local path = siblings[i].path
        parts[#parts + 1] = key_of(path) or path
    end
    return cache.hash(table.concat(parts, "|"))
end

-- Chooses the audio track for the calls below.
function M.setup(id, language)
    pick = { id = id, language = decode.language(language) }
end

-- Result from an earlier run, without reading any audio: a section, false for
-- nothing, or nil if not known.
function M.cached(path, kind)
    local episode, key = show.parse(path), key_of(path)
    if not episode or not key then return nil end
    -- Only negative results depend on the directory and the show's songs.
    return cache.outcome(key, kind, function()
        return evidence_of(show.siblings(path, episode), cache.songs(episode.show, pick.language, true))
    end)
end

-- Keeps the songs of an episode whose opening and ending were found without listening to them.
-- Later episodes can need them when this one has been deleted.
function M.keep(path)
    local episode, key = show.parse(path), key_of(path)
    if not episode or not key then return end
    local songs, known = cache.songs(episode.show, pick.language), {}
    for _, song in ipairs(songs) do known[song.kind] = true end
    for _, kind in ipairs { "op", "ed" } do
        local section = not known[kind] and M.cached(path, kind)
        -- What follows an ending up to the end of the file does not belong to the song.
        local stop = section and min(section.stop, section.start + STANDARD[1])
        local w = section and read_scene(path, kind, max(section.start - 1, 0), stop + 1, function() end, math.huge)
        if w then
            table.insert(songs, 1, make_song(kind, w, { start = section.start, stop = stop }, { first = 0, last = #w.items }))
            cache.save_songs(episode.show, pick.language, songs)
        end
    end
end

-- Returns a section or false, what settled it, and the seconds of audio decoded; or
-- nil and an error.
function M.find(path, kind)
    decoded = 0
    local episode, key = show.parse(path), key_of(path)
    if not episode then return false, "not an episode", 0 end
    if not key then return nil, "cannot read the file" end
    local siblings, songs = show.siblings(path, episode), cache.songs(episode.show, pick.language)
    local function evidence() return evidence_of(siblings, songs) end
    local section = cache.outcome(key, kind, evidence)
    M.trace("%s: show '%s' episode %g, %d other episodes, %d known songs%s", kind, episode.show, episode.number,
        #siblings, #songs, section ~= nil and ", result already cached" or "")
    if section ~= nil then return section, "cache", 0 end
    local first = songs[1]
    local how
    if #siblings > 0 or #songs > 0 then
        section, how = search(path, kind, siblings, songs)
    else
        section, how = search_alone(path, kind)
    end
    if section == nil then return nil, how end
    if section then
        local track = tracks[path]
        if not section.exact then
            section = index.snap(section, index.cuts(path) or frames.cuts(path, section, STANDARD), STANDARD)
        end
        if kind == "ed" and is_over(path, section.stop) then section.stop = track.duration end
        if kind == "ed" and is_piece(section, track.duration) then section, how = false, "only a piece of the song" end
    end
    -- Learning and promotion both put the affected song first.
    if songs[1] ~= first then cache.save_songs(episode.show, pick.language, songs) end
    cache.save_outcome(key, kind, not section and evidence(), section)
    M.trace("%s: %s (%s), %.0f s of audio decoded", kind,
        section and ("%.2f to %.2f s"):format(section.start, section.stop) or "nothing", how, decoded)
    return section, how, decoded
end

return M
