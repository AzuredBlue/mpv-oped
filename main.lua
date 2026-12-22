-- Marks the opening and ending of local episodes as chapters and offers to skip
-- them. A second mpv without a window does the listening, see worker.lua.

local mp = require "mp"
if mp.get_property_native("script-opts")["mpv-oped-job"] then
    require "worker"
    return
end
local msg = require "mp.msg"
local utils = require "mp.utils"

local o = {
    skip_key = "ENTER",
    auto_skip_op = false,
    auto_skip_ed = false,
    button = true,
    button_time = 6,
    button_bottom = 16.5, -- percent of the window height below the button
    mpv_path = "",
    debug = false,
}
require("mp.options").read_options(o, "mpv-oped")

-- Says on the console what is going on, or only with -v if debug is off.
local function trace(text, ...)
    text = select("#", ...) > 0 and text:format(...) or text
    if o.debug then msg.info(text) else msg.verbose(text) end
end

local LABEL = {
    op = "Skip Opening", ed = "Skip Ending", credits = "Skip Credits", preview = "Skip Preview", ad = "Skip Ad",
}
local AUTO_SKIP = { op = o.auto_skip_op, ed = o.auto_skip_ed, credits = o.auto_skip_ed }
-- Chapter titles that stand for a section, in lower case.
local NAMES = {
    { "op", "^op%f[%A]", " op$", "^opening", "^netflix intro" },
    { "ed", "^ed%f[%A]", " ed$", "^ending", "^credits start" },
    { "credits", "^credits" },
    { "preview", "preview$" },
    { "ad", "^bumpers", " ad$", "^bilibili" },
}
-- Titles of the chapters made here.
local TITLE = { op = "OP", ed = "ED" }
-- Films have no OP, and clips are too short for one.
local MIN_DURATION, MAX_DURATION = 240, 4200

local file             -- the current file: path, duration, sections, ...
local active           -- the section being played
local job              -- the running worker

-- Worker ---------------------------------------------------------------------

local platform = mp.get_property("platform", "")
local windows = platform == "windows"
local cache = mp.command_native({ "expand-path", "~~cache/" })
-- With --no-config, mpv has no folders of its own.
if cache == "" then cache = os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp" end
cache = utils.join_path(cache, "mpv-oped")

-- mpv to work with, and whether it is surely the same as this one.
local function find_mpv()
    if o.mpv_path ~= "" then return mp.command_native({ "expand-path", o.mpv_path }), false end
    local arguments = io.open("/proc/self/cmdline", "rb")
    if arguments then
        local name = arguments:read("*a"):match("^[^%z]*")
        arguments:close()
        if name:match("[^/]*$") == "mpv" then return name, true end
    elseif platform == "darwin" then
        -- Programs started from the desktop do not get the PATH of the shell.
        for _, name in ipairs({
            "/Applications/mpv.app/Contents/MacOS/mpv", "/opt/homebrew/bin/mpv", "/usr/local/bin/mpv",
        }) do
            if utils.file_info(name) then return name, false end
        end
    end
    return "mpv", windows -- Windows looks beside the running program first
end

local function worker_command(name)
    local idle = name == "prepare"
    local mpv, same = find_mpv()
    local args = {
        mpv, "--no-config", "--idle=yes", "--no-terminal", "--force-window=no", "--vid=no",
        "--load-scripts=no", "--osc=no", "--ytdl=no", "--script=" .. mp.get_script_directory(),
    }
    -- Parts that cost time to start, in the versions that have them.
    for _, option in ipairs(same and {
        "load-stats-overlay", "load-console", "load-osd-console", "load-auto-profiles", "load-select",
        "load-positioning", "load-commands", "load-context-menu", "media-controls",
    } or {}) do
        if mp.get_property("option-info/" .. option .. "/name") then args[#args + 1] = "--" .. option .. "=no" end
    end
    if windows then
        args[#args + 1] = "--priority=" .. (idle and "idle" or "belownormal")
    else
        -- Behind playback for the CPU and the disk. chrt and ionice only exist on
        -- Linux, where chrt also holds against services that give mpv more CPU time.
        local lower = ("renice -n %d -p $$; chrt -i -p 0 $$; ionice %s -p $$")
            :format(idle and 19 or 10, idle and "-c 3" or "-c 2 -n 7")
        for i, arg in ipairs({ "sh", "-c", "{ " .. lower .. "; } >/dev/null 2>&1; exec \"$@\"", "sh" }) do
            table.insert(args, i, arg)
        end
    end
    for option, value in pairs({
        job = name, cache = cache, file = file.path, aid = file.audio_id, lang = file.language,
    }) do
        args[#args + 1] = "--script-opts-append=mpv-oped-" .. option .. "=" .. value
    end
    return args
end

local function run(name, done)
    local owner = file
    local started = mp.get_time()
    trace("%s: started a background mpv", name)
    job = mp.command_native_async({
        name = "subprocess",
        args = worker_command(name),
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
    }, function(ok, result, err)
        if file ~= owner then return end
        job = nil
        local reply = ok and utils.parse_json(result.stdout or "")
        if not reply then
            msg.error("Cannot run mpv in the background: " .. tostring(err or result.error_string)
                .. " " .. (ok and result.stderr or ""))
            return
        end
        for _, line in ipairs(reply.trace or {}) do trace("%s:   %s", name, line) end
        trace("%s: done after %.1f s", name, mp.get_time() - started)
        done(reply)
    end)
end

-- Chapters -------------------------------------------------------------------

local function kind_of(title)
    title = (title or ""):lower()
    if title:match(" end$") then return nil end -- "Credits End" is where the story goes on
    for _, names in ipairs(NAMES) do
        for i = 2, #names do
            if title:match(names[i]) then return names[1] end
        end
    end
end

-- Netflix names its chapters "Scene 1", "Intro", "Scene 3" and "Credits". There,
-- "Intro" is the opening; elsewhere it is the story before that. The mark ends up to
-- three seconds before the song does. If it is longer than the song, it starts
-- somewhere before it, and listening finds the right place.
local function name_netflix_intro(list)
    local intro, scenes
    for i, chapter in ipairs(list) do
        local title = (chapter.title or ""):lower()
        if kind_of(title) == "op" then return end
        if title == "intro" then intro = i end
        scenes = scenes or title:match("^scene %d")
    end
    local after = intro and list[intro + 1]
    if not scenes or not after then return end
    local length = after.time - list[intro].time
    if length < 86.5 or length > 90.5 then return end
    list[intro].title = "OP (Intro)"
    after.time = list[intro].time + 90
    mp.set_property_native("chapter-list", list)
    file.missing.op = nil
end

-- Sections that the file itself has marked, and whether an OP or ED is among them.
local function named_sections()
    local found, complete = {}, false
    local list = mp.get_property_native("chapter-list") or {}
    name_netflix_intro(list)
    for i, chapter in ipairs(list) do
        local kind = kind_of(chapter.title)
        if kind then
            local stop = list[i + 1] and list[i + 1].time or file.duration
            found[#found + 1] = { kind = kind, start = chapter.time, stop = stop }
            -- Netflix often marks only its own credits, so the ED is still missing.
            complete = complete or kind == "ed" or kind == "op" and file.missing.op
        end
    end
    return found, complete
end

-- Adds chapters for a section and keeps those that are already there, except for
-- credits inside an ending. The section moves onto existing chapters that mark the
-- same cut.
local function add_chapters(section)
    local list = mp.get_property_native("chapter-list") or {}
    if section.kind == "ed" then
        -- Netflix can put "Credits" some seconds into the ending, or right before the
        -- end of the file. It would cut the ending in two.
        local stop = section.stop < file.duration - 0.5 and section.stop - 1 or file.duration
        for i = #list, 1, -1 do
            local time = list[i].time
            local inside = time >= section.start + 1 and time <= stop
            if inside and kind_of(list[i].title) == "credits" then table.remove(list, i) end
        end
    end
    local function near(time)
        for _, chapter in ipairs(list) do
            if math.abs(chapter.time - time) < 1 then return chapter end
        end
    end
    local first, last = near(section.start), near(section.stop)
    if first then
        section.start = first.time
        local old = first.title or ""
        first.title = TITLE[section.kind] .. (old ~= "" and " (" .. old .. ")" or "")
    else
        list[#list + 1] = { time = section.start, title = TITLE[section.kind] }
    end
    if last then
        section.stop = last.time
    elseif section.stop < file.duration - 0.5 then
        list[#list + 1] = { time = section.stop, title = "Episode" }
    end
    table.sort(list, function(a, b) return a.time < b.time end)
    mp.set_property_native("chapter-list", list)
    trace("chapter %s set, %.2f to %.2f s", TITLE[section.kind], section.start, section.stop)
end

-- Button ---------------------------------------------------------------------

local overlay = mp.create_osd_overlay("ass-events")
overlay.z = 100
local button = { shown = false, opacity = 0, hover = false, moved = false, pressed = false }

local function measure(text, w, h)
    local probe = mp.create_osd_overlay("ass-events")
    probe.res_x, probe.res_y = w, h
    probe.hidden, probe.compute_bounds = true, true
    probe.data = text
    local bounds = probe:update()
    probe:remove()
    if bounds and bounds.x1 then return bounds.x1 - bounds.x0 end
end

local function layout()
    local w, h = mp.get_osd_size()
    if not active or not w or w <= 0 or h <= 0 then
        button.box = nil
        return
    end
    local size = math.max(h / 40, 16)
    local style = string.format("{\\an4\\fnsans-serif\\b0\\fs%.1f\\bord0\\shad0}", size)
    local label = LABEL[active.kind]:upper()
    local text_width = measure(style .. label, w, h) or size * 0.5 * #label
    local icon, pad = size * 0.55, size * 0.7
    local text_left = pad + icon + size * 0.4
    local width, height = text_left + text_width + pad, size * 1.9
    -- Interfaces report the room they take, but most only when their controls
    -- never hide. The minimum keeps clear of controls that come and go: some
    -- grow with the window and others, like uosc, have a fixed size in pixels.
    local margins = mp.get_property_native("user-data/osc/margins") or {}
    local controls = 96 * mp.get_property_number("display-hidpi-scale", 1)
    local below = math.max(h * o.button_bottom / 100, controls, (margins.b or 0) * h + size * 0.5)
    -- uosc gives the position of its volume bar here instead of a width.
    local side = margins.r or 0
    if side > 0.5 then side = 1 - side end
    local right = w - math.max(w * 0.035, side * w + size * 0.5)
    button.box = {
        x0 = right - width, y0 = h - below - height, x1 = right, y1 = h - below,
        style = style, label = label, text_left = text_left, pad = pad, icon = icon,
    }
    overlay.res_x, overlay.res_y = w, h
end

local function rectangle(x0, y0, x1, y1)
    return ("m %.1f %.1f l %.1f %.1f %.1f %.1f %.1f %.1f "):format(x0, y0, x1, y0, x1, y1, x0, y1)
end

-- A triangle and a bar: "skip to the next part".
local function skip_icon(x, y, size)
    local top, bottom, bar = y - size / 2, y + size / 2, size * 0.2
    return ("m %.1f %.1f l %.1f %.1f %.1f %.1f "):format(x, top, x + size - bar, y, x, bottom)
        .. rectangle(x + size - bar, top, x + size, bottom)
end

local function draw()
    local b = button.box
    if not b or button.opacity <= 0 then
        overlay:remove()
        return
    end
    local function alpha(a) return string.format("&H%02X&", 255 - math.floor(a * button.opacity * 255)) end
    -- White on see-through grey, black on orange under the cursor.
    local fill, fill_alpha, front = "&H2B2523&", alpha(0.6), "&HFFFFFF&"
    if button.hover then fill, fill_alpha, front = "&H0A64FF&", alpha(1), "&H000000&" end
    local shape = "{\\an7\\pos(0,0)\\1c%s\\1a%s\\bord0\\shad0\\p1}%s{\\p0}\n"
    local middle = (b.y0 + b.y1) / 2
    overlay.data = shape:format(fill, fill_alpha, rectangle(b.x0, b.y0, b.x1, b.y1))
        .. shape:format(front, alpha(1), skip_icon(b.x0 + b.pad, middle, b.icon))
        .. string.format("%s{\\pos(%.1f,%.1f)\\1c%s\\1a%s}%s",
            b.style, b.x0 + b.text_left, middle, front, alpha(1), b.label)
    overlay:update()
end

local FADE = 0.2
local fade_timer
fade_timer = mp.add_periodic_timer(1 / 30, function()
    local step = (1 / 30) / FADE
    button.opacity = math.max(0, math.min(1, button.opacity + (button.shown and step or -step)))
    if button.opacity == (button.shown and 1 or 0) then fade_timer:kill() end
    draw()
end)
fade_timer:kill()

local skip

local function over_button(pos)
    local b = button.box
    return button.shown and b ~= nil and pos ~= nil and pos.hover
        and pos.x >= b.x0 and pos.x <= b.x1 and pos.y >= b.y0 and pos.y <= b.y1
end

local function release_click()
    mp.remove_key_binding("oped-click")
    mp.remove_key_binding("oped-double-click")
end

local function set_hover(hover)
    if hover == button.hover then return end
    button.hover = hover
    if hover then
        -- Taken only while the cursor is on the button, so that other uses of the
        -- left button keep working everywhere else.
        mp.add_forced_key_binding("MBTN_LEFT", "oped-click", function(event)
            if event.event == "down" then
                button.pressed = true
            elseif event.event == "up" then
                -- Asked for again, because a drag ends the click before on_mouse runs.
                local clicked = button.pressed and over_button(mp.get_property_native("mouse-pos"))
                button.pressed = false
                if not button.hover then release_click() end
                if clicked then skip() end
            elseif event.event == "press" then
                skip()
            end
        end, { complex = true })
        mp.add_forced_key_binding("MBTN_LEFT_DBL", "oped-double-click", function() end)
    elseif not button.pressed then
        release_click()
    end
    draw()
end

local hide_timer

local function set_shown(shown)
    if shown ~= button.shown then
        button.shown = shown
        if shown then layout() end
        fade_timer:resume()
    end
    if not shown then set_hover(false) end
end

hide_timer = mp.add_timeout(o.button_time, function()
    -- A cursor on its way to a click keeps the button, one that lies there does not.
    if button.hover and button.moved then
        button.moved = false
        hide_timer:resume()
    else
        trace("button hidden")
        set_shown(false)
    end
end)
hide_timer:kill()

local mouse
local function on_mouse(_, pos)
    if not pos then return end
    button.moved = button.moved or pos.x ~= mouse.x or pos.y ~= mouse.y
    mouse = pos
    set_hover(over_button(pos))
end

local function on_resize()
    layout()
    draw()
end

-- Sections -------------------------------------------------------------------

skip = function()
    local section = active
    if not section then return end
    trace("skipping %s from %.2f s", section.kind, mp.get_property_number("time-pos", 0))
    if section.stop < file.duration - 0.5 then
        mp.commandv("seek", section.stop, "absolute+exact")
    elseif mp.get_property_number("playlist-pos-1", 0) < mp.get_property_number("playlist-count", 0) then
        mp.commandv("playlist-next")
    else
        mp.commandv("seek", 100, "absolute-percent+exact")
    end
end

local function leave()
    if not active then return end
    trace("left %s", active.kind)
    active = nil
    hide_timer:kill()
    mp.unobserve_property(on_mouse)
    mp.unobserve_property(on_resize)
    mp.remove_key_binding("oped-skip-key")
    set_shown(false)
end

local function enter(section)
    leave()
    active = section
    trace("in %s, %.2f to %.2f s", section.kind, section.start, section.stop)
    if AUTO_SKIP[section.kind] and not section.skipped then
        section.skipped = true -- once, so that going back to watch it works
        mp.osd_message((LABEL[section.kind]:gsub("Skip", "Skipped")))
        skip()
        return
    end
    -- Not forced: menus and the console keep their keys.
    if o.skip_key ~= "" then mp.add_key_binding(o.skip_key, "oped-skip-key", skip) end
    if o.button then
        mouse = mp.get_property_native("mouse-pos") or {}
        button.moved = false
        mp.observe_property("osd-dimensions", "native", on_resize)
        mp.observe_property("user-data/osc/margins", "native", on_resize)
        mp.observe_property("mouse-pos", "native", on_mouse)
        set_shown(true)
        hide_timer:resume()
    end
end

-- Every section starts and ends at a chapter, so watching the chapter is enough.
local function update()
    local time = file and mp.get_property_number("time-pos")
    if not time then return end
    local now
    -- Found sections come last and win over a chapter around them, such as credits.
    for _, section in ipairs(file.sections) do
        if time >= section.start - 0.1 and time < section.stop - 0.1 then now = section end
    end
    if now ~= active then
        if now then enter(now) else leave() end
    end
end

-- Files ----------------------------------------------------------------------

local function apply(reply)
    for kind in pairs(TITLE) do
        local found = reply[kind]
        if found ~= nil then file.missing[kind] = nil end
        if found then
            local section = { kind = kind, start = found.start, stop = found.stop }
            add_chapters(section)
            file.sections[#file.sections + 1] = section
        end
    end
    update()
end

local function analyze()
    if job or not file or not file.path or not file.playing then return end
    local late = mp.get_property_number("time-pos", 0) > file.duration / 2
    local first, second = "op", "ed"
    if late then first, second = second, first end
    local kind = file.missing[first] and first or file.missing[second] and second
    if kind then
        run(kind, function(reply)
            file.missing[kind] = nil
            if reply.error then msg.warn(reply.error) end
            apply(reply)
            analyze()
        end)
    elseif not file.prepared then
        file.prepared = true
        run("prepare", function() end)
    end
end

local function local_path()
    local path = mp.get_property("path", "")
    if path:match("^file://") then
        path = path:gsub("^file://", ""):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
        if windows then path = path:gsub("^/", "") end
    elseif path:match("^%a[%w+.-]+://") or mp.get_property_native("demuxer-via-network") then
        return nil
    end
    path = utils.join_path(mp.get_property("working-directory", ""), path)
    local info = utils.file_info(path)
    return info and info.is_file and path or nil
end

mp.register_event("file-loaded", function()
    local duration = mp.get_property_number("duration", 0)
    if duration <= 0 then return end
    file = { duration = duration, sections = {}, missing = { op = true, ed = true } }
    local complete
    file.sections, complete = named_sections()
    for _, section in ipairs(file.sections) do
        trace("named chapter for %s, %.2f to %.2f s", section.kind, section.start, section.stop)
    end
    update()
    if complete then
        trace("not listening: the file names its OP or ED")
        return
    end
    local path = local_path()
    local audio = mp.get_property_native("current-tracks/audio")
    if not path or not audio or duration < MIN_DURATION or duration > MAX_DURATION then
        trace("not listening: %s", not path and "not a local file" or not audio and "no audio"
            or ("%.0f s is not the length of an episode"):format(duration))
        return
    end
    if not audio.external then file.audio_id = audio.id end
    file.language = audio.lang
    file.path = path
    -- Loaded this late because playback waits for scripts to load.
    require("cache").open(cache)
    local detect = require "detect"
    detect.setup(file.audio_id, file.language)
    local known = {}
    for kind in pairs(file.missing) do known[kind] = detect.cached(path, kind) end
    trace("cached: " .. utils.format_json(known))
    apply(known)
    analyze()
end)

-- The first frame is on screen: now the disk and the CPU can be shared.
mp.register_event("playback-restart", function()
    if file and not file.playing then
        file.playing = true
        analyze()
    end
end)

mp.register_event("end-file", function()
    leave()
    file = nil
    if job then
        mp.abort_async_command(job)
        job = nil
    end
end)

mp.observe_property("chapter", "number", update)
mp.add_key_binding(nil, "skip", function() skip() end)
