-- Works out which show and episode a file is, and which files are its siblings.

local utils = require "mp.utils"

local M = {}

local EXTENSIONS = {}
for ext in ("mkv mp4 m4v avi mov webm ts m2ts ogm wmv"):gmatch("%S+") do EXTENSIONS[ext] = true end

-- Letters and digits. Every byte of a non-ASCII character counts as a letter.
local WORD = "[%w\128-\255]"

local function blank(group) return (" "):rep(#group) end

-- Lower-case words separated by single spaces.
local function normalize(text)
    return (text:gsub("[^%w\128-\255]+", " "):gsub("^ ", ""):gsub(" $", ""):lower())
end

-- Reads up to `most` digits (and one decimal, as in 06.5) at `at`. Returns the
-- number and the position after it.
local function number(text, at, most)
    local digits = text:match("^%d+", at)
    if not digits or #digits > most then return nil end
    local decimal = text:match("^%.%d", at + #digits)
    if decimal and not text:match("^%d", at + #digits + 2) then digits = digits .. decimal end
    return tonumber(digits), at + #digits
end

-- Skips a version suffix (v2) and says whether the number ends there.
local function number_ends(text, at)
    at = text:match("^[vV]%d*()", at) or at
    return not text:match("^" .. WORD, at)
end

-- Position where the show name ends, the number, and the season if named.
local function find_episode(text)
    local function word_starts(at) return at == 1 or not text:sub(at - 1, at - 1):match(WORD) end
    local function skip_blanks(at) return text:match("^[ _.]*()", at) end

    -- S01E02
    for at in text:gmatch("()[sS]%d") do
        local season, stop = number(text, at + 1, 2)
        if season and word_starts(at) then
            local e = skip_blanks(stop)
            if text:match("^[eE]", e) then
                local n, last = number(text, e + 1, 4)
                if n and number_ends(text, last) then return at, n, math.floor(season) end
            end
        end
    end
    -- E02, Ep 02, Episode 02
    for at, word, stop in text:gmatch("()([eE]%a*)()") do
        word = word:lower()
        if word_starts(at) and (word == "e" or word == "ep" or word == "episode") then
            local n, last = number(text, skip_blanks(stop), 4)
            if n and number_ends(text, last) then return at, n end
        end
    end
    -- "Show - 02"
    for at in text:gmatch("()%-") do
        if at == 1 or text:match("^[ _]", at - 1) then
            local n, last = number(text, skip_blanks(at + 1), 4)
            if n and number_ends(text, last) then return at, n end
        end
    end
    -- "02", "02 - Title", "02. Title"
    local n, last = number(text, skip_blanks(1), 3)
    if n then
        local following = skip_blanks(last)
        if following > #text or text:match("^%-", following) or text:match("^%.", last) then return 1, n end
    end
    -- "Show 02"
    local at, word = text:match("^.*[%s_.]()(%d+%.?%d*[vV]?%d*)[ _.-]*$")
    if at then
        n, last = number(word, 1, 3)
        if n and number_ends(word, last) then return at, n end
    end
end

-- { show = lower-case name with its season, the same for every episode, number = }
function M.parse(path)
    local folder, name = utils.split_path(path)
    local text = name:gsub("%.[^.]*$", ""):gsub("%b[]", blank)
    local cut, episode, season = find_episode((text:gsub("%b()", blank)))
    if not cut then return nil end
    local show = normalize(text:sub(1, cut - 1))
    if show == "" then
        -- Named after the episode only, so the folder has to say which show it is.
        local above, own = utils.split_path((folder:gsub("[/\\]+$", "")))
        local _, parent = utils.split_path((above:gsub("[/\\]+$", "")))
        show = normalize(own)
        for _, generic in ipairs({ "season", "s0", "s1", "specials", "disc", "cour" }) do
            if show:sub(1, #generic) == generic then
                show = normalize(parent) .. " " .. show
                break
            end
        end
    end
    if season then show = show .. " s" .. season end
    return { show = show, number = episode }
end

-- Other episodes of the same show in the same folder, nearest first. Between two
-- equally near ones the later comes first, because it is watched next.
function M.siblings(path, episode)
    local folder = utils.split_path(path)
    local found = {}
    for _, name in ipairs(utils.readdir(folder, "files") or {}) do
        if EXTENSIONS[(name:match("%.([^.]*)$") or ""):lower()] then
            local other = M.parse(utils.join_path(folder, name))
            if other and other.show == episode.show and other.number ~= episode.number then
                found[#found + 1] = { number = other.number, path = utils.join_path(folder, name) }
            end
        end
    end
    table.sort(found, function(a, b)
        local x, y = math.abs(a.number - episode.number), math.abs(b.number - episode.number)
        if x ~= y then return x < y end
        if a.number ~= b.number then return a.number > b.number end
        return a.path > b.path
    end)
    -- Keep one file per episode, the last by name (v2 over v1).
    local kept = {}
    for _, other in ipairs(found) do
        if #kept == 0 or kept[#kept].number ~= other.number then kept[#kept + 1] = other end
    end
    return kept
end

-- The episode after this one.
function M.next(path)
    local episode = M.parse(path)
    for _, other in ipairs(episode and M.siblings(path, episode) or {}) do
        if other.number > episode.number then return other.path end
    end
end

return M
