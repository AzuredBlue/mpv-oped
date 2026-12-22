-- Reads what Matroska files say about themselves: tracks, and the index at the end with
-- the places to seek to. That is some kilobytes, whatever the size of the file.

local M = {}

-- Everything in front of the first cluster fits in here, apart from attachments.
local HEAD = 65536
local SEGMENT, SEEK_HEAD, SEEK, SEEK_ID, SEEK_POSITION = 0x18538067, 0x114D9B74, 0x4DBB, 0x53AB, 0x53AC
local INFO, TIMESTAMP_SCALE, TRACKS, TRACK = 0x1549A966, 0x2AD7B1, 0x1654AE6B, 0xAE
local FIELDS = {
    [0xD7] = "number", [0x83] = "type", [0x55AA] = "forced", [0x86] = "codec", [0x536E] = "name",
    [0x6D80] = "encoded",
}
local TEXT = { codec = true, name = true, encoded = true }
local CUES, CUE, CUE_TIME, CUE_PLACE = 0x1C53BB6B, 0xBB, 0xB3, 0xB7
local CUE_TRACK, CUE_CLUSTER, CUE_BLOCK, CUE_DURATION = 0xF7, 0xF1, 0xF0, 0xB2
local BLOCK_GROUP, BLOCK, SIMPLE_BLOCK = 0xA0, 0xA1, 0xA3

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
    file:seek("set", at + from - 1)
    return file:read(size)
end

-- { tracks =, scale = seconds per tick, start = of the positions in the index, index = } or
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

    local places, scale, tracks = {}, 1000000, nil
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
    return index and { tracks = tracks, scale = scale / 1e9, start = at - 1, index = index }
end

-- Calls `found(time, cluster, block, duration)` for all entries of a track in the index.
function M.entries(info, track, found)
    local index = info.index
    each(index, 1, #index, function(id, from, to)
        if id ~= CUE then return end
        local time
        each(index, from, to, function(id, from, to)
            if id == CUE_TIME then time = unsigned(index, from, to) * info.scale end
            if id ~= CUE_PLACE or not time then return end
            local number, cluster, block, duration
            each(index, from, to, function(id, from, to)
                if id == CUE_TRACK then number = unsigned(index, from, to) end
                if id == CUE_CLUSTER then cluster = unsigned(index, from, to) end
                if id == CUE_BLOCK then block = unsigned(index, from, to) end
                if id == CUE_DURATION then duration = unsigned(index, from, to) * info.scale end
            end)
            if number == track and cluster then found(time, cluster, block, duration) end
        end)
    end)
end

-- The first bytes of the content of a block.
function M.block(file, info, cluster, block)
    local function head(at)
        file:seek("set", at)
        return file:read(200) or ""
    end
    local data = head(info.start + cluster)
    local _, at = number(data, 1, true)
    _, at = number(data, at)
    data = head(info.start + cluster + at - 1 + block)
    local id, size
    id, at = number(data, 1, true)
    size, at = number(data, at)
    while id ~= BLOCK and id ~= SIMPLE_BLOCK do
        if id ~= BLOCK_GROUP then at = at + size end
        id, at = number(data, at, true)
        size, at = number(data, at)
    end
    local last = at + size - 1
    _, at = number(data, at) -- the track, then two bytes of time and one of flags
    return data:sub(at + 3, last)
end

return M
