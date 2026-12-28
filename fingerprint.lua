-- Chromaprint's default fingerprint (algorithm 2), computed as audio arrives.
--
-- 11025 Hz mono in, one 32-bit value per 1365 samples (0.124 s) out. Every value
-- summarises 16 overlapping FFT frames, about 2.2 s of audio.

local bit = bit or bit32 or require "bit"
local floor, sqrt, log, byte = math.floor, math.sqrt, math.log, string.byte

local M = {}

M.RATE = 11025
local FRAME = 4096
-- Samples between two values.
M.HOP = floor(FRAME / 3)
-- Smoothed rows per value.
local SPAN = 16
-- Samples of audio one value needs. Smoothing takes four more frames.
M.CONTEXT = M.HOP * (SPAN + 3) + FRAME

local HOP = M.HOP
local BANDS = 12

-- Filter shape, first band, height, width, and quantizer thresholds.
local CLASSIFIERS = {
    { 0,  4, 3, 15,  1.98215,    2.35817,    2.63523 },
    { 4,  4, 6, 15, -1.03809,   -0.651211,  -0.282167 },
    { 1,  0, 4, 16, -0.298702,   0.119262,   0.558497 },
    { 3,  8, 2, 12, -0.105439,   0.0153946,  0.135898 },
    { 3,  4, 4,  8, -0.142891,   0.0258736,  0.200632 },
    { 4,  0, 3,  5, -0.826319,  -0.590612,  -0.368214 },
    { 1,  2, 2,  9, -0.557409,  -0.233035,   0.0534525 },
    { 2,  7, 3,  4, -0.0646826,  0.00620476, 0.0784847 },
    { 2,  6, 2, 16, -0.192387,  -0.029699,   0.215855 },
    { 2,  1, 3,  2, -0.0397818, -0.00568076, 0.0292026 },
    { 5, 10, 1, 15, -0.53823,   -0.369934,  -0.190235 },
    { 3,  6, 2, 10, -0.124877,   0.0296483,  0.139239 },
    { 2,  1, 1, 14, -0.101475,   0.0225617,  0.231971 },
    { 3,  5, 6,  4, -0.0799915, -0.00729616, 0.063262 },
    { 1,  9, 2, 12, -0.272556,   0.019424,   0.302559 },
    { 3,  4, 2, 14, -0.164292,  -0.0321188,  0.0846339 },
}
local GRAY = { [0] = 0, 1, 3, 2 }

-- Tables for a real FFT of FRAME samples through a complex one of half the size.
local N = FRAME / 2
local window, source, twiddle_re, twiddle_im, split_re, split_im = {}, {}, {}, {}, {}, {}
for i = 0, FRAME - 1 do
    window[i + 1] = (0.54 - 0.46 * math.cos(i * 2 * math.pi / (FRAME - 1))) / 32767
end
for i = 0, N - 1 do
    local reversed, rest = 0, i
    for _ = 1, 11 do
        reversed = reversed * 2 + rest % 2
        rest = floor(rest / 2)
    end
    source[i + 1] = 2 * reversed + 1
end
do
    local half = 1
    while half < N do
        for k = 0, half - 1 do -- the stage with this half size starts at `half`
            twiddle_re[half + k] = math.cos(-math.pi * k / half)
            twiddle_im[half + k] = math.sin(-math.pi * k / half)
        end
        half = half * 2
    end
    for k = 0, N do
        split_re[k + 1] = math.cos(-math.pi * k / N)
        split_im[k + 1] = math.sin(-math.pi * k / N)
    end
end

-- Which chroma band each FFT bin belongs to, for the bins in range.
local function bin(hz) return floor(FRAME * hz / M.RATE + 0.5) end
local FIRST_BIN, LAST_BIN = bin(28), bin(3520) - 1
local band_of = {}
for i = FIRST_BIN, LAST_BIN do
    local octave = log(i * M.RATE / FRAME / (440 / 16)) / log(2)
    band_of[i] = floor(BANDS * (octave - floor(octave))) + 1
end

local re, im = {}, {}
for i = 1, N do re[i], im[i] = 0, 0 end

-- Energy per band of the FRAME samples after `at`.
local function chroma_row(samples, at)
    for i = 1, N do
        local s = source[i]
        re[i] = samples[at + s] * window[s]
        im[i] = samples[at + s + 1] * window[s + 1]
    end
    -- The first two stages have trivial factors.
    for i = 1, N, 4 do
        local r0, r1, r2, r3 = re[i], re[i + 1], re[i + 2], re[i + 3]
        local i0, i1, i2, i3 = im[i], im[i + 1], im[i + 2], im[i + 3]
        local ar, ai, br, bi = r0 + r1, i0 + i1, r0 - r1, i0 - i1
        local cr, ci, dr, di = r2 + r3, i2 + i3, r2 - r3, i2 - i3
        re[i], im[i], re[i + 2], im[i + 2] = ar + cr, ai + ci, ar - cr, ai - ci
        re[i + 1], im[i + 1], re[i + 3], im[i + 3] = br + di, bi - dr, br - di, bi + dr
    end
    -- Fuse adjacent radix-2 stages, keeping the intermediate sums in
    -- registers. The two butterflies in the first stage use the same root.
    local half = 4
    while half < N / 2 do
        for base = 1, N, 4 * half do
            for k = 0, half - 1 do
                local a, b = base + k, base + k + half
                local c, d = a + 2 * half, b + 2 * half
                local wr, wi = twiddle_re[half + k], twiddle_im[half + k]
                local br, bi = re[b] * wr - im[b] * wi, re[b] * wi + im[b] * wr
                local dr, di = re[d] * wr - im[d] * wi, re[d] * wi + im[d] * wr
                local ar, ai, cr, ci = re[a], im[a], re[c], im[c]
                local r, m = cr + dr, ci + di
                wr, wi = twiddle_re[2 * half + k], twiddle_im[2 * half + k]
                local tr, ti = r * wr - m * wi, r * wi + m * wr
                re[a], im[a] = ar + br + tr, ai + bi + ti
                re[c], im[c] = ar + br - tr, ai + bi - ti
                r, m = cr - dr, ci - di
                wr, wi = twiddle_re[3 * half + k], twiddle_im[3 * half + k]
                tr, ti = r * wr - m * wi, r * wi + m * wr
                re[b], im[b] = ar - br + tr, ai - bi + ti
                re[d], im[d] = ar - br - tr, ai - bi - ti
            end
        end
        half = half * 4
    end
    -- Eleven stages leave one final pair of half-size transforms.
    for i = 1, half do
        local j = i + half
        local wr, wi = twiddle_re[j - 1], twiddle_im[j - 1]
        local tr, ti = re[j] * wr - im[j] * wi, re[j] * wi + im[j] * wr
        re[j], im[j] = re[i] - tr, im[i] - ti
        re[i], im[i] = re[i] + tr, im[i] + ti
    end
    local row = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
    for k = FIRST_BIN, LAST_BIN do
        local a, b = k + 1, N - k + 1
        local er, ei = re[a] + re[b], im[a] - im[b]
        local odd_re, odd_im = im[a] + im[b], re[b] - re[a]
        local wr, wi = split_re[a], split_im[a]
        local x, y = er + odd_re * wr - odd_im * wi, ei + odd_re * wi + odd_im * wr
        local band = band_of[k]
        row[band] = row[band] + 0.25 * (x * x + y * y)
    end
    return row
end

-- One value from a summed-area table of SPAN + 1 rows, `first` being the oldest.
local function value_of(sums, first)
    local function area(x1, y1, x2, y2)
        local a, b = sums[first + x1], sums[first + x2]
        return b[y2 + 1] - a[y2 + 1] - b[y1 + 1] + a[y1 + 1]
    end
    local value = 0
    for i = 1, #CLASSIFIERS do
        local c = CLASSIFIERS[i]
        local shape, y, h, w = c[1], c[2], c[3], c[4]
        local top, all = y + h, area(0, y, w, y + h)
        local a
        if shape == 0 then
            a = all
        elseif shape == 1 then
            a = area(0, y + floor(h / 2), w, top)
        elseif shape == 2 then
            a = area(floor(w / 2), y, w, top)
        elseif shape == 3 then
            a = area(0, y + floor(h / 2), floor(w / 2), top) + area(floor(w / 2), y, w, y + floor(h / 2))
        elseif shape == 4 then
            a = area(0, y + floor(h / 3), w, y + 2 * floor(h / 3))
        else
            a = area(floor(w / 3), y, 2 * floor(w / 3), top)
        end
        local b = shape == 0 and 0 or all - a
        local x = log((1 + a) / (1 + b))
        local level = x < c[5] and 0 or x < c[6] and 1 or x < c[7] and 2 or 3
        value = value * 4 + GRAY[level]
    end
    return bit.band(value, 0xffffffff)
end

local Fingerprinter = {}
Fingerprinter.__index = Fingerprinter

-- `items` receives the values, `loud` the loudness in dB of every `loud_hop` samples.
function M.new(items, loud, loud_hop)
    return setmetatable({
        items = items, loud = loud, loud_hop = loud_hop,
        samples = {}, count = 0, measured = 0,
        rows = {},
        sums = { { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
    }, Fingerprinter)
end

local function unpack_samples(data, samples, count)
    for i = 1, #data - 7, 8 do
        local a, b, c, d, e, f, g, h = byte(data, i, i + 7)
        b, d, f, h = b * 256 + a, d * 256 + c, f * 256 + e, h * 256 + g
        samples[count + 1] = b < 32768 and b or b - 65536
        samples[count + 2] = d < 32768 and d or d - 65536
        samples[count + 3] = f < 32768 and f or f - 65536
        samples[count + 4] = h < 32768 and h or h - 65536
        count = count + 4
    end
    for i = #data - #data % 8 + 1, #data - 1, 2 do
        local a, b = byte(data, i, i + 1)
        b = b * 256 + a
        count = count + 1
        samples[count] = b < 32768 and b or b - 65536
    end
    return count
end

local function decibels(samples, from, count)
    local energy = 0
    for i = from + 1, from + count do energy = energy + samples[i] * samples[i] end
    return floor(20 * log(1 + sqrt(energy / count)) / log(10))
end

-- Adds whole 16-bit little-endian samples.
function Fingerprinter:push(data)
    local samples = self.samples
    local count = unpack_samples(data, samples, self.count)
    local loud, loud_hop, measured = self.loud, self.loud_hop, self.measured
    while measured + loud_hop <= count do
        loud[#loud + 1] = decibels(samples, measured, loud_hop)
        measured = measured + loud_hop
    end
    local at = 0
    while at + FRAME <= count do
        self:add_row(chroma_row(samples, at))
        at = at + HOP
    end
    for i = 1, count - at do samples[i] = samples[at + i] end
    self.count, self.measured = count - at, measured - at
end

function Fingerprinter:add_row(row)
    local rows, sums = self.rows, self.sums
    rows[#rows + 1] = row
    if #rows < 5 then return end
    local a, b, c, d, e = rows[1], rows[2], rows[3], rows[4], rows[5]
    local smooth, norm = {}, 0
    for i = 1, BANDS do
        local v = 0.25 * (a[i] + e[i]) + 0.75 * (b[i] + d[i]) + c[i]
        smooth[i] = v
        norm = norm + v * v
    end
    table.remove(rows, 1)
    norm = sqrt(norm)
    local above, line, left = sums[#sums], { 0 }, 0
    for i = 1, BANDS do
        left = left + (norm < 0.01 and 0 or smooth[i] / norm)
        line[i + 1] = above[i + 1] + left
    end
    sums[#sums + 1] = line
    if #sums > SPAN then
        self.items[#self.items + 1] = value_of(sums, 1)
        table.remove(sums, 1)
    end
end

return M
