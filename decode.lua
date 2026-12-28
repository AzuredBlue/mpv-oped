-- Decodes audio with the mpv this runs in, so every codec mpv plays works. It plays
-- the file into a raw audio file as fast as it can, which is read while it grows.

local mp = require "mp"
local cache = require "cache"
local utils = require "mp.utils"

local M = {}

local RATE = 11025
-- Seconds of digital silence at the start of a part that make the seek suspicious.
local LATE = 5
-- Seconds before a silent part in which there is sound if the seek was right.
local EARLIER = 10
local max = math.max
local on_windows = mp.get_property("platform") == "windows"
-- Codes and names of a language, the first being the one used here.
local LANGUAGES = {
    "ja,jpn,jp,japanese", "en,eng,english", "zh,zho,chi,cmn,chinese", "ko,kor,korean", "es,spa,esp,spanish",
    "fr,fra,fre,french", "de,deu,ger,german", "it,ita,italian", "pt,por,portuguese", "ru,rus,russian",
    ",und,zxx,mis",
}

-- One code for every spelling of a language, "" if unknown.
function M.language(tag)
    local base = (tag or ""):lower():match("^[^-_]*")
    for _, names in ipairs(LANGUAGES) do
        if ("," .. names .. ","):find("," .. base .. ",", 1, true) then return names:match("^[^,]*") end
    end
    return base
end

local function spellings(code)
    for _, names in ipairs(LANGUAGES) do
        if names:match("^[^,]*") == code then return names end
    end
    return code
end

-- Options that only matter for decoding. Those that this mpv does not know are
-- skipped, because setting a property cannot fail badly.
function M.setup()
    for name, value in pairs({
        ao = "pcm", ["ao-pcm-waveheader"] = "no", ["audio-samplerate"] = RATE, ["audio-channels"] = "mono",
        ["audio-format"] = "s16", ["gapless-audio"] = "no", cache = "no", ["keep-open"] = "no",
        vid = "no", sid = "no", ["audio-file-auto"] = "no", ["sub-auto"] = "no",
    }) do
        mp.set_property(name, value)
    end
    mp.add_hook("on_preloaded", 50, function() end) -- see run
end

local count = 0

-- Plays one part. Returns its { language =, duration = }, or nil when the file has
-- no track that fits.
local function run(path, pick, by_id, start, length, sink, demuxer)
    count = count + 1
    local pcm = cache.path(("%d-%d.pcm"):format(utils.getpid(), count))
    mp.set_property("ao-pcm-file", pcm)
    mp.set_property("start", ("%.6f"):format(start))
    mp.set_property("length", length and ("%.6f"):format(length) or "none")
    mp.set_property("demuxer", demuxer)
    mp.set_property("aid", by_id and pick.id or "auto")
    mp.set_property("alang", pick.language ~= "" and spellings(pick.language) or "")
    mp.commandv("loadfile", path)

    local meta, file, ended, stopped
    local held = ""
    while true do
        local data = file and file:read(65536)
        if data and not stopped then
            data = held .. data
            held = #data % 2 == 1 and data:sub(-1) or ""
            if sink(meta, #held == 1 and data:sub(1, -2) or data) then
                stopped = true
                mp.commandv("stop")
            end
        elseif ended then
            break
        else
            if file then file:seek("cur", 0) end -- allows reading on after the end
            -- PCM writes do not wake the event loop. Short samples can be
            -- ready in a millisecond, especially when testing several cuts.
            local event = mp.wait_event(meta and not stopped and 0.001 or 0.005)
            if event.event == "hook" then
                -- The file is open, but nothing has been decoded yet. Tracks and seeks
                -- can start late. Silence in front of them keeps the times right.
                local from = start < 0 and max(mp.get_property_number("duration", 0) + start, 0) or start
                mp.set_property("af", ("format=channels=mono:srate=%d:format=s16,lavfi=[aresample=first_pts=%.0f]")
                    :format(RATE, from * RATE))
                mp.raw_hook_continue(event.hook_id)
            elseif event.event == "file-loaded" then
                local language = M.language(mp.get_property("current-tracks/audio/lang"))
                local duration = mp.get_property_number("duration", 0)
                if mp.get_property("current-tracks/audio/id") and duration > 0
                    and (pick.language == "" or language == "" or language == pick.language) then
                    meta = { language = language, duration = duration }
                else
                    stopped = true
                    mp.commandv("stop")
                end
            elseif event.event == "end-file" then
                ended = true
            end
        end
        if meta and not file then
            file = io.open(pcm, "rb")
            -- Gone when both sides close it, even if this process is killed.
            if file and not on_windows then os.remove(pcm) end
        end
    end
    if file then file:close() end
    os.remove(pcm) -- Windows only allows it now
    return meta
end

-- Like run. In some Matroska files the index sends mpv minutes too far when it plays
-- no video. FFmpeg's reader finds the right place, but takes longer to open a file.
local function run_checked(path, pick, by_id, start, length, sink)
    local silence, count, sound = {}, 0, false
    local meta = run(path, pick, by_id, start, length, function(meta, data)
        if not sound and start ~= 0 then
            silence[#silence + 1] = data
            count = count + #data
            if not data:find("[^%z]") then return count > LATE * RATE * 2 end
            data = table.concat(silence)
        end
        sound = true
        return sink(meta, data)
    end, "")
    if not meta or sound then return meta end
    if start > EARLIER then
        local left = EARLIER * RATE * 2
        meta = run(path, pick, by_id, start - EARLIER, length and length + EARLIER, function(meta, data)
            if left > 0 then
                sound = sound or data:sub(1, left):find("[^%z]") ~= nil
                left, data = max(left - #data, 0), data:sub(left + 1)
                if left == 0 and not sound then return true end
                if data == "" then return false end
            end
            return sink(meta, data)
        end, "")
        if sound then return meta end
    end
    return run(path, pick, by_id, start, length, sink, "lavf")
end

-- Decodes from `start` (negative counts from the end) for `length` seconds or to
-- the end. `sink` gets 11025 Hz mono samples and returns true to stop early. `pick`
-- is the audio track to take: `id` if that has the right language, else the file's
-- own track in `language`.
function M.decode(path, pick, start, length, sink)
    local meta = pick.id and run_checked(path, pick, true, start, length, sink)
    if not meta and (not pick.id or pick.language ~= "") then meta = run_checked(path, pick, false, start, length, sink) end
    if meta then return meta end
    return nil, "no matching audio in the part that was read"
end

return M
