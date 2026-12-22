-- Tests of the parts that need no video. Run them in mpv, from the script's folder:
--
--     mpv --no-config --idle --script=tests/test_units.lua

local mp = require "mp"
local utils = require "mp.utils"
package.path = utils.join_path(mp.get_property("working-directory"), "?.lua") .. ";" .. package.path
local bit = bit or bit32 or require "bit"

local cache, detect, fingerprint = require "cache", require "detect", require "fingerprint"
local index, match, show, window = require "index", require "match", require "show", require "window"
local subtitles = require "subtitles"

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

-- A Matroska file without content whose index has a keyframe every second. `sizes` are the
-- bytes between them. `moved` has other times for some of them. `lines` are subtitles:
-- { start, length, style, text }.
local function matroska(name, sizes, moved, lines)
    local function number(value, count)
        local out = ""
        for _ = 1, count do out, value = string.char(value % 256) .. out, math.floor(value / 256) end
        return out
    end
    local function element(id, content) return id .. "\1" .. number(#content, 7) .. content end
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
    for second = 0, #sizes do
        cues[#cues + 1] = element("\187", element("\179", number((moved and moved[second] or second) * 1000, 4))
            .. element("\183", element("\247", "\1") .. element("\241", number(position, 6))))
        position = position + (sizes[second + 1] or 0)
    end
    local tracks = element("\22\84\174\107", element("\174", element("\215", "\1") .. element("\131", "\1"))
        .. element("\174", element("\215", "\2") .. element("\131", "\17") .. element("\134", "S_TEXT/ASS")))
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
    equal(index.same(first, matroska("c.mkv", sizes(5, 1000)), false, 720), nil)
    equal(index.same(first, cache.path("missing.mkv"), false, 720), nil)
end

function tests.sections_end_on_the_cuts_in_the_index()
    local path = matroska("cuts.mkv", constant(100000, 300), { [40] = 40.3, [130] = 130.2, [200] = 200.4 })
    local function snapped(start, stop)
        local s = index.snap(path, { start = start, stop = stop })
        return ("%.1f %.1f"):format(s.start, s.stop)
    end
    equal(snapped(39.5, 129.4), "40.3 130.2") -- both cuts, at the right distance
    equal(snapped(40, 160.1), "40.3 160.1") -- the others are no cuts
    equal(snapped(38.9, 200.2), "38.9 200.4")
end

function tests.subtitles_show_where_nobody_talks()
    local lines = {}
    for i = 0, 99 do
        -- Someone talks up to 200 s and after 300 s, and a song and a sign are between.
        local time = i < 50 and i * 4 or 300 + (i - 50) * 4
        lines[#lines + 1] = { time, 3, "Default", "Hello" }
    end
    for i = 0, 19 do lines[#lines + 1] = { 205 + i * 4, 3, "OP - English", "La la" } end
    lines[#lines + 1] = { 250, 5, "Default", "{\\pos(1,2)}School" }
    table.sort(lines, function(a, b) return a[1] < b[1] end)
    local path = matroska("lines.mkv", constant(100000, 500), nil, lines)
    local parts = subtitles.quiet(path, 0, 500, 50, {})
    equal(#parts, 1)
    near(parts[1].start, 199, 0.1)
    near(parts[1].stop, 300, 0.1)
    equal(subtitles.quiet(matroska("none.mkv", constant(100000, 500)), 0, 500, 50, {}), nil)
    -- Lyrics that look like dialogue are the same in another episode.
    local other = {}
    for i, line in ipairs(lines) do
        local sung = line[1] > 200 and line[1] < 300
        lines[i] = { line[1], line[2], "Default", sung and "Lyrics of the song " .. i or "Hello, this is number " .. i }
        other[i] = { line[1], line[2], "Default", sung and lines[i][4] or "Something else, number " .. i }
    end
    path = matroska("lines.mkv", constant(100000, 500), nil, lines)
    equal(subtitles.quiet(path, 0, 500, 50, {}), nil)
    equal(#subtitles.quiet(path, 0, 500, 50, { matroska("other.mkv", constant(100000, 500), nil, other) }), 1)
    -- People talk throughout, unlike in another episode.
    local quiet = {}
    for i, line in ipairs(other) do
        line[4] = "They say this at " .. line[1]
        if line[1] < 200 or line[1] >= 300 then quiet[#quiet + 1] = { line[1], line[2], "Default", "And this at " .. i } end
    end
    path = matroska("talk.mkv", constant(100000, 500), nil, other)
    equal(#subtitles.quiet(path, 0, 500, 50, { matroska("quiet.mkv", constant(100000, 500), nil, quiet) }), 0)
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
