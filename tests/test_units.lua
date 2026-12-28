-- Tests of the parts that need no video. Run them in mpv, from the script's folder:
--
--     mpv --no-config --idle --script=tests/test_units.lua

local mp = require "mp"
local utils = require "mp.utils"
package.path = utils.join_path(mp.get_property("working-directory"), "?.lua") .. ";" .. package.path
local bit = bit or bit32 or require "bit"
local unpack = unpack or table.unpack

local cache, detect, fingerprint = require "cache", require "detect", require "fingerprint"
local index, match, show, window = require "index", require "match", require "show", require "window"
local frames, subtitles = require "frames", require "subtitles"

local temporary = os.tmpname()
os.remove(temporary)
cache.open(temporary)
cache.create()

local function equal(a, b, what)
    if a ~= b then error(("%s: %s instead of %s"):format(what or "value", tostring(a), tostring(b)), 2) end
end

local function near(a, b, tolerance)
    if math.abs(a - b) > tolerance then error(("%s instead of %s"):format(a, b), 2) end
end

local function same_items(a, b)
    equal(#a, #b, "count")
    for i = 1, #a do equal(a[i], b[i], "item " .. i) end
end

-- Values without any pattern, the same for the same seed.
local function noise(seed, count)
    local out, state = {}, seed
    for i = 1, count do
        local parts = {}
        for k = 1, 2 do
            state = (state * 48271) % 2147483647
            parts[k] = math.floor(state / 1024) % 65536
        end
        out[i] = bit.band(parts[1] * 65536 + parts[2], 0xffffffff)
    end
    return out
end

local function constant(value, count)
    local out = {}
    for i = 1, count do out[i] = value end
    return out
end

local function joined(...)
    local out = {}
    for _, list in ipairs({ ... }) do
        for _, v in ipairs(list) do out[#out + 1] = v end
    end
    return out
end

local function audio(seed, seconds)
    local out = {}
    for i, v in ipairs(noise(seed, seconds * fingerprint.RATE)) do
        out[i] = string.char(bit.band(v, 255), bit.band(v, 31))
    end
    return table.concat(out)
end

-- Loud everywhere except for 0.3 s around the given cuts.
local function cuts(...)
    local list = { ... }
    return function(time)
        for _, cut in ipairs(list) do
            if math.abs(cut - time) < 0.15 then return 5 end
        end
        return 60
    end
end

local tests = {}

function tests.finds_shared_audio_despite_bit_errors()
    local song, errors = noise(3, 700), {}
    for i, v in ipairs(song) do errors[i] = bit.bxor(v, 0x902) end -- 3 of 32 bits
    local found = match.runs(joined(noise(1, 500), song, noise(2, 1800)), joined(noise(4, 900), errors, noise(5, 1400)))
    equal(#found, 1, "runs")
    near(found[1].a, 500, 4)
    near(found[1].len, 700, 8)
    equal(found[1].b - found[1].a, 400, "shift")
end

function tests.incremental_probes_find_the_same_runs_as_a_fresh_search()
    local song = noise(9, 500)
    local a = joined(noise(1, 150), song, noise(2, 410), song)
    local b = joined(noise(3, 380), song, noise(4, 500), song)
    local prefix, probes = {}, {}
    for i, item in ipairs(b) do
        prefix[i] = item
        if i % 73 == 0 or i == #b then
            local fresh = match.runs(a, prefix, 200)
            local more = match.runs(a, prefix, 200, nil, probes)
            equal(#fresh, #more)
            for k, run in ipairs(fresh) do
                for field, value in pairs(run) do equal(more[k][field], value, field) end
            end
        end
    end
end

function tests.speech_over_the_music_does_not_split_a_run()
    local song = noise(3, 700)
    local covered = joined(song)
    for i, v in ipairs(noise(9, 30)) do covered[300 + i] = v end
    equal(#match.runs(joined(noise(1, 500), song), joined(noise(4, 900), covered)), 1, "runs")
end

function tests.unrelated_audio_and_silence_do_not_match()
    equal(#match.runs(noise(1, 4000), noise(2, 4000)), 0, "runs")
    equal(#match.runs(constant(match.SILENCE, 2000), constant(match.SILENCE, 2000)), 0, "runs")
end

function tests.fingerprints_stay_compatible_with_cached_values()
    -- Recorded with the original radix-2 FFT on deterministic noise.
    local w = window.new(0)
    window.writer(w):push(audio(17, 4))
    local expected = {
        -679643809, -679611041, -713165441, -713165441, -713042593, -704653857,
        -704653345, -679618561, -679610377, -679611401, -679611945,
    }
    -- bit32 returns unsigned values, LuaJIT returns signed ones.
    for i, v in ipairs(expected) do expected[i] = bit.band(v, 0xffffffff) end
    same_items(w.items, expected)
end

function tests.reading_on_equals_reading_at_once()
    local sound = audio(1, 40)
    local whole, parts = window.new(0), window.new(0)
    window.writer(whole):push(sound)
    window.writer(parts):push(sound:sub(1, 17 * 2 * fingerprint.RATE))
    window.writer(parts):push(sound:sub(math.floor(window.resume(parts) * fingerprint.RATE + 0.5) * 2 + 1))
    same_items(parts.items, whole.items)
    same_items(parts.loud, whole.loud)
end

function tests.widening_backwards_equals_reading_at_once()
    local sound = audio(2, 40)
    local whole = window.new(0)
    window.writer(whole):push(sound)
    local count = 100
    local late, wide = window.new(count * window.ITEM), window.new(0)
    window.writer(late):push(sound:sub(count * fingerprint.HOP * 2 + 1))
    window.writer(wide):push(sound:sub(1, math.floor((count * window.ITEM + window.CONTEXT) * fingerprint.RATE) * 2))
    window.join(wide, count, late)
    same_items(wide.items, whole.items)
end

function tests.a_standard_length_between_two_cuts_is_certain()
    local s, certain = detect.place("op", { start = 100.7, stop = 189.6 }, 1420, cuts(100, 190))
    equal(certain, true)
    near(s.start, 100, 0.3)
    near(s.stop, 190, 0.3)
end

function tests.a_jingle_after_the_section_is_left_out()
    local s, certain = detect.place("op", { start = 100.7, stop = 199.5 }, 1420, cuts(100, 190, 200))
    equal(certain, true)
    near(s.stop, 190, 0.3)
end

function tests.a_prologue_before_every_opening_is_left_out()
    local run = { start = 56.6, stop = 180 }
    local s, certain = detect.place("op", run, 1420, cuts(56, 90, 180))
    equal(certain, true)
    near(s.start, 90, 0.3)
    near(s.stop, 180, 0.3)
    -- The first part of an ending is the ending itself.
    near(detect.place("ed", run, 1420, cuts(56, 90, 180)).start, 56, 0.3)
end

function tests.a_song_that_starts_under_the_scene_is_counted_back_from_its_end()
    near(detect.place("ed", { start = 1310.3, stop = 1405.6 }, 1500, cuts(1405.6)).start, 1315.6, 0.3)
end

function tests.a_logo_after_the_ending_is_not_part_of_it()
    -- The song starts under the last scene, and the logo has a gap behind it as well.
    local run = { start = 1343.4, stop = 1442.1 }
    local s = detect.place("ed", run, 1548, cuts(1435.5, 1441.2), function() return 1342.7, nil end)
    near(s.start, 1345.5, 0.3)
    near(s.stop, 1435.5, 0.3)
end

function tests.a_start_without_a_gap_is_where_the_episodes_become_the_same()
    local s = detect.place("op", { start = 97.2, stop = 193 }, 1420, cuts(193), function() return 100.1, nil end)
    near(s.start, 100.1, 0.01)
    near(s.stop, 190.1, 0.01)
end

function tests.silence_before_a_cut_is_not_part_of_the_section()
    local function loudness(time) return (time > 98 and time < 100.1 or time > 188 and time < 190.1) and 0 or 60 end
    near(detect.place("ed", { start = 99, stop = 189 }, 1420, loudness).start, 100, 0.5)
end

function tests.shared_audio_without_cuts_is_not_certain()
    local s, certain = detect.place("op", { start = 300, stop = 370 }, 1420, cuts())
    equal(certain, false)
    near(s.start, 300, 1)
    near(s.stop, 370, 1)
end

-- Loudness values for `count` fingerprint values that sound like music.
local function levels(seed, count)
    local out = noise(seed, count * window.LOUD_PER_ITEM)
    for i, v in ipairs(out) do out[i] = 55 + bit.band(v, 7) end
    return out
end

local SONG, STORY = 720, 400 -- values
local function known(kind)
    return { kind = kind, lead = 0.5, length = 90, items = noise(6, SONG), loud = levels(6, SONG) }
end

-- An episode with that song, except for its first `missing` values. `voices` is a list
-- of { first value, count } in the song at which someone speaks.
local function episode(missing, voices)
    local items, loud = noise(6, SONG), levels(6, SONG)
    local other, scene = noise(8, SONG), levels(8, SONG)
    for i = 1, missing do items[i] = other[i] end
    for i = 1, missing * window.LOUD_PER_ITEM do loud[i] = scene[i] - 20 end
    for _, voice in ipairs(voices or {}) do
        for i = voice[1] * window.LOUD_PER_ITEM, (voice[1] + voice[2]) * window.LOUD_PER_ITEM do loud[i] = 75 end
    end
    return {
        start = 1000, to_end = true,
        items = joined(noise(10, STORY), items, noise(11, STORY)),
        loud = joined(levels(10, STORY), loud, levels(11, STORY)),
    }
end
local AT = 1000 + STORY * window.ITEM - 0.5

function tests.a_known_song_is_placed_by_its_length()
    local found = detect.match_song(episode(0), known("ed"), "ed", 1190)
    near(found.start, AT, 0.01)
    near(found.stop - found.start, 90, 0.01)
end

function tests.an_ending_starts_when_the_last_scene_is_over()
    local found = detect.match_song(episode(120), known("ed"), "ed", 1190)
    near(found.start, AT + 0.5 + 120 * window.ITEM, 1)
    near(found.stop, AT + 90, 0.01)
end

function tests.an_opening_counts_only_as_a_whole()
    local early = episode(120)
    early.start = 0
    equal(detect.match_song(early, known("op"), "op", 1400), nil)
end

function tests.an_ending_with_voices_in_the_middle_is_not_skipped()
    equal(detect.match_song(episode(0, { { 100, 30 }, { 400, 30 } }), known("ed"), "ed", 1190), nil)
end

function tests.an_epilogue_without_voices_is_not_part_of_the_ending()
    local w, quiet = episode(0), 150 -- values for which the song is turned down
    for i = (STORY + SONG - quiet) * window.LOUD_PER_ITEM, (STORY + SONG) * window.LOUD_PER_ITEM do
        w.loud[i] = w.loud[i] - 2
    end
    local found = detect.match_song(w, known("ed"), "ed", 1190)
    near(found.start, AT, 0.01)
    near(found.stop, AT + 0.5 + (SONG - quiet) * window.ITEM, 0.5)
end

-- Stores episodes with 74 s of the song, which is no usual length, and returns the first.
-- The last argument has the voices of each episode, or false if it has no song.
local function season(name, songs)
    local first
    for n, voices in ipairs(songs) do
        local with = episode(120, voices or nil)
        local scene, sound = noise(40 + n, #with.items), levels(40 + n, #with.items)
        for i = 1, #with.loud do
            local item = math.ceil(i / window.LOUD_PER_ITEM)
            if not voices or item <= STORY + 120 or item > STORY + SONG then
                with.items[item], with.loud[i] = scene[item], sound[i] - 10 * n
            end
        end
        local w = {
            start = 500, to_end = true,
            items = joined(noise(20 + n, 2500), with.items),
            -- A value stands for the sound a second after its place.
            loud = joined(levels(20 + n, 2500), levels(60 + n, 9), with.loud),
        }
        local path = cache.path(("%s - %02d.mkv"):format(name, n))
        local file = io.open(path, "w")
        file:write(n)
        file:close()
        cache.save_track(cache.key(path, "ja"), { duration = window.stop(w), tail = w })
        first = first or path
    end
    return first
end

function tests.a_song_is_known_after_its_episode_is_gone()
    detect.setup(nil, "ja")
    local first, second = season("Kept", { {}, {} }), cache.path("Kept - 02.mkv")
    local start = window.time({ start = 500 }, 2500 + STORY + 120)
    local stop = start + (SONG - 120) * window.ITEM
    -- It was found without listening to it, and silent credits follow.
    cache.save_outcome(cache.key(first, "ja"), "ed", "", { start = start, stop = stop })
    detect.keep(first)
    local songs = cache.songs(show.parse(first).show, "ja")
    equal(#songs, 1)
    equal(songs[1].kind, "ed")
    near(songs[1].length, stop - start, 0.01)
    os.remove(first)
    local found = detect.find(second, "ed")
    near(found.start, start, 0.2)
    near(found.stop, stop, 0.2)
end

function tests.an_episode_with_voices_on_the_song_confirms_it()
    detect.setup(nil, "ja")
    local start = window.time({ start = 500 }, 2500 + STORY + 120)
    local found = detect.find(season("Confirmed", { {}, {}, { { 200, 300 } } }), "ed")
    near(found.start, start, 0.2)
    near(found.stop, start + (SONG - 120) * window.ITEM, 0.2)
    -- Not without a third episode, and never if the voices are in this one.
    equal(detect.find(season("Alone", { {}, {}, false }), "ed"), false)
    equal(detect.find(season("Covered", { { { 200, 300 } }, {}, {} }), "ed"), false)
end

-- Stores two episodes with 90 s of music and returns the first. In front of it they have
-- `alike` values that are only a bit like each other, and there is a gap at its end.
-- `change(n, w, first)` can change an episode, whose music starts after `first` values.
local LONG = 727
local function two_episodes(name, alike, change)
    local first
    for n = 1, 2 do
        local before = noise(70, alike)
        for i, v in ipairs(before) do before[i] = n == 1 and v or bit.bxor(v, 0x55555) end -- 10 of 32 bits
        local start = 2500 + STORY
        local w = {
            start = 500, to_end = true,
            items = joined(noise(80 + n, start - alike), before, noise(6, LONG), noise(90 + n, STORY)),
            loud = joined(levels(80 + n, start), levels(60 + n, 9), levels(6, LONG), levels(90 + n, STORY)),
        }
        for i = 1, start * window.LOUD_PER_ITEM do w.loud[i] = w.loud[i] - 10 * n end
        for i = -10, 10 do w.loud[(start + LONG) * window.LOUD_PER_ITEM + 9 + i] = 5 end
        if change then change(n, w, start) end
        local path = cache.path(("%s - %02d.mkv"):format(name, n))
        local file = io.open(path, "w")
        file:write(n)
        file:close()
        cache.save_track(cache.key(path, "ja"), { duration = window.stop(w), tail = w })
        first = first or path
    end
    return first, 500 + ((2500 + STORY) * window.LOUD_PER_ITEM + 9) * window.LOUD_STEP
end

function tests.an_ending_is_counted_back_from_its_end_if_the_story_seems_to_belong_to_it()
    detect.setup(nil, "ja")
    local path, start = two_episodes("Early", 72)
    local found = detect.find(path, "ed")
    near(found.start, start, 0.5)
    near(found.stop, start + 90, 0.5)
end

function tests.voices_in_the_other_episode_do_not_cut_an_ending_between_two_silences()
    detect.setup(nil, "ja")
    local PER = window.LOUD_PER_ITEM
    local path, start = two_episodes("Between", 0, function(n, w, first)
        for i = -10, 10 do w.loud[first * PER + 9 + i] = n == 1 and 5 or 60 end
        -- Someone talks at the end of the second one, up to the next scene.
        for i = (first + LONG - 30) * PER, (first + LONG + 5) * PER do
            if n == 2 then w.loud[i] = 75 end
        end
    end)
    local found = detect.find(path, "ed")
    near(found.start, start, 0.5)
    near(found.stop, start + 90, 0.5)
end

function tests.the_opening_after_a_cold_open_can_be_the_premiere_ending()
    detect.setup(nil, "ja")
    local path, start = two_episodes("Premiere", 0)
    local key = cache.key(cache.path("Premiere - 02.mkv"), "ja")
    local track = cache.track(key)
    track.head = track.tail
    track.head.start, track.head.to_end = 10, false
    track.tail = { start = 500, items = noise(140, #track.head.items), loud = track.head.loud, to_end = true }
    cache.save_track(key, track)
    local found = detect.find(path, "ed")
    near(found.start, start, 0.5)
    near(found.stop, start + 90, 0.5)
end

function tests.the_same_episode_twice_has_no_section()
    detect.setup(nil, "ja")
    -- All of the sound is the same, not only the song.
    local path = two_episodes("Twice", 0, function(_, w)
        w.items = noise(500, #w.items)
    end)
    equal(detect.find(path, "ed"), false)
end

function tests.one_uncertain_match_of_an_unusual_length_is_not_enough()
    detect.setup(nil, "ja")
    -- The other episode has another song after 70 s, and no gap says where this one ends.
    local path = two_episodes("Unusual", 0, function(n, w, first)
        local other = noise(100 + n, LONG)
        for i = LONG - 160, LONG do w.items[first + i] = other[i] end
        for i = -10, 10 do w.loud[(first + LONG) * window.LOUD_PER_ITEM + 9 + i] = 60 end
    end)
    equal(detect.find(path, "ed"), false)
end

local function number(value, count)
    local out = ""
    for _ = 1, count do out, value = string.char(value % 256) .. out, math.floor(value / 256) end
    return out
end

local function element(id, content) return id .. "\1" .. number(#content, 7) .. content end

-- A Matroska file without content whose index has a keyframe every second. `sizes` are the
-- bytes between them. `moved` has other times for some of them. `lines` are subtitles:
-- { start, length, style, text }, and `codec` is what they are stored as. `pictures` are the
-- times of the frames in the file, with true for whole pictures. `duration` is a whole number.
local function matroska(name, sizes, moved, lines, codec, pictures, duration)
    local cues, position = {}, 0
    -- One cluster with all the lines, at the very start.
    local cluster = ""
    for _, line in ipairs(lines or {}) do
        cues[#cues + 1] = element("\187", element("\179", number(line[1] * 1000, 4)) .. element("\183",
            element("\247", "\2") .. element("\241", number(0, 6)) .. element("\240", number(#cluster, 4))
            .. element("\178", number(line[2] * 1000, 4))))
        cluster = cluster .. element("\160", element("\161", "\130\0\0\0" .. ("0,0,%s,,0,0,0,,%s"):format(line[3], line[4])))
    end
    cluster = element("\31\67\182\117", cluster)
    local order = {}
    for time in pairs(pictures or {}) do order[#order + 1] = time end
    table.sort(order)
    for _, time in ipairs(order) do
        -- H.264, after a delimiter.
        cluster = cluster .. element("\31\67\182\117", element("\231", number(time * 1000 - 500, 4)) .. element("\160",
            element("\161", "\129" .. number(500, 2) .. "\0" .. "\0\0\0\2\9\16" .. "\0\0\0\4\65"
                .. (pictures[time] and "\136" or "\154") .. "\1\2")))
    end
    for second = 0, #sizes do
        cues[#cues + 1] = element("\187", element("\179", number((moved and moved[second] or second) * 1000, 4))
            .. element("\183", element("\247", "\1") .. element("\241", number(position, 6))))
        position = position + (sizes[second + 1] or 0)
    end
    local tracks = element("\22\84\174\107", element("\174", element("\215", "\1") .. element("\131", "\1")
        .. element("\134", "V_MPEG4/ISO/AVC"))
        .. element("\174", element("\215", "\2") .. element("\131", "\17") .. element("\134", codec or "S_TEXT/ASS")))
    if duration then
        -- In milliseconds, as a number of 4 bytes with a fraction.
        local power = math.floor(math.log(duration * 1000) / math.log(2))
        local bits = (power + 127 + duration * 1000 / 2 ^ power - 1) * 2 ^ 23
        tracks = element("\21\73\169\102", element("\68\137", number(math.floor(bits), 4))) .. tracks
    end
    local function seek_head(place)
        return element("\17\77\155\116", element("\77\187",
            element("\83\171", "\28\83\187\107") .. element("\83\172", number(place, 4))))
    end
    local path = cache.path(name)
    local file = io.open(path, "wb")
    file:write(element("\26\69\223\163", ""), "\24\83\128\103\1\255\255\255\255\255\255\255",
        cluster, seek_head(#cluster + #seek_head(0) + #tracks), tracks, element("\28\83\187\107", table.concat(cues)))
    file:close()
    return path
end

function tests.the_same_scene_shows_in_the_index()
    local function sizes(seed, count)
        local out = noise(seed, count)
        for i, v in ipairs(out) do out[i] = 200000 + v % 2000000 end
        return out
    end
    local scene = sizes(6, 90)
    local first = matroska("a.mkv", joined(sizes(1, 40), scene, sizes(2, 900)))
    local second = matroska("b.mkv", joined(sizes(3, 100), scene, sizes(4, 900)))
    local found = index.same(first, second, false, 720)
    near(found.start, 40, 2)
    near(found.stop, 130, 2)
    equal(found.shift, 60)
    equal(found.fit > 0, true)
    -- Only the first 78 seconds of the scene are searched, but it goes on.
    found = index.same(second, first, false, 178)
    near(found.box, 100, 2)
    near(found.stop, 190, 2)
    equal(index.same(first, matroska("c.mkv", sizes(5, 1000)), false, 720), false)
    equal(index.same(first, cache.path("missing.mkv"), false, 720), nil)

    -- With a keyframe every two seconds, which are others of the scene in the second file.
    local function regular(name, list)
        local pairs_of, times = {}, {}
        for i = 1, #list / 2 do
            pairs_of[i], times[i] = list[2 * i - 1] + list[2 * i], 2 * i
        end
        return matroska(name, pairs_of, times)
    end
    scene = {}
    for i, v in ipairs(sizes(7, 30)) do -- shots of three seconds
        for k = 1, 3 do scene[3 * i - 3 + k] = v end
    end
    first = regular("d.mkv", joined(sizes(1, 40), scene, sizes(2, 900)))
    second = regular("e.mkv", joined(sizes(3, 101), scene, sizes(4, 899)))
    found = index.same(first, second, false, 720)
    near(found.shift, 61, 1)
    near(found.box, 40, 8)
end

function tests.the_index_has_cuts_or_does_not()
    local moved = {}
    for second = 10, 290, 14 do moved[second] = second + 0.3 end
    local cuts = index.cuts(matroska("cuts.mkv", constant(100000, 300), moved))
    equal(#cuts > 20, true)
    near(cuts[2], 10.3, 0.001)
    equal(index.cuts(matroska("regular.mkv", constant(100000, 300))), nil)
end

-- A file with cuts at some times, and others before and after them.
local function with_cuts(name, times)
    local moved, count, time, i = {}, 0, 0, 0
    local others = noise(#name, 1000)
    while time < 1000 do
        i, time = i + 1, time + 2 + others[i + 1] % 9000 / 1000
        if times[1] and time > times[1] - 4 then
            for _, cut in ipairs(times) do moved[count], count, time = cut, count + 1, cut end
            times = {}
        else
            moved[count], count = time, count + 1
        end
    end
    return matroska(name, constant(100000, count - 1), moved)
end

function tests.the_same_cuts_show_where_a_section_is()
    local scene = { 0, 5.1, 11.3, 19.8, 27.2, 33.9, 45.5, 52.7, 60.4, 71.6, 83.2, 90 }
    local function at(start, first, last)
        local out = {}
        for i = first or 1, last or #scene do out[#out + 1] = start + scene[i] end
        return out
    end
    local first, second = with_cuts("a1.mkv", at(200.5)), with_cuts("b21.mkv", at(140.3))
    local found = index.shared(first, second, false, 720)
    near(found.start, 200.5, 0.001)
    near(found.shift, -60.2, 0.001)
    equal(found.count, 12)
    -- Without the last cut in one of them, the other one still has it.
    found = index.shared(first, with_cuts("c321.mkv", at(140.3, 1, 11)), false, 720)
    equal(found.start, nil)
    near(found.maybe, 200.5, 0.001)
    -- Not many cuts, and too far from the start.
    equal(index.shared(first, with_cuts("d4321.mkv", at(140.3, 1, 7)), false, 720), false)
    equal(index.shared(first, second, false, 180), false)
    equal(index.shared(first, matroska("regular.mkv", constant(100000, 300)), false, 720), nil)

    -- Of the times in a silence, the one with cuts counts.
    local start, count = index.start_between(first, second, -60.2, 199, 202, 201.5)
    near(start, 200.5, 0.001)
    equal(count, 4)
    start, count = index.start_between(first, second, -60.2, 201, 202, 201.5)
    equal(start, 201.5)
    equal(count, 0)
end

function tests.a_copy_cannot_confirm_its_own_cuts()
    local times = { 0, 5.1, 11.3, 19.8, 27.2, 33.9, 45.5, 52.7, 60.4, 71.6, 83.2, 90 }
    local a = with_cuts("Copy - 01.mkv", times)
    local b = with_cuts("Copy - 02.mkv", times)
    equal(index.duplicate(a, b), true)
    equal(index.shared(a, b, false, 720), false)
    equal(index.same(a, b, false, 720), false)
end

function tests.a_bad_cue_time_cannot_size_an_index()
    local path = matroska("huge.mkv", constant(100000, 30), { [30] = 4000000 })
    equal(index.cuts(path), nil)
end

function tests.whole_pictures_show_cuts_without_decoding()
    local pictures = {}
    for i = 0, 200 do pictures[9 + i / 25] = false end
    for i = 0, 200 do pictures[99 + i / 25] = false end
    -- A cut, the picture that comes a second after it, and a cut 90 seconds later.
    pictures[12.2], pictures[13.201], pictures[102.2] = true, true, true
    local function cuts_of(name, start, stop)
        local path = matroska(name, constant(0, 300), nil, nil, nil, pictures)
        local out = {}
        for _, time in ipairs(frames.cuts(path, { start = start, stop = stop }, { 90, 60.05 })) do
            out[#out + 1] = ("%.1f"):format(time)
        end
        return table.concat(out, " ")
    end
    equal(cuts_of("whole.mkv", 12.5, 102.5), "12.2 102.2")
    -- The keyframes in the index are there for no cut, and two cuts are not clear.
    pictures[13] = true
    equal(cuts_of("whole.mkv", 12.5, 102.5), "12.2 102.2")
    pictures[12.4], pictures[102.4] = true, true
    equal(cuts_of("whole.mkv", 12.5, 102.5), "")
    pictures[12.4], pictures[102.4] = nil, nil
    -- An ending that fades out.
    pictures[102.2] = nil
    equal(cuts_of("whole.mkv", 12.5, 102.5), "12.2")
    equal(cuts_of("whole.mkv", 12.8, 102.8), "")
end

function tests.one_end_is_decoded_if_the_other_one_has_a_single_cut()
    local decoded
    local function cuts_of(whole, first, last)
        local pictures = {}
        for i = 0, 200 do pictures[9 + i / 25], pictures[99 + i / 25] = false, false end
        for _, time in ipairs(whole) do pictures[time] = true end
        decoded = {}
        local command = mp.commandv
        local set, start, report = mp.set_property, nil, nil
        -- Reports a cut where the test has one, instead of playing the file.
        mp.set_property = function(name, value)
            if name == "start" then start = tonumber(value) end
            if name == "vf" and value ~= "" then report = value:match("file=(.*)%]$"):gsub("\\", "") end
        end
        mp.commandv = function()
            decoded[#decoded + 1] = start < 50 and "start" or "stop"
            local file = io.open(report, "w")
            for i = 0, 59 do
                local time = math.floor(start * 25 + 0.5) / 25 + i / 25
                local cut = math.abs(time - (start < 50 and first or last)) < 0.01
                file:write(("frame pts_time:%.3f\nlavfi.scd.mafd=%d\n"):format(time, cut and 30 or 0))
            end
            file:close()
        end
        local wait = mp.wait_event
        mp.wait_event = function() return { event = "end-file" } end
        local path = matroska("one.mkv", constant(0, 300), nil, nil, nil, pictures)
        local ok, found = pcall(frames.cuts, path, { start = 12.5, stop = 102.5 }, { 90, 60.05 })
        mp.set_property, mp.commandv, mp.wait_event = set, command, wait
        if not ok then error(found) end
        for i, time in ipairs(found) do found[i] = ("%.1f"):format(time) end
        return table.concat(found, " ") .. " " .. table.concat(decoded, " ")
    end
    equal(cuts_of({ 102.2 }, 12.2, 102.2), "12.2 102.2 start")
    equal(cuts_of({ 11.8, 102.2 }, 12.2, 102.2), "12.2 102.2 start")
    -- Too far for a guess without decoding, and only the start tells.
    equal(cuts_of({ 12.12 }, 12.12, 102.12), "12.1 102.1 stop")
    -- No counterpart, so both ends count.
    equal(cuts_of({ 102.2 }, 12.6, 102.2), "12.6 102.2 start stop")
    equal(cuts_of({}, 12.2, 102.2), "12.2 102.2 start stop")
end

function tests.sections_end_on_cuts()
    local function snapped(start, stop, ...)
        local cuts = select("#", ...) > 0 and { ... } or { 40.3, 130.2, 200.4, 250.1, 250.7 }
        local s = index.snap({ start = start, stop = stop }, cuts, { 90, 60.05 })
        return ("%.1f %.1f"):format(s.start, s.stop)
    end
    equal(snapped(39.5, 129.4), "40.3 130.2") -- both cuts, at the right distance
    equal(snapped(40, 160.1), "40.3 160.1") -- the others are no cuts
    equal(snapped(38.9, 200.2), "38.9 200.4")
    equal(snapped(250.5, 280), "250.1 280.0") -- the first one at the start
    -- The nearest of two pairs, even if the audio is a bit short.
    equal(snapped(1325.1, 1415.0, 1325, 1326.1, 1415, 1416), "1325.0 1415.0")
    -- One cut is enough for a standard length, and the file can begin with an opening.
    equal(snapped(20.4, 110.3, 110.0), "20.0 110.0")
    equal(snapped(0.6, 90.5, 0.6, 90), "0.0 90.0")
end

-- Lines of dialogue all the time except from `from` to `to`, where someone sings.
local function dialogue(from, to)
    local lines = {}
    for time = 0, 996, 4 do
        local sung = time >= from and time < to
        lines[#lines + 1] = { time, 3, sung and "ED - Romaji" or "Default", sung and "La la" or "Hello" }
    end
    return lines
end

function tests.subtitles_tell_whether_people_talk()
    local sizes = constant(100000, 1000)
    local said = subtitles.open(matroska("said.mkv", sizes, nil, dialogue(200, 300)))
    equal(subtitles.talk(said, 205, 295), false)
    equal(subtitles.talk(said, 100, 190), true)
    -- Without styles, lyrics look like dialogue.
    said = subtitles.open(matroska("plain.mkv", sizes, nil, dialogue(200, 300), "S_TEXT/UTF8"))
    equal(subtitles.talk(said, 205, 295), true)
    equal(subtitles.open(matroska("none.mkv", sizes)), nil)
    equal(subtitles.open(cache.path("missing.mkv")), nil)
end

function tests.a_style_change_alone_does_not_make_silences_safe()
    local lines = dialogue(0, 0)
    for _, line in ipairs(lines) do
        if line[1] > 200 and line[1] < 290 then line[3] = "Inner voice" end
    end
    local sizes = constant(100000, 1000)
    local said = subtitles.open(matroska("inner.mkv", sizes, nil, lines))
    equal(subtitles.talk(said, 200, 290, true), true)
    said = subtitles.open(matroska("lyrics.mkv", sizes, nil, dialogue(200, 290)))
    equal(subtitles.talk(said, 200, 290, true), false)
end

function tests.bilingual_lyrics_need_coincident_times()
    local function talks(offset)
        local lines = dialogue(0, 0)
        for i = #lines, 1, -1 do
            local line = lines[i]
            if line[1] > 200 and line[1] < 290 then
                line[3] = "Translation"
                table.insert(lines, i + 1, { line[1] + offset, 3, "Romanization", "Words" })
            end
        end
        local said = subtitles.open(matroska("pair.mkv", constant(100000, 1000), nil, lines))
        return subtitles.talk(said, 200, 290, true)
    end
    equal(talks(0), false)
    equal(talks(1), true)
end

function tests.the_title_at_the_end_of_an_opening_changes()
    local function file(name, text)
        local lines = dialogue(0, 0)
        for i = #lines, 1, -1 do if lines[i][1] < 120 then table.remove(lines, i) end end
        lines[#lines + 1] = { 107, 6, "Title", text }
        table.sort(lines, function(a, b) return a[1] < b[1] end)
        return matroska(name, constant(100000, 1000), nil, lines)
    end
    local a = file("First.mkv", "First")
    equal(subtitles.card(a, file("Second.mkv", "Second"), 114, 0), 107)
    equal(subtitles.card(a, file("Same.mkv", "First"), 114, 0), nil)
end

function tests.lines_that_both_episodes_have_are_no_dialogue()
    local sizes = constant(100000, 1000)
    -- Lyrics with irregular times, `shift` seconds later, among other lines.
    local function lines(seed, shift, ...)
        local out = { ... }
        for i, v in ipairs(noise(seed, 200)) do
            local time = 4 * i + v % 100 / 50
            if time < 295 + shift or time > 395 + shift then out[#out + 1] = { time, 1 + v % 7 / 7, "Default", "Hello" } end
        end
        for i, v in ipairs(noise(5, 20)) do
            out[#out + 1] = { 300 + shift + 4 * i + v % 100 / 50, 1.5 + v % 9 / 9, "Default", "La la" }
        end
        table.sort(out, function(a, b) return a[1] < b[1] end)
        return out
    end
    local function silent(ending, ...)
        local first = matroska("first.mkv", sizes, nil, lines(1, 0, ...))
        return subtitles.silent(first, matroska("second.mkv", sizes, nil, lines(2, 41)), 300, 390, 41.6, ending)
    end
    equal(silent(true), true)
    -- A single line counts if it is at one of the ends, unless it has the style of a sign.
    equal(silent(true, { 340.3, 2.9, "Default", "Hey" }), true)
    equal(silent(true, { 303.3, 2.9, "Default", "Hey" }), false)
    equal(silent(false, { 303.3, 2.9, "Default", "Hey" }), true)
    equal(silent(true, { 303.3, 2.9, "Sign", "Hey" }), true)
    -- Music, sounds and titles have the style of the dialogue in some files.
    for _, text in ipairs { "{\\an8}~ \226\153\170", "[energetic\\Nmusic]", "(applause)", "<b>SEASON 2</b>", "" } do
        equal(silent(true, { 303.3, 2.9, "Default", text }), true)
    end
    equal(silent(true, { 303.3, 2.9, "Default", "\227\129\138\227\129\132" }), false)
    -- An opening can have some lines on it, an ending cannot.
    local narrator = {}
    for i = 1, 5 do narrator[i] = { 320.3 + 5 * i, 2.9, "Default", "Hey" } end
    equal(silent(false, unpack(narrator)), true)
    equal(silent(true, unpack(narrator)), false)
    equal(subtitles.silent(matroska("none.mkv", sizes), cache.path("missing.mkv"), 300, 390, 0), nil)
end

function tests.a_line_is_found_after_a_cluster_head_of_any_size()
    local block = element("\160", element("\161", "\130\0\0\0Hello"))
    for _, size in ipairs { "\255", "\64\99", "\16\0\0\99", "\1\0\0\0\0\0\0\99" } do
        local file = io.open(cache.path("line.mkv"), "w+b")
        file:write("before", "\31\67\182\117", size, element("\231", "\0"), block, block)
        local function read(track) return require("matroska").block(file, { start = 2 }, track, 4, #element("\231", "\0")) end
        equal(read(2), "Hello")
        equal(pcall(read, 1), false)
        file:close()
    end
end

-- An episode with 90 s of music that no other one has, from 859 s on, and silences at
-- `gaps`, by default around that. `sizes` and `lines` are for matroska().
local function own_song(name, sizes, lines, gaps)
    local path = matroska(name, sizes, nil, lines)
    local seed = #name + name:byte(-5)
    local count = 2500 + STORY + LONG + STORY
    local w = {
        start = 500, to_end = true, items = noise(200 + seed, count),
        loud = joined(levels(200 + seed, count), levels(60 + seed, 9)),
    }
    for _, gap in ipairs(gaps or { 859, 949 }) do
        local at = math.floor((gap - w.start) / window.LOUD_STEP)
        for i = -10, 10 do w.loud[at + i] = 5 end
    end
    cache.save_track(cache.key(path, "ja"), { duration = window.stop(w), tail = w })
    return path
end

-- Bytes per second of pictures that no other seed has.
local function story(seed, count)
    local out = noise(seed, count)
    for i, v in ipairs(out) do out[i] = 200000 + v % 2000000 end
    return out
end

-- The same for an episode that has a scene of 90 s at 859 s, the same for all.
local function with_scene(seed)
    return joined(story(seed, 859), story(6, 90), story(seed + 1, 50))
end

function tests.the_same_picture_is_enough_if_every_episode_has_its_own_song()
    detect.setup(nil, "ja")
    local path = own_song("Songs - 01.mkv", with_scene(1))
    own_song("Songs - 02.mkv", with_scene(3))
    local found = detect.find(path, "ed")
    near(found.start, 859, 0.5)
    near(found.stop, 949, 0.5)
    -- Not without silences that say where it starts and stops, nor if people talk.
    path = own_song("Open - 01.mkv", with_scene(1), nil, {})
    own_song("Open - 02.mkv", with_scene(3))
    equal(detect.find(path, "ed"), false)
    path = own_song("Talk - 01.mkv", with_scene(1), dialogue(0, 0))
    own_song("Talk - 02.mkv", with_scene(3))
    equal(detect.find(path, "ed"), false)
end

function tests.other_episodes_are_read_only_where_they_have_the_usual_song()
    detect.setup(nil, "ja")
    -- Three episodes, the last two with the same pictures and song at 859 s. Only what is from
    -- 845 s on is known of those. Returns the result, and how often more of them was read.
    local function search(name, same)
        local first
        for n = 1, 3 do
            local path = matroska(("%s - %02d.mkv"):format(name, n), n == 1 and story(31, 999) or with_scene(30 + 2 * n),
                nil, nil, nil, nil, 999)
            local count = 2500 + STORY + LONG + STORY
            local items, music = noise(300 + n, count), noise(400, count)
            local from, last = 2500 + STORY - (n == 1 and same or 0), 2500 + STORY + LONG
            if n == 1 and same == 0 then from = last end
            for i = from + 1, last do items[i] = music[i] end
            local w = { start = 500, to_end = true, items = items, loud = joined(levels(300 + n, count), levels(60, 9)) }
            local duration = window.stop(w)
            if n > 1 then
                -- What is the same before the song is cut off at the start of this.
                for i = 2500, from do items[i] = same > 0 and music[i] or items[i] end
                local cut = math.floor((845 - 500) / window.ITEM)
                w = { start = 500 + cut * window.ITEM, to_end = true, items = { unpack(items, cut + 1) },
                    loud = { unpack(w.loud, cut * window.LOUD_PER_ITEM + 1) } }
            end
            cache.save_track(cache.key(path, "ja"), { duration = duration, tail = w })
            first = first or path
        end
        local decode, count = require "decode", 0
        local real = decode.decode
        decode.decode = function() count = count + 1 return nil, "not there" end
        local ok, found = pcall(detect.find, first, "ed")
        decode.decode = real
        if not ok then error(found) end
        return found, count
    end
    local found, count = search("Elsewhere", 0)
    equal(found, false)
    equal(count, 0, "parts read")
    -- The song goes on where that was cut off, so that is not enough.
    found, count = search("Longer", 300)
    equal(count > 0, true, "more was read")
end

function tests.an_opening_cut_short_at_the_file_start_needs_a_silent_cut()
    detect.setup(nil, "ja")
    local function find(name, cut, quiet, lines)
        local moved = { [90] = cut }
        for i = 10, 990, 10 do if i ~= 90 then moved[i] = i + 0.3 end end
        local path = matroska(name .. " - 01.mkv", constant(100000, 1000), moved, lines)
        local w = { start = 0, items = noise(7, 3000), loud = constant(60, 15000) }
        w.loud[1] = 0
        if quiet then
            local at = math.floor(89.7 / window.LOUD_STEP)
            for i = at - 5, at do w.loud[i] = 0 end
        end
        cache.save_track(cache.key(path, "ja"), { duration = 1000, head = w })
        return detect.find(path, "op")
    end
    near(find("Short", 89.7, true, dialogue(0, 90)).stop, 89.7, 0.001)
    equal(find("Uncut", 90, true, dialogue(0, 90)), false)
    equal(find("Loud", 89.7, false, dialogue(0, 90)), false)
    equal(find("Prologue", 89.7, true, dialogue(0, 0)), false)
end

function tests.one_episode_is_enough_if_its_subtitles_show_that_nobody_talks()
    detect.setup(nil, "ja")
    local sizes = constant(100000, 1000)
    local found = detect.find(own_song("Single - 01.mkv", sizes, dialogue(859, 949)), "ed")
    near(found.start, 859, 0.5)
    near(found.stop, 949, 0.5)
    equal(detect.find(own_song("Unknown - 01.mkv", sizes), "ed"), false)
    equal(detect.find(own_song("Talking - 01.mkv", sizes, dialogue(0, 0)), "ed"), false)
    -- Two places that could be it.
    equal(detect.find(own_song("Two - 01.mkv", sizes, dialogue(700, 949), { 740, 830, 859, 949 }), "ed"), false)
    -- What is between them has to be sound.
    local silent = {}
    for time = 859, 949, 0.2 do silent[#silent + 1] = time end
    equal(detect.find(own_song("Silent - 01.mkv", sizes, dialogue(859, 949), silent), "ed"), false)
end

function tests.silences_do_not_make_an_ending_longer_than_the_sound_says()
    detect.setup(nil, "ja")
    -- The song stops after 66 s and a scene without words follows, up to a silence 90 s after
    -- its start. The other episode has the song too, with something else after it.
    local first
    for n = 1, 2 do
        local path = own_song(("Shorter - %02d.mkv"):format(n), story(n, 1000), dialogue(859, 949))
        local w = cache.track(cache.key(path, "ja")).tail
        local from = math.floor((859 - w.start) / window.ITEM)
        local song = noise(6, math.floor(66 / window.ITEM))
        local loud = levels(6, #song)
        for i, v in ipairs(song) do w.items[from + i] = v end
        for i = 11, #loud do w.loud[from * window.LOUD_PER_ITEM + 9 + i] = loud[i] end
        cache.save_track(cache.key(path, "ja"), { duration = window.stop(w), tail = w })
        first = first or path
    end
    equal(detect.find(first, "ed"), false)
end

function tests.credits_with_a_silent_part_match()
    local items = joined(noise(6, SONG), constant(match.SILENCE, 300), noise(7, STORY))
    local loud = joined(levels(6, SONG), constant(0, 300 * window.LOUD_PER_ITEM), levels(7, STORY))
    local credits = { kind = "ed", lead = 0, length = 176, items = items, loud = loud }
    local w = { start = 1200, loud = loud, items = items, to_end = true }
    equal(detect.match_song(w, credits, "ed", 1400) ~= nil, true)
end

function tests.a_changed_file_gets_a_new_key()
    local path = cache.path("Show - 01.mkv")
    local function write(text)
        local file = io.open(path, "w")
        file:write(text)
        file:close()
    end
    write("one")
    local before = cache.key(path, "ja")
    equal(cache.key(path, "ja"), before)
    equal(cache.key(path, "en") ~= before, true)
    write("other")
    equal(cache.key(path, "ja") ~= before, true)
end

function tests.nothing_is_forgotten_when_there_is_new_evidence()
    cache.save_outcome("k", "op", "7", false)
    equal(cache.outcome("k", "op", "7"), false)
    equal(cache.outcome("k", "op", "8"), nil)
    cache.save_outcome("k", "op", "7", { start = 60.5, stop = 150.5 })
    equal(cache.outcome("k", "op", "8").stop, 150.5)
end

function tests.a_replaced_neighbor_invalidates_a_miss()
    detect.setup(nil, "ja")
    local first = season("Replaced", { false, false })
    equal(detect.find(first, "ed"), false)
    equal(detect.cached(first, "ed"), false)
    local file = assert(io.open(cache.path("Replaced - 02.mkv"), "ab"))
    file:write("new audio")
    file:close()
    equal(detect.cached(first, "ed"), nil)
end

function tests.song_evidence_ignores_order_but_not_replacement()
    local a, b = known("op"), known("ed")
    local before = cache.song_set({ a, b })
    equal(cache.song_set({ b, a }), before)
    cache.save_songs("order", "ja", { a, b })
    equal(cache.song_set(cache.songs("order", "ja", true)), before)
    b.items[1] = b.items[1] + 1
    equal(cache.song_set({ a, b }) ~= before, true)
end

function tests.only_a_cached_miss_needs_the_directory()
    local calls = 0
    local function evidence() calls = calls + 1 return "v" end
    equal(cache.outcome("lazy", "op", evidence), nil)
    cache.save_outcome("lazy", "op", "", { start = 1, stop = 91 })
    equal(cache.outcome("lazy", "op", evidence).stop, 91)
    equal(calls, 0)
    cache.save_outcome("lazy", "op", "v", false)
    equal(cache.outcome("lazy", "op", evidence), false)
    equal(calls, 1)
end

function tests.bad_times_in_the_cache_are_ignored()
    cache.save_outcome("broken", "op", "", { start = 100, stop = 90 })
    equal(cache.outcome("broken", "op", ""), nil)
    cache.save_track("broken", { duration = math.huge })
    equal(cache.track("broken"), nil)
    cache.save_songs("broken", "", { { kind = "op", lead = 0, length = -1, items = {}, loud = {} } })
    equal(#cache.songs("broken", ""), 0)
end

function tests.what_is_stored_comes_back_and_damage_is_ignored()
    local w = window.new(3.5)
    window.writer(w):push(audio(3, 6))
    w.to_end = true
    cache.save_track("t", { duration = 1420.5, tail = w })
    local track = cache.track("t")
    equal(track.duration, 1420.5)
    equal(track.head, nil)
    equal(track.tail.start, 3.5)
    equal(track.tail.to_end, true)
    same_items(track.tail.items, w.items)
    same_items(track.tail.loud, w.loud)

    cache.save_songs("show", "ja", { { kind = "ed", lead = 0.4, length = 90, items = noise(1, 50), loud = { 7, 60 } } })
    local songs = cache.songs("show", "ja")
    equal(songs[1].kind, "ed")
    equal(songs[1].lead, 0.4)
    same_items(songs[1].items, noise(1, 50))
    same_items(songs[1].loud, { 7, 60 })
    equal(#cache.songs("show", "en"), 0)

    for _, name in ipairs(utils.readdir(temporary, "files")) do
        local file = io.open(cache.path(name), "rb")
        local data = file:read("*a")
        file:close()
        file = io.open(cache.path(name), "wb")
        file:write((data:sub(1, -2)))
        file:close()
    end
    equal(cache.track("t"), nil)
    equal(#cache.songs("show", "ja"), 0)
end

function tests.release_names()
    for path, expected in pairs({
        ["/a/[SubsPlease] Kusuriya no Hitorigoto - 49v2 (1080p) [F14E89B9].mkv"] = "kusuriya no hitorigoto|49",
        ["/a/Ranma.1-2.2024.S03E12.Hold.Me.Close.1080p.NF.WEB-DL.H.264-VARYG.mkv"] = "ranma 1 2 2024 s3|12",
        ["/a/[Judas] Bleach Thousand Year Blood War E13.mkv"] = "bleach thousand year blood war|13",
        ["/a/[Judas] Mob Psycho 100 - S03E01.mkv"] = "mob psycho 100 s3|1",
        ["/a/[Trix] Blue Lock S02E01 v2 (WEB 1080p AV1 E-AC3) [6242D362].mkv"] = "blue lock s2|1",
        ["/a/[MTBB] Nekomonogatari (Black) - 01v2 [9AD4CBD1].mkv"] = "nekomonogatari black|1",
        ["/a/[DB]Nichijou_-_01_(Dual Audio_10bit_BD1080p_x265).mkv"] = "nichijou|1",
        ["/a/[MiniMTBB] Monogatari Series Off & Monster Season - 06.5 (BD 1080p) [2325D958].mkv"]
            = "monogatari series off monster season|6.5",
        ["/a/[Arid] Hinamatsuri - 01 - Arrival of the Girl! [E8EAA602].mkv"] = "hinamatsuri|1",
        ["/a/Show Name 07.mkv"] = "show name|7",
        ["/a/\227\129\184\227\129\179 - 07.mkv"] = "\227\129\184\227\129\179|7",
        ["/a/My Show/Season 1/03 - Title.mkv"] = "my show season 1|3",
        ["/a/Fire Force S01/S01E24-The Burning Past [1D353400].mkv"] = "fire force s01 s1|24",
        ["/a/[Arid] 5 Centimeters per Second.mkv"] = "none",
        ["/a/[hydes] Akira (BDRip 1920x1032 x264 FLAC).mkv"] = "none",
        ["/a/Josee.the.Tiger.and.the.Fish.2020.1080p.BluRay.Opus2.0.H.265-LYS1TH3A.mkv"] = "none",
        ["/a/[MTBB] Kizumonogatari Part III [F4F480CC].mkv"] = "none",
    }) do
        local episode = show.parse(path)
        equal(episode and episode.show .. "|" .. episode.number or "none", expected, path)
    end
end

local names, failed = {}, 0
for name in pairs(tests) do names[#names + 1] = name end
table.sort(names)
for _, name in ipairs(names) do
    local ok, problem = xpcall(tests[name], debug.traceback)
    if not ok then failed = failed + 1 end
    print((ok and "ok      " or "FAILED  ") .. name .. (ok and "" or "\n" .. problem))
end
for _, name in ipairs(utils.readdir(temporary, "files") or {}) do os.remove(cache.path(name)) end
os.remove(temporary)
print(("%d tests, %d failed"):format(#names, failed))
mp.commandv("quit", failed > 0 and 1 or 0)
