-- Reads what Matroska files say about themselves: tracks, and the index at the end with
-- the places to seek to. That is some kilobytes, whatever the size of the file.

local floor = math.floor

local M = {}

-- Everything in front of the first cluster fits in here, apart from attachments.
local HEAD = 65536
local SEGMENT, SEEK_HEAD, SEEK, SEEK_ID, SEEK_POSITION = 0x18538067, 0x114D9B74, 0x4DBB, 0x53AB, 0x53AC
local INFO, TIMESTAMP_SCALE, DURATION, TRACKS, TRACK = 0x1549A966, 0x2AD7B1, 0x4489, 0x1654AE6B, 0xAE
local FIELDS = {
    [0xD7] = "number", [0x83] = "type", [0x55AA] = "forced", [0x86] = "codec", [0x536E] = "name",
    [0x6D80] = "encoded",
}
local TEXT = { codec = true, name = true, encoded = true }
local CUES, CUE, CUE_TIME, CUE_PLACE = 0x1C53BB6B, 0xBB, 0xB3, 0xB7
local CUE_TRACK, CUE_CLUSTER, CUE_BLOCK, CUE_DURATION = 0xF7, 0xF1, 0xF0, 0xB2
local BLOCK_GROUP, BLOCK, SIMPLE_BLOCK = 0xA0, 0xA1, 0xA3
local CLUSTER, CLUSTER_TIME = 0x1F43B675, 0xE7

M.VIDEO, M.SUBTITLES = 1, 17

-- A number of variable length at `at`, and where it ends. Ids keep their length bits.
local function number(data, at, id)
    local value = data:byte(at)
    if not value or value == 0 then error("damaged") end
    local length, bit = 1, 128
    while value < bit do length, bit = length + 1, bit / 2 end
    if not id then value = value - bit end
    for i = at + 1, at + length - 1 do value = value * 256 + (data:byte(i) or error("cut off")) end
    return value, at + length
end

local function unsigned(data, from, to)
    local value = 0
    for i = from, to do value = value * 256 + data:byte(i) end
    return value
end

-- A floating point number of 4 or 8 bytes, positive and not a special one.
local function float(data, from, to)
    local first, second = data:byte(from, from + 1)
    local wide = to - from == 7
    local exponent = wide and first % 128 * 16 + floor(second / 16) or first % 128 * 2 + floor(second / 128)
    local value = wide and second % 16 or second % 128
    for i = from + 2, to do value = value * 256 + data:byte(i) end
    return wide and (1 + value / 2 ^ 52) * 2 ^ (exponent - 1023) or (1 + value / 2 ^ 23) * 2 ^ (exponent - 127)
end

-- Calls `found(id, first, last)` for the elements in data[from..to] that are complete.
local function each(data, from, to, found)
    while from < to do
        local id, size
        id, from = number(data, from, true)
        size, from = number(data, from)
        if from + size - 1 > #data then return end
        found(id, from, from + size - 1)
        from = from + size
    end
end

-- One whole element, wherever it is.
local function fetch(file, at)
    if not at or not file:seek("set", at) then return nil end
    local head = file:read(12) or ""
    local _, from = number(head, 1, true)
    local size
    size, from = number(head, from)
    -- Never allocate an unbounded buffer for a damaged or unknown size.
    -- Only track headers and cues are fetched here.
    if size > 16 * 1024 * 1024 or not file:seek("set", at + from - 1) then return nil end
    local data = file:read(size)
    if data and #data == size then return data end
end

-- { tracks =, duration =, scale = seconds per tick, start = of the positions in the index, index = } or
-- nil. Raises an error for damaged files.
function M.open(file)
    local data = file:read(HEAD) or ""
    local _, at = number(data, 1, true)
    local size
    size, at = number(data, at)
    local id
    id, at = number(data, at + size, true)
    if id ~= SEGMENT then return nil end
    _, at = number(data, at)

    local places, scale, tracks, duration = {}, 1000000, nil, nil
    local function read_tracks(data, from, to)
        tracks = {}
        each(data, from, to, function(id, from, to)
            if id ~= TRACK then return end
            local track = {}
            each(data, from, to, function(id, from, to)
                local field = FIELDS[id]
                if field then track[field] = TEXT[field] and data:sub(from, to) or unsigned(data, from, to) end
            end)
            tracks[#tracks + 1] = track
        end)
    end
    each(data, at, #data, function(id, from, to)
        if id == SEEK_HEAD then
            each(data, from, to, function(id, from, to)
                if id ~= SEEK then return end
                local target, place
                each(data, from, to, function(id, from, to)
                    if id == SEEK_ID then target = unsigned(data, from, to) end
                    if id == SEEK_POSITION then place = unsigned(data, from, to) end
                end)
                if target and place then places[target] = at - 1 + place end
            end)
        elseif id == INFO then
            each(data, from, to, function(id, from, to)
                if id == TIMESTAMP_SCALE then scale = unsigned(data, from, to) end
                if id == DURATION then duration = float(data, from, to) end
            end)
        elseif id == TRACKS then
            read_tracks(data, from, to)
        end
    end)
    if not tracks then
        local data = fetch(file, places[TRACKS])
        if not data then return nil end
        read_tracks(data, 1, #data)
    end
    local index = fetch(file, places[CUES])
    return index and {
        tracks = tracks, duration = duration and duration * scale / 1e9, scale = scale / 1e9, start = at - 1, index = index,
    }
end

-- The entries of a track in the index: a list of { time =, cluster =, block =, duration = }. All
-- tracks are sorted out at once, as a file can have dozens of subtitles, and kept for the next
-- time that the file is opened.
local sorted_out = {}
function M.entries(info, track)
    info.entries = info.entries or sorted_out[info.index]
    if not info.entries then
        local index, scale, all = info.index, info.scale, {}
        local at, last, time, entry = 1, #info.index, nil, nil
        while at < last do
            local id, size
            id, at = number(index, at, true)
            size, at = number(index, at)
            -- What is inside of these two follows them right away.
            if id == CUE then
                time = nil
            elseif id == CUE_PLACE then
                entry = { time = time }
            else
                if at + size - 1 > last then break end
                if id == CUE_TIME then
                    time = unsigned(index, at, at + size - 1) * scale
                elseif id == CUE_TRACK then
                    local number = unsigned(index, at, at + size - 1)
                    all[number] = all[number] or {}
                    all[number][#all[number] + 1] = entry
                elseif id == CUE_CLUSTER then
                    entry.cluster = unsigned(index, at, at + size - 1)
                elseif id == CUE_BLOCK then
                    entry.block = unsigned(index, at, at + size - 1)
                elseif id == CUE_DURATION then
                    entry.duration = unsigned(index, at, at + size - 1) * scale
                end
                at = at + size
            end
        end
        info.entries, sorted_out[info.index] = all, all
    end
    return info.entries[track] or {}
end

-- Whether the frame at `at` is a whole picture that needs no others, for H.264 and H.265. Files
-- only call some of them keyframes.
local function is_whole(file, at, last, codec)
    local avc = codec == "V_MPEG4/ISO/AVC"
    while (avc or codec == "V_MPEGH/ISO/HEVC") and at < last do
        file:seek("set", at)
        local data = file:read(6)
        if not data or #data < 6 then break end
        local kind, slice = data:byte(5, 6)
        if avc then
            kind = kind % 32
            -- The slice starts with the block 0, so the next bits are the type: 7 or 2.
            if kind == 1 or kind == 5 then return slice == 0x88 or floor(slice / 16) == 0xB end
        else
            kind = floor(kind / 2) % 64
            if kind < 32 then return kind >= 16 and kind < 24 end
        end
        at = at + 4 + unsigned(data, 1, 4)
    end
    return false
end

-- The times of the whole pictures of a video track between two times.
function M.whole(file, info, track, from, to)
    local out, place, base = {}, nil, 0
    for _, entry in ipairs(M.entries(info, track.number)) do
        if place and entry.time > from then break end
        place = entry.cluster
    end
    local at = place and info.start + place
    while at do
        file:seek("set", at)
        local data = file:read(24)
        if not data or #data < 24 then break end
        local id, size, inside
        id, inside = number(data, 1, true)
        size, inside = number(data, inside)
        -- What is inside of these two follows them right away.
        if id == CLUSTER or id == BLOCK_GROUP then
            at = at + inside - 1
        else
            if id == CLUSTER_TIME then
                base = unsigned(data, inside, inside + size - 1)
            elseif id == BLOCK or id == SIMPLE_BLOCK then
                local number, rest = number(data, inside)
                if number == track.number then
                    local offset = unsigned(data, rest, rest + 1)
                    local time = (base + (offset < 32768 and offset or offset - 65536)) * info.scale
                    -- Frames are not in the order of their times, but nearly.
                    if time > to + 0.5 then break end
                    if time >= from and time <= to and is_whole(file, at + rest + 2, at + inside - 1 + size, track.codec) then
                        out[#out + 1] = time
                    end
                end
            end
            at = at + inside - 1 + size
        end
    end
    table.sort(out)
    return out
end

-- The first bytes of the content of a block of `track`, which starts `block` bytes after the
-- head of its cluster.
function M.block(file, info, track, cluster, block)
    file:seek("set", info.start + cluster + block + 5)
    local data = file:read(208) or ""
    local function content(at)
        local id, size
        id, at = number(data, at, true)
        size, at = number(data, at)
        while id ~= BLOCK and id ~= SIMPLE_BLOCK do
            if id ~= BLOCK_GROUP then at = at + size end
            id, at = number(data, at, true)
            size, at = number(data, at)
        end
        local last = at + size - 1
        local belongs
        belongs, at = number(data, at)
        -- Two bytes of time and one of flags follow.
        return belongs == track and data:sub(at + 3, last)
    end
    -- The head has 5 to 12 bytes. Looking for the block saves a seek to find out.
    for at = 1, 8 do
        local id = data:byte(at)
        if id == BLOCK_GROUP or id == SIMPLE_BLOCK then
            local ok, text = pcall(content, at)
            if ok and text then return text end
        end
    end
    error("no such block")
end

return M
