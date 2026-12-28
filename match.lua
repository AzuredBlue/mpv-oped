-- Finds stretches of audio shared by two fingerprints.
--
-- Two episodes line up at one of (n + m) alignments. Each alignment is first
-- probed at sparse blocks, which rejects almost all of them, and only the rest are
-- scored value by value. Positions count from 0, like offsets.

local bit = bit or bit32 or require "bit"
local bxor, band, rshift = bit.bxor, bit.band, bit.rshift
local min, max = math.min, math.max

local M = {}

-- Fingerprint of digital silence. It matches any other silence, so it never counts
-- for or against anything.
M.SILENCE = 627964279

-- Values that differ by fewer bits than this count towards a match. Shared audio
-- differs by 1-3 bits out of 32, unrelated audio by about 15.
local NEUTRAL = 8
local PROBE, STRIDE = 16, 64
-- Bit errors a probe may have, for a stretch that may be partly covered by speech.
local PROBE_MAX = 7 * PROBE
-- Shorter stretches than this are not looked for (two whole probes).
local MIN_ITEMS = 2 * STRIDE + PROBE
-- A stretch ends for good once it has lost this much, so a few seconds of speech
-- over the music do not split it but a longer interruption does.
local DROP = 40 * NEUTRAL

local ones = { [0] = 0 }
for i = 1, 65535 do ones[i] = ones[(i - i % 2) / 2] + i % 2 end

-- Differing bits of `count` values after the offsets i and j.
local function errors(a, i, b, j, count)
    local sum = 0
    for k = 1, count do
        local x = bxor(a[i + k], b[j + k])
        sum = sum + ones[band(x, 0xffff)] + ones[rshift(x, 16)]
    end
    return sum
end
M.errors = errors

local function probe(a, i, b, j, length, start)
    for at = start, length - PROBE, STRIDE do
        -- Half a probe settles most of them.
        local sum = errors(a, i + at, b, j + at, PROBE / 2)
        if sum <= PROBE_MAX then
            sum = sum + errors(a, i + at + PROBE / 2, b, j + at + PROBE / 2, PROBE / 2)
            if sum <= PROBE_MAX then return true end
        end
    end
    return false
end

-- Adds the best-scoring stretches on one alignment.
local function score(a, i, b, j, length, least, out)
    local sum, best, first, last = 0, 0, 0, 0
    local function close()
        if best > 0 and last - first >= least then
            out[#out + 1] = { a = i + first, b = j + first, len = last - first, score = best }
        end
    end
    for k = 1, length do
        local x, y = a[i + k], b[j + k]
        if x ~= M.SILENCE or y ~= M.SILENCE then
            x = bxor(x, y)
            sum = sum + NEUTRAL - ones[band(x, 0xffff)] - ones[rshift(x, 16)]
        end
        if sum > best then best, last = sum, k end
        if sum <= 0 or sum < best - DROP then
            close()
            sum, best, first, last = 0, 0, k, k
        end
    end
    close()
end

-- All shared stretches of at least `least` values, best first: { a =, b =, len =,
-- score = }. Those overlapping a better one in `a` are left out. With `from`, only
-- the part of `a` after that offset is compared.
function M.runs(a, b, least, from, probes)
    least = max(least or 0, MIN_ITEMS)
    from = from or 0
    local n, m = #a - from, #b
    if n < least or m < least then return {} end
    local found = {}
    -- While b grows, a rejected alignment only needs its new probes.
    -- The starting offsets are independent of m. An alignment that was
    -- too short to test last time still needs every probe.
    local checked = probes and probes.checked or 0
    for shift = 0, n - least + m - least do
        -- Walk from "a late in b" to "b late in a".
        local i, j = max(n - least - shift, 0), max(shift - (n - least), 0)
        local length = min(n - i, m - j)
        local start = checked - j >= least and (math.floor((checked - j - PROBE) / STRIDE) + 1) * STRIDE or 0
        if probes and probes[shift] or probe(a, from + i, b, j, length, start) then
            if probes then probes[shift] = true end
            score(a, from + i, b, j, length, least, found)
        end
    end
    if probes then probes.checked = m end
    table.sort(found, function(x, y)
        if x.score ~= y.score then return x.score > y.score end
        return x.a < y.a
    end)
    local kept = {}
    for _, run in ipairs(found) do
        local free = true
        for _, other in ipairs(kept) do
            if run.a + run.len > other.a and other.a + other.len > run.a then free = false end
        end
        if free then kept[#kept + 1] = run end
    end
    return kept
end

return M
