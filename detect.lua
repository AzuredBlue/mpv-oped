-- Finds the opening or the ending of one episode.
--
-- Order of work, cheapest first: the result cache, the known songs of the show,
-- then comparing with other episodes. Audio is read in two steps, a normal window
-- and a wide one, and reading stops as soon as the answer is certain.

local cache = require "cache"
local decode = require "decode"
local match = require "match"
local show = require "show"
local window = require "window"
local ITEM, CENTER, LOUD_STEP = window.ITEM, window.CENTER, window.LOUD_STEP
local abs, ceil, floor, max, min = math.abs, math.ceil, math.floor, math.max, math.min

-- trace: gets what happens on the way, as for string.format. For debugging.
local M = { trace = function() end }

-- part: which part of a file it is in.
-- windows: seconds to read there, normal, then wide. Of 501 openings and 526
--   endings with known chapters, the normal window holds 95% and the wide one more
--   than 98%.
-- obscured: largest share of a section that may have other sound on top of the
--   music. Real endings stand alone. If there are voices or effects on one, it plays
--   over a scene, which must not be skipped. Openings do get some of that.
local KINDS = {
    op = { part = "head", other = "tail", windows = { 360, 720 }, obscured = 0.3 },
    ed = { part = "tail", other = "head", windows = { 240, 480 }, obscured = 0.07 },
}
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
-- Other episodes to compare with in the normal and in the wide window.
local EPISODES = { 2, 4 }
-- Mean bit errors up to which music is still recognisable under speech. Unrelated
-- audio stays above 13 over a few seconds.
local AUDIBLE = 12
-- Mean bit errors of music that nothing covers.
local CLEAN = 5
-- Values averaged for both (3 s).
local BLOCK = 24
-- Share of a known song that has to match clearly. The rest has to be audible.
local CLEAR = 0.6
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
function M.place(kind, run, duration, loudness)
    local STEP = 0.025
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
                    local start_ok = at_start <= QUIET or not strict and start < run.start + 1
                    local stop_ok = at_stop <= QUIET or not strict and stop > run.stop - 1.5
                    if start_ok and stop_ok and min(at_start, at_stop) <= QUIET then
                        local cost = at_start + at_stop + 3 * abs(start - (run.start - 0.5)) + abs(stop - run.stop)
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
    if not start and stop then
        -- A song that starts under the last scene has no gap in front of it. The
        -- section starts later then, a standard length before its end.
        local counted = stop - STANDARD[1]
        if counted >= run.start and counted < run.start + 10 then start = counted end
    end
    return { start = max(start or run.start - 0.5, 0), stop = stop or run.stop }, false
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

-- Audio that `a` shares with another episode, on `a`'s clock. A list of
-- { section =, shift = how far the other clock is ahead, first =, last = the values
--   that matched, certain = cut like a TV section, so one other episode is enough }
local function shared(a, b, kind, duration)
    local runs = match.runs(a.items, b.items, floor(SHORTEST / 2 / ITEM))
    for _, run in ipairs(runs) do
        if run.len * ITEM > LONGEST then return {} end -- the same episode twice
    end
    local out = {}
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
            end)
            if length(section) >= SHORTEST and length(section) < LONGEST
                and obscured(run, a.items, b.items) <= KINDS[kind].obscured then
                out[#out + 1] = { section = section, shift = shift, first = run.a, last = last, certain = certain }
            end
        end
    end
    return out
end

-- Known songs ----------------------------------------------------------------

-- Keeps the values that lie inside the section and matched another episode.
local function make_song(kind, w, section, found)
    local first = max(ceil((section.start - w.start) / ITEM), found.first)
    local last = max(min(floor((section.stop - w.start - 2 * CENTER) / ITEM), found.last), first)
    local items = {}
    for i = first + 1, last do items[#items + 1] = w.items[i] end
    return { kind = kind, lead = w.start + first * ITEM - section.start, length = length(section), items = items }
end

-- A song counts only as a whole. An ending that starts under a scene or an insert
-- song in the middle of one would match in part. `checked` values of the window have
-- been searched before.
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
    if grown.b > BLOCK or grown.b + grown.len + BLOCK < #song.items
        or obscured(grown, w.items, song.items) > KINDS[kind].obscured then
        return nil
    end
    local start = w.start + (run.a - run.b) * ITEM - song.lead
    local section = { start = max(start, 0), stop = min(start + song.length, duration) }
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

-- The first or last `want` seconds of a file, from the cache as far as possible.
local function read(path, kind, want, enough, every)
    local key = key_of(path)
    if not key then return nil, "cannot read the file" end
    local track = tracks[path] or cache.track(key) or {}
    tracks[path] = track
    if track.duration then want = min(want, track.duration / 2) end
    local reader = kind == "op" and read_head or read_tail
    local w, problem, added = reader(path, track, want, enough, every)
    if w and added then cache.save_track(key, track) end
    return w, problem
end

-- Search ---------------------------------------------------------------------

-- Whether the episodes sharing a section have nothing more than it in common there.
-- If they do, this episode only has part of an opening or ending, for example an
-- ending that starts under the last scene.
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
    local first, second = tracks[siblings[1].path], tracks[siblings[2].path]
    local a, b = first[KINDS[kind].part], second[KINDS[kind].part]
    if not a or not b then return end
    for _, found in ipairs(shared(a, b, kind, first.duration)) do
        if found.certain and in_place(found.section, kind, first.duration) then
            M.trace("%s: episodes %g and %g share a song", kind, siblings[1].number, siblings[2].number)
            table.insert(songs, 1, make_song(kind, a, found.section, found))
            return
        end
    end
end

-- Returns the section and what settled it. Updates the list of songs.
local function search(path, kind, siblings, songs)
    local rules = KINDS[kind]
    local candidates = {} -- sections that are not certain yet, with who shares them
    for stage, want in ipairs(rules.windows) do
        -- Known songs first, while the audio is being decoded.
        local hit, hit_song
        local mine, problem = read(path, kind, want, function(w, duration, checked)
            for i, song in ipairs(songs) do
                if hit then break end
                hit, hit_song = M.match_song(w, song, kind, duration, checked), i
            end
            -- What follows an ending decides where it stops, see nothing_follows.
            return hit and (kind == "op" or w.to_end)
        end, ASK_SONGS)
        if not mine then return nil, problem end
        M.trace("%s: read %.0f to %.0f s, %s", kind, mine.start, window.stop(mine),
            hit and "known song found" or "none of " .. #songs .. " known songs")
        if hit then
            table.insert(songs, 1, table.remove(songs, hit_song))
            return hit, "template"
        end
        local duration = tracks[path].duration
        if duration < M.SHORTEST_EPISODE or duration >= M.LONGEST_EPISODE then return false, "not an episode" end

        -- When the show's usual song is known and not here, only a new one is left to
        -- find. Some neighbour has that at a usual time, so the wide window of all of
        -- them is not worth reading.
        local known = false
        for _, song in ipairs(songs) do known = known or song.kind == kind end
        local reach = min(known and rules.windows[1] or want, duration / 2)
        local compared = min(EPISODES[stage], #siblings)
        -- More likely the usual song is just outside the normal window.
        if known and stage == 1 and want < duration / 2 then compared = 0 end
        for i = 1, compared do
            local other = siblings[i].path
            -- Decoding stops early once this other episode settles it.
            local settled
            local theirs = read(other, kind, reach, function(w)
                for _, found in ipairs(shared(mine, w, kind, duration)) do
                    if found.certain and in_place(found.section, kind, duration) then
                        settled = { found }
                        return true
                    end
                end
            end, ASK_EPISODES)
            local list = settled or theirs and shared(mine, theirs, kind, duration) or {}
            -- An opening can be played as the ending and the other way round.
            local opposite = theirs and tracks[other][rules.other]
            if #list == 0 and opposite then list = shared(mine, opposite, kind, duration) end
            M.trace("%s: compared with episode %g, %d shared parts", kind, siblings[i].number, #list)
            for _, found in ipairs(list) do
                M.trace("%s:   %.2f to %.2f s, %s", kind, found.section.start, found.section.stop,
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
                    if #c.votes >= 2 and confirmed(c, kind) then
                        table.insert(songs, 1, make_song(kind, mine, c.section, found))
                        return c.section, "episodes"
                    end
                end
            end
        end
        if want >= duration / 2 then break end
        if stage == 1 and compared == 2 then learn(kind, siblings, songs) end
    end
    return false, "no match"
end

-- What a "nothing" depends on: the episodes and songs there are.
local function evidence_of(siblings, songs)
    local parts = { #songs }
    for _, other in ipairs(siblings) do parts[#parts + 1] = other.path end
    return cache.hash(table.concat(parts, "|"))
end

-- Whether the episode is over after a section, see CARDS.
local function nothing_follows(w, time, duration)
    if duration - time < LEFTOVER then return true end
    if duration - time < CARDS or not w or not w.to_end then return false end
    local sound = 0
    for i = max(floor((time - w.start) / LOUD_STEP), 0) + 1, #w.loud do
        if w.loud[i] > QUIET then sound = sound + LOUD_STEP end
    end
    return sound <= JINGLE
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
    if #siblings == 0 and #songs == 0 then return false, "nothing to compare with", 0 end

    local how
    section, how = search(path, kind, siblings, songs)
    if section == nil then return nil, how end
    if section then
        local track = tracks[path]
        if nothing_follows(track.tail, section.stop, track.duration) then section.stop = track.duration end
    end
    if #songs > 0 then cache.save_songs(episode.show, pick.language, songs) end
    cache.save_outcome(key, kind, evidence_of(siblings, songs), section)
    M.trace("%s: %s (%s), %.0f s of audio decoded", kind,
        section and ("%.2f to %.2f s"):format(section.start, section.stop) or "nothing", how, decoded)
    return section, how, decoded
end

return M
