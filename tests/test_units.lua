-- Tests of the parts that need no video. Run them in mpv, from the script's folder:
--
--     mpv --no-config --idle --script=tests/test_units.lua

local mp = require "mp"
local utils = require "mp.utils"
package.path = utils.join_path(mp.get_property("working-directory"), "?.lua") .. ";" .. package.path
local bit = bit or bit32 or require "bit"

local cache, detect, fingerprint = require "cache", require "detect", require "fingerprint"
local match, show, window = require "match", require "show", require "window"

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

function tests.shared_audio_without_cuts_is_not_certain()
    local s, certain = detect.place("op", { start = 300, stop = 370 }, 1420, cuts())
    equal(certain, false)
    near(s.start, 300, 1)
    near(s.stop, 370, 1)
end

function tests.a_known_song_counts_only_as_a_whole()
    local song = noise(6, 720)
    local known = { kind = "ed", lead = 0.5, length = 90, items = song }
    local story = constant(65535, 400)
    local whole = { start = 1000, loud = {}, items = joined(story, song, story) }
    local found = detect.match_song(whole, known, "ed", 1400)
    near(found.start, 1000 + 400 * window.ITEM - 0.5, 0.01)
    near(found.stop - found.start, 90, 0.01)
    local rest = {}
    for i = 201, #song do rest[#rest + 1] = song[i] end
    equal(detect.match_song({ start = 1000, loud = {}, items = joined(story, rest, story) }, known, "ed", 1400), nil)
end

function tests.credits_with_a_silent_part_match()
    local items = joined(noise(6, 720), constant(match.SILENCE, 300), noise(7, 400))
    local known = { kind = "ed", lead = 0, length = 176, items = items }
    equal(detect.match_song({ start = 1200, loud = {}, items = items }, known, "ed", 1400) ~= nil, true)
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

    cache.save_songs("show", "ja", { { kind = "ed", lead = 0.4, length = 90, items = noise(1, 50) } })
    local songs = cache.songs("show", "ja")
    equal(songs[1].kind, "ed")
    equal(songs[1].lead, 0.4)
    same_items(songs[1].items, noise(1, 50))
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
