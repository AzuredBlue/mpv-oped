-- Finds the opening or the ending of one episode.
--
-- Order of work, cheapest first: the result cache, the known songs of the show,
-- then comparing with other episodes. Reading the files takes nearly all of the time,
-- so audio is read in steps and only until the answer is certain.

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
local function between_silences(w, kind, duration)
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
-- and a list of the parts that have something else on top in one of the two.
local function shared(a, b, kind, duration)
    local runs = match.runs(a.items, b.items, floor(SHORTEST / 2 / ITEM))
    for _, run in ipairs(runs) do
        if run.len * ITEM > LONGEST then return {} end -- the same episode twice
    end
    local out, covered = {}, {}
    for _, run in ipairs(runs) do
        run = extend(run, a.items, b.items)
        -- Cut off by the edge of what has been read, not by the episode.
        local function cut(w, first)
            return first < BLOCK and w.start > 0 or first + run.len + BLOCK > #w.items and not w.to_end
        end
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
    return out, covered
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
    local w = track.head
    if w and (enough(w, track.duration, 0) or window.stop(w) >= want - 1 or w.to_end) then return w end
    w = w or window.new(0)
    local from = window.resume(w)
    track.head = nil
    local problem
    track.head, problem = read_on(path, track, w, from, want - from, enough, every)
    return track.head, problem, true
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
        -- Widen backwards, by a whole number of values.
        local count = min(ceil((w.start + want - track.duration) / ITEM), floor(w.start / ITEM))
        local wide = window.new(w.start - count * ITEM)
        local ok, problem = read_on(path, track, wide, wide.start, count * ITEM + window.CONTEXT,
            function() return false end, math.huge)
        if not ok then return nil, problem end
        track.tail, added = window.join(wide, count, w), true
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
-- read already, and a first episode often goes without the usual opening.
local function learn(kind, siblings, songs)
    local first, second = tracks[siblings[1].path] or {}, tracks[siblings[2].path] or {}
    local a, b = first[KINDS[kind].part], second[KINDS[kind].part]
    if not a or not b then return end
    for _, found in ipairs(shared(a, b, kind, first.duration)) do
        if found.certain and in_place(found.section, kind, first.duration) then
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

-- Reads only from `from` to `to`, or to the end without it.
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
    local read = read_on(path, track, window.new(from), from, to and to - from, enough, every)
    -- The beginning and the end of a file can be read on from there.
    if read and not w and (part == "tail" or from == 0) then
        track[part] = read
        cache.save_track(key, track)
    end
    return read
end

-- Reads two parts, given as { from, to }. What is between them counts as silence, which
-- never decides whether two episodes match.
local function read_parts(path, first, second)
    local track = tracks[path] or {}
    local count = floor((second[1] - first[1]) / ITEM)
    local a = read_on(path, track, window.new(first[1]), first[1], first[2] - first[1], function() end, math.huge)
    if not a then return nil end
    local from = a.start + count * ITEM
    local b = read_on(path, track, window.new(from), from, second[2] - from, function() end, math.huge)
    if not b then return nil end
    tracks[path] = track
    for i = #a.items + 1, count do a.items[i] = match.SILENCE end
    for i = #a.loud + 1, count * LOUD_PER_ITEM do a.loud[i] = BETWEEN end
    return window.join(a, count, b)
end

-- Compares only the ends of a scene that is as long as an opening. They have to be the
-- same in both episodes, a standard length apart, with a cut on both sides.
local function ends_match(path, other, scene)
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
    for _, found in ipairs(shared(mine, theirs, "op", duration)) do
        if found.certain and in_place(found.section, "op", duration) then return found.section end
    end
end

-- Tries the places where the files themselves look the same. Returns the same as
-- search(), or nil if that does not settle it, and then whether no file looks alike.
local function search_scenes(path, kind, siblings, songs)
    local rules = KINDS[kind]
    local track = tracks[path] or cache.track(key_of(path) or "")
    if track and track[rules.part] then return nil end -- nothing to save
    local mine, mine_from, mine_to, unsure
    local function listen(sibling, scene)
        local other = sibling.path
        M.trace("%s: the file looks like episode %g from %.0f to %.0f s (%+.2f)", kind, sibling.number,
            scene.start, scene.stop, scene.fit)
        local section = kind == "op" and M.hurry and ends_match(path, other, scene)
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
    local exact = between_silences(w, kind, track.duration)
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
        and subtitles.talk(said, exact[1].start, exact[1].stop) == false then
        return exact[1], "silences"
    end
end

-- Returns the section and what settled it. Updates the list of songs.
local function search(path, kind, siblings, songs)
    local section, how = search_scenes(path, kind, siblings, songs)
    if section ~= nil then
        if section and kind == "ed" then
            -- What follows decides where it stops.
            read(path, kind, 0, function(w, duration)
                return nothing_follows(w, section.stop, duration) ~= nil
            end, ASK_SONGS)
        end
        return section, how
    end
    local rules, unlike = KINDS[kind], how
    local candidates = {} -- sections that are not certain yet, with who shares them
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
        local known = false
        for _, song in ipairs(songs) do known = known or song.kind == kind end
        local last = stage == #rules.windows or want >= duration / 2
        local reach = min((known or unlike) and rules.windows[NORMAL] * 4 / 3 or want, duration / 2)
        -- The usual ending is as far from the end everywhere.
        if kind == "ed" then reach = min(reach, want) end
        local compared = min(EPISODES[stage], #siblings)
        -- More likely the usual song is just outside this window.
        if known and not last then compared = 0 end
        -- When the usual song is known, others with the same music do not tell more.
        for i = 1, last and not known and min(MOST_EPISODES, #siblings) or compared do
            if i > compared and #candidates == 0 and #covered == 0 then break end
            local other = siblings[i].path
            -- Only those are left to settle, so further episodes are read just that far.
            local extent = i > compared and min(farthest() + STANDARD[1] - SHORTEST + AROUND, reach, rules.windows[NORMAL]) or reach
            -- Decoding stops early once this other episode settles it.
            local settled
            local theirs = read(other, kind, extent, function(w)
                for _, found in ipairs(shared(mine, w, kind, duration)) do
                    if found.certain and in_place(found.section, kind, duration) then
                        settled = { found }
                        return true
                    end
                end
            end, ASK_EPISODES)
            local list, some = settled or {}, {}
            if theirs and not settled then list, some = shared(mine, theirs, kind, duration) end
            for _, section in ipairs(some) do covered[#covered + 1] = { path = other, section = section } end
            -- An opening can be played as the ending and the other way round.
            local opposite = theirs and tracks[other][rules.other]
            if #list == 0 and opposite then list = shared(mine, opposite, kind, duration) end
            M.trace("%s: compared with episode %g, %d shared parts", kind, siblings[i].number, #list)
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
        local song = compared >= 2 and learn(kind, siblings, songs)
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

-- Whether the song of an opening is known.
local function has_opening(songs)
    for _, song in ipairs(songs) do
        if song.kind == "op" then return true end
    end
    return false
end

-- What a "nothing" depends on: the episodes and songs there are.
local function evidence_of(siblings, songs)
    local parts = { #songs }
    for _, other in ipairs(siblings) do parts[#parts + 1] = other.path end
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
    return cache.outcome(key, kind, evidence_of(show.siblings(path, episode), cache.songs(episode.show, pick.language)))
end

-- Keeps the song of an opening that was found in a hurry. Later episodes can need it when
-- this one has been deleted.
function M.keep(path)
    local episode = show.parse(path)
    if not episode or not M.cached(path, "op") then return end
    local siblings, songs = show.siblings(path, episode), cache.songs(episode.show, pick.language)
    if #siblings == 0 or has_opening(songs) then return end
    if search(path, "op", siblings, songs) then cache.save_songs(episode.show, pick.language, songs) end
end

-- Returns a section or false, what settled it, and the seconds of audio decoded; or
-- nil and an error.
function M.find(path, kind)
    decoded = 0
    local episode, key = show.parse(path), key_of(path)
    if not episode then return false, "not an episode", 0 end
    if not key then return nil, "cannot read the file" end
    local siblings, songs = show.siblings(path, episode), cache.songs(episode.show, pick.language)
    local evidence = evidence_of(siblings, songs)
    local section = cache.outcome(key, kind, evidence)
    M.trace("%s: show '%s' episode %g, %d other episodes, %d known songs%s", kind, episode.show, episode.number,
        #siblings, #songs, section ~= nil and ", result already cached" or "")
    if section ~= nil then return section, "cache", 0 end
    local how
    if #siblings > 0 or #songs > 0 then
        section, how = search(path, kind, siblings, songs)
    else
        section, how = search_alone(path, kind)
    end
    if section == nil then return nil, how end
    if section then
        local track = tracks[path]
        section = index.snap(section, index.cuts(path) or frames.cuts(path, section), STANDARD)
        if nothing_follows(track.tail, section.stop, track.duration) then section.stop = track.duration end
        if kind == "ed" and is_piece(section, track.duration) then section, how = false, "only a piece of the song" end
    end
    if #songs > 0 then cache.save_songs(episode.show, pick.language, songs) end
    cache.save_outcome(key, kind, evidence_of(siblings, songs), section)
    M.trace("%s: %s (%s), %.0f s of audio decoded", kind,
        section and ("%.2f to %.2f s"):format(section.start, section.stop) or "nothing", how, decoded)
    return section, how, decoded
end

return M
