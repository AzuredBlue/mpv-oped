-- Runs instead of the player part when main.lua starts a second mpv without a window
-- to do the listening. Does one job, prints the result as JSON and quits.
--
-- Script options: job (op, ed or prepare), file, cache, and the audio track as aid
-- and lang.

local mp = require "mp"
local utils = require "mp.utils"

local function option(name) return mp.get_property_native("script-opts")["mpv-oped-" .. name] end

-- Windows only gives a lower disk priority to those who ask. main.lua takes care of
-- it elsewhere, and of the CPU everywhere.
local function lower_disk_priority()
    local ffi = require "ffi"
    ffi.cdef "long NtSetInformationProcess(void *process, int class, const void *info, unsigned long size);"
    local level = ffi.new("unsigned long[1]", option("job") == "prepare" and 0 or 1)
    ffi.load("ntdll").NtSetInformationProcess(ffi.cast("void *", -1), 33, level, 4)
end

local function work()
    local cache, decode, detect = require "cache", require "decode", require "detect"
    local show = require "show"
    cache.open(option("cache"))
    cache.create()
    decode.setup()
    detect.setup(tonumber(option("aid")), option("lang"))

    local job, path = option("job"), option("file")
    if job == "prepare" then
        cache.prune()
        detect.hurry = false
        detect.keep(path)
        path = show.next(path)
        if path then
            detect.find(path, "op")
            detect.find(path, "ed")
        end
        return { prepared = path or false }
    end
    local section, how, decoded = detect.find(path, job)
    if section == nil then return { error = how } end
    return { [job] = section, how = how, decoded = decoded }
end

-- What detect.lua reports on the way, shown by main.lua.
local trace = {}
require("detect").trace = function(text, ...)
    trace[#trace + 1] = ("%5.2f s  "):format(mp.get_time()) .. text:format(...)
end

if mp.get_property("platform") == "windows" then pcall(lower_disk_priority) end
local ok, result = xpcall(work, debug.traceback)
result = ok and result or { error = result }
result.trace = trace
io.stdout:write((utils.format_json(result)), "\n")
io.stdout:flush()
mp.commandv("quit")
