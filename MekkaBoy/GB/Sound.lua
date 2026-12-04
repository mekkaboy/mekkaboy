-- MekkaBoy sound. An addon cannot make sound, only play sound files, so the
-- sound comes from a "soundtrack pack": every song, sound effect and cry of a
-- game, recorded ahead of time from the game itself by the Workshop (or Tools/soundpack.py).
-- This file watches the running game's own music program and plays the
-- matching recording the moment the game starts a song or a sound.
--
-- Two ways of playing, chosen with /mb sound duck on|off:
--   duck on  - like the console: a cry or fanfare silences the song while it
--              plays. For that the addon borrows the game client's Music
--              channel while the console runs: Music is switched on and its
--              volume follows the Sound Effects slider (so songs and effects
--              keep their Game Boy balance), and is turned to nothing for the
--              length of a cry. Both settings are put back afterwards.
--   duck off - the client's volume settings are not touched. Songs and effects
--              all play as sound effects; a song keeps playing under cries.
-- Either way the world's own music is hushed while the console runs.
--
-- The console's own volume (the wheel on the body, /mb volume). The client
-- has no volume for a single sound, only for its five channels, so a volume
-- of our own means having a channel to ourselves. Songs already have one
-- (Music, above). Once the wheel has been turned, effects and cries move
-- from Sound Effects to the Ambience channel, which is borrowed the same way:
-- switched on, set to the wheel's level, and put back afterwards. The cost:
-- the world's own background noises (wind, birdsong) follow the wheel too
-- while the console runs. Until the wheel is touched, and after
-- /mb volume auto, everything is as before: the volume follows the Sound
-- Effects slider and Ambience is left alone. Needs duck on.
local _, MB = ...

local S = {}
MB.Sound = S
MB.SoundPacks = MB.SoundPacks or {}

local floor, max = math.floor, math.max
local SILENCE = "Interface\\AddOns\\MekkaBoy\\Sound\\silence.ogg"

local machine, pack, hooks      -- the running game and its pack, if it has one
local driver = nil              -- how to listen to this game's kind of music program
local session = false           -- are we holding the Music channel?
local live = false              -- is the game advancing at normal speed, forwards?
local paused = false
local music = nil               -- { id, handle, ends, once }
local jingle = nil              -- a short tune sounding over the (ducked) song: { id, handle, ends }
local effects = {}              -- sounds in flight: { handle, mask, ends }
local danger = nil              -- the low-health alarm: { handle, ends }
local duckUntil = 0             -- songs are silent until then (a cry or fanfare is playing)
local softUntil = 0             -- songs are turned down, not off, until then (Game Boy Advance cries)
local hushed = false            -- the game has stopped its song but may yet carry on with it
local volume = nil              -- what we last set the Music volume to
local fxChannel = "SFX"         -- where effects and cries play: "SFX", or "Ambience" with a volume of our own
local fxVolume = nil            -- what we last set the Ambience volume to
local fxRefused = false         -- this client would not play on Ambience: effects stay on Sound Effects
local silenced = false          -- the volume has been all the way down: the song must be started afresh when it comes back

-- A song the game client has let go of does not come back by itself. It lets go of one when the game's window
-- goes to the background (with "Sound in Background" off) and when the Music volume stands at nothing. Newer
-- clients can say whether a sound is still sounding; where this one can, a song found gone is started again.
local askOK = true              -- false once the client's answers have proved no use
local everHeard = false         -- has the client ever answered "yes, still sounding"?
local misses, lookAt, lookWait, quietAt = 0, 0, 1, 0
local note = { back = 0, afterQuiet = 0, failedStarts = 0 }
-- "Silent" for a song that is to carry on afterwards (under a cry, during a pause). At no volume at all the
-- client lets go of the song, so where it can be asked afterwards whether the song survived, the volume is only
-- brought down to something nobody can hear (about a five-thousandth); if it did not survive it is started again.
local HUSH = 0.0002
local function canAsk() return askOK and C_Sound and C_Sound.IsPlaying and true or false end
local function quietLevel() return canAsk() and HUSH or 0 end
local function sounding(handle)
    local ask = askOK and C_Sound and C_Sound.IsPlaying
    if not ask then return nil end
    local ok, yes = pcall(ask, handle)
    if not ok then askOK = false note.gaveUp = "error" return nil end
    if yes then everHeard = true return true end
    return false
end

local function enabled() return MB.Opt("sound", true) end
local ducking = true            -- this session's way of playing (see above)

local GetCVar = (C_CVar and C_CVar.GetCVar) or GetCVar
local SetCVar = (C_CVar and C_CVar.SetCVar) or SetCVar

local function overlap(a, b)
    if bit and bit.band then return bit.band(a, b) ~= 0 end
    for i = 0, 8 do
        if floor(a / 2 ^ i) % 2 == 1 and floor(b / 2 ^ i) % 2 == 1 then return true end
    end
    return false
end

local function bits(mask)
    local n = 0
    for i = 0, 3 do n = n + floor(mask / 2 ^ i) % 2 end
    return n
end

-- ------------------------------------------------- borrowed settings ---
-- While the console runs, the client's "Sound in Background" setting is switched on, so that the song is not
-- dropped when another window is in front (all of WoW's sound then carries on there, as that setting does).
-- Put back with the rest. /mb sound background off leaves the setting alone.
local BG = "Sound_EnableSoundWhenGameIsInBG"
local function borrowBackground()
    local db = MB.DB()
    if db.soundRestoreBG or not MB.Opt("soundBackground", true) then return end
    local ok, was = pcall(GetCVar, BG)
    if not ok or was == nil then return end         -- (a client without the setting)
    db.soundRestoreBG = tostring(was)
    if tostring(was) ~= "1" then pcall(SetCVar, BG, "1") end
end
local function restoreSettings()
    local db = MB.DB()
    if db.soundRestoreBG then
        pcall(SetCVar, BG, db.soundRestoreBG)
        db.soundRestoreBG = nil
    end
    local keep = db.soundRestore
    if not keep then return end
    db.soundRestore = nil
    if keep.volume then SetCVar("Sound_MusicVolume", keep.volume) end
    if keep.enable then SetCVar("Sound_EnableMusic", keep.enable) end
    if keep.fxVolume then SetCVar("Sound_AmbienceVolume", keep.fxVolume) end
    if keep.fxEnable then SetCVar("Sound_EnableAmbience", keep.fxEnable) end
end

-- the wheel's level, 0..1, or nil while it has never been turned
local function own()
    local v = MB.Opt("volume", nil)
    if type(v) ~= "number" then return nil end
    return (v < 0 and 0) or (v > 1 and 1) or v
end
-- how loud the console is: the wheel's level, or else the Sound Effects slider
local function level() return own() or tonumber(GetCVar("Sound_SFXVolume")) or 1 end

-- (while the console runs) give effects and cries a channel whose volume is ours to set
local function tuneEffects()
    local v = ducking and not fxRefused and own()
    local keep = MB.DB().soundRestore
    if not (v and keep) then
        fxChannel = "SFX"
        return
    end
    if not keep.fxVolume then
        keep.fxVolume, keep.fxEnable = GetCVar("Sound_AmbienceVolume"), GetCVar("Sound_EnableAmbience")
        SetCVar("Sound_EnableAmbience", "1")
        fxVolume = nil
    end
    fxChannel = "Ambience"
    if fxVolume ~= v then
        fxVolume = v
        SetCVar("Sound_AmbienceVolume", v)
    end
end

-- play an effect or a cry. Returns willPlay, handle.
local function playFx(path)
    if fxChannel == "SFX" then return PlaySoundFile(path, "SFX") end
    local ok, willPlay, handle = pcall(PlaySoundFile, path, fxChannel)
    if ok and willPlay then return willPlay, handle end
    -- it would not play there. If it will as a plain sound effect, this client has no such channel
    -- for addons: go back to the Sound Effects slider for effects, for good.
    willPlay, handle = PlaySoundFile(path, "SFX")
    if willPlay then
        fxRefused, fxChannel = true, "SFX"
        local keep = MB.DB().soundRestore
        if keep and keep.fxVolume then
            SetCVar("Sound_AmbienceVolume", keep.fxVolume)
            SetCVar("Sound_EnableAmbience", keep.fxEnable)
            keep.fxVolume, keep.fxEnable = nil, nil
        end
    end
    return willPlay, handle
end

local function setVolume(v)
    if ducking and volume ~= v then
        volume = v
        SetCVar("Sound_MusicVolume", v)
    end
end

local function stopHandle(handle, fadeMs)
    if handle then pcall(StopSound, handle, fadeMs or 0) end
end

-- --------------------------------------------------------------- music ---
local function stopMusic(fadeMs)
    if music then
        stopHandle(music.handle, fadeMs)
        stopHandle(music.prev, fadeMs)       -- (the recording before this one, still fading out at a loop's seam)
        if music.shadow then for _, c in ipairs(music.shadow.list) do stopHandle(c.h) end end    -- (gb-0.33, see carrySong)
        music = nil
    end
end

local function stopJingle()
    if jingle then
        stopHandle(jingle.handle)
        jingle = nil
    end
end

-- Songs, effects and cries are listed in the pack under the name of their
-- file: song "012" is m012.ogg, effect "08_a0" is s08_a0.ogg, and so on.
local function startMusic(key)
    stopMusic()
    local e = pack.music[key]
    if not e then return end
    -- (gb-0.33) A song the Workshop kept as its pieces only (pieces.chain; gbrec.js chainPieces): there is no whole
    -- recording of it, and it is played as its pieces one after the other from its opening (nextPiece), round and
    -- round through its loop's where it goes round, from its opening again after its last where it does not.
    local p = e.pieces
    if p and p.chain and not e.once then
        local now, intro = GetTime(), (p.n or 0) > 0
        local count = intro and p.n or p.loop
        local ends = not intro and p.period or (type(p.period) == "number" and p.at) or e.len
        local series, last = intro and "" or "l", ends - (count - 1) * p.every
        local willPlay, handle = PlaySoundFile(pack.dir .. "p" .. key .. "_" .. series .. "0.ogg", ducking and "Music" or "SFX")
        music = { id = key, handle = willPlay and handle or nil, began = now, ends = math.huge, chain = true }
        music.f0 = machine and type(machine.frameNo) == "number" and machine.frameNo or nil
        music.next = { series = series, k = 1, count = count, at = now + (count <= 1 and last or p.every), last = last }
        return
    end
    local willPlay, handle = PlaySoundFile(pack.dir .. "m" .. key .. ".ogg", ducking and "Music" or "SFX")
    music = { id = key, handle = willPlay and handle or nil, began = GetTime(), ends = GetTime() + e.len, once = e.once }
    music.f0 = machine and type(machine.frameNo) == "number" and machine.frameNo or nil   -- (0.29: the song's clock)
    -- (0.27) A song that goes round: the pack may say where in this recording its loop comes round (loopAt, in
    -- seconds) and how long the recording of the loop alone is (loopLen; the file is "l" .. key .. ".ogg"). The
    -- loop's recording is then started at that moment, and again each time it comes round, so the song's opening
    -- is heard once only. Both recordings run on a little past the seam, fading, and the loop's fades in over the
    -- same stretch: a start that is a frame early or late is covered by that. A pack without the two numbers plays
    -- as before (the same recording again from its opening).
    if willPlay and not e.once and type(e.loopAt) == "number" and type(e.loopLen) == "number"
        and e.loopAt > 0 and e.loopAt <= e.len and e.loopLen >= 1 then
        music.seam = music.began + e.loopAt
    end
end

-- how long before the seam the loop's recording is asked for (the client takes a moment to start a file)
local function loopLead()
    local v = MB.Opt("loopLead", nil)
    return type(v) == "number" and v or 0.03
end
S.loops = 0     -- (how many times a loop's recording was started; for the notes and the tests)
local function chainLoop()
    local e = pack and pack.music[music.id]
    if not e then music.seam = nil return end
    local willPlay, handle = PlaySoundFile(pack.dir .. "l" .. music.id .. ".ogg", ducking and "Music" or "SFX")
    if not willPlay then
        music.seam = nil        -- no such file, or the client would not start it: the old way, from the opening, at the end
        return
    end
    -- the recording before fades out by itself; it is only kept hold of so that stopping the song stops it too
    stopHandle(music.prev)
    music.prev = music.handle
    music.handle = handle
    music.began = music.seam                    -- (counted from where the seam should be, so that lateness does not add up)
    music.seam = music.seam + e.loopLen
    music.ends = music.seam + max(e.len - e.loopAt, 0.05)
    S.loops = S.loops + 1
end

-- (0.29) A song the game pauses and later carries on with, from the same place. A file cannot be started part way
-- in, so the Workshop also keeps such a song cut into short pieces (pack.music[key].pieces = { every, n, at, period,
-- loop }:
-- files "p" .. key .. "_" .. k, and "_l" .. k for the loop's own; see engine.js splitPieces). Where the song had
-- got to is counted in the game's own frames (machine.frameNo), not left to the clock: a slow or held game holds
-- its song back with it. On the hold the song is stopped and its place kept; once the game lets it go on, the
-- piece it had got to is started at the moment the game is back at that piece's start (or, while the song is
-- muted under the release's own sound, early enough to be at the very place when it is heard), and each next
-- piece as the one before reaches its end. After the last, the song's whole recordings take over again: the loop's
-- recording where the song goes round, or the song from its opening where it ends.
local FRAMES_PER_SECOND = 16777216 / 280896
S.pieces = 0    -- (how many pieces were started; for the notes and the tests)
local function songTime()
    if not (music and music.f0 and machine and type(machine.frameNo) == "number") then return nil end
    return (machine.frameNo - music.f0) / FRAMES_PER_SECOND
end
-- where song time t is in the pieces: -> "" or "l" (which series), the piece, how far into it, the series' length
-- and its number of pieces. A song that goes round: its opening (up to p.at) and one turn of its loop (p.period).
local function pieceAt(e, t)
    local p = e.pieces
    local every = p.every
    if type(p.at) == "number" and type(p.period) == "number" and p.period > 0 and type(p.loop) == "number" then
        if t < p.at and (p.n or 0) > 0 then
            local k = math.min(floor(t / every), p.n - 1)
            return "", k, t - k * every, p.at, p.n
        end
        local u = t < p.at and 0 or (t - p.at) % p.period
        local k = math.min(floor(u / every), p.loop - 1)
        return "l", k, u - k * every, p.period, p.loop
    end
    if not (type(p.n) == "number" and p.n > 0 and e.len > 0) then return nil end
    local u = t % e.len
    local k = math.min(floor(u / every), p.n - 1)
    return "", k, u - k * every, e.len, p.n
end
-- the game (by = "game") or the console (by = "console") holds the song: stop it and keep its place. -> true if it
-- can be carried on later (or already is held)
local function holdSong(by)
    if music and music.held then return true end
    local e = music and pack.music[music.id]
    local t = songTime()
    if not (e and e.pieces and t and not music.once) then return false end
    music.heldBy = by
    stopHandle(music.handle, 30)            -- (a few milliseconds' fade: no click)
    stopHandle(music.prev, 30)
    music.handle, music.prev, music.seam, music.next, music.cut, music.goingOn = nil, nil, nil, nil, nil, nil
    music.held, music.ends = t, math.huge
    hushed = true
    -- (gb-0.33, a song kept as its pieces only: copies of the piece it is held in are started, unheard, from now on;
    -- see shadowPiece. Only while the Music volume can be brought down to nothing anyone can hear without the client
    -- letting go of what plays there)
    if e.pieces.chain and ducking and quietLevel() > 0 then
        music.shadow, music.next = { list = {} }, { shadow = true, at = GetTime() + 0.05 }
    end
    return true
end
-- (gb-0.33) While a song kept as its pieces only is held, the piece it is held in is started again every shadowEvery
-- seconds (half a second; more for long pieces), unheard: when the game lets the song go on, the copy nearest the
-- place the song was held at carries on (carrySong), so that the song is heard at once, at that place, though a piece
-- lasts seconds. A copy gone further than that place (and shadowEvery more) is of no more use and is stopped; so at
-- most SHADOWS play at a time. (The piece that was playing is not kept going as one of them: a game's registers may
-- stir for a frame in its pause, and that song would be heard in the pause.)
local SHADOWS = 12
local function shadowEvery(e) return max(0.5, (e.pieces.every + 1) / (SHADOWS - 1)) end
local function shadowPiece(n)
    local e = pack.music[music.id]
    local now = GetTime()
    local every = shadowEvery(e)
    music.next = { shadow = true, at = n.at + every }
    local series, k, into = pieceAt(e, music.held or 0)
    -- (while the game is going on again but the song is not yet let go on, drivers.gbs RESUME_SURE, the place moves
    -- on with it: music.goingOn)
    local want = into and into + (music.goingOn and max(0, now - music.goingOn) or 0)
    local sh = music.shadow
    if not (sh and sh.series == series and sh.k == k) then       -- (a place moved back to another piece: start over)
        if sh then for _, c in ipairs(sh.list) do stopHandle(c.h) end end
        sh = { series = series, k = k, list = {} }
        music.shadow = sh
    end
    if not series then return end
    for i = #sh.list, 1, -1 do
        if now - sh.list[i].at > want + every then stopHandle(sh.list[i].h) table.remove(sh.list, i) end
    end
    if #sh.list >= SHADOWS then return end
    local willPlay, handle = PlaySoundFile(pack.dir .. "p" .. music.id .. "_" .. series .. k .. ".ogg", ducking and "Music" or "SFX")
    if willPlay then sh.list[#sh.list + 1] = { h = handle, at = now } end
end
-- start the next piece, or the whole recording that takes over after the last
local function nextPiece()
    local n = music.next
    local e = pack.music[music.id]
    music.next = nil
    if not e then return end
    if n.shadow then return shadowPiece(n) end
    local channel = ducking and "Music" or "SFX"
    -- (gb-0.33: a song kept as its pieces only goes round in its loop's pieces)
    local p = e.pieces
    if n.k >= n.count and p.chain and type(p.period) == "number" and (p.loop or 0) > 0 then
        n = { series = "l", k = 0, count = p.loop, at = n.at, last = p.period - (p.loop - 1) * p.every }
    end
    if n.k >= n.count then
        -- (the series is over: the loop's recording at its start, or the song again from its opening)
        if type(e.pieces.period) == "number" and type(e.loopLen) == "number" then
            local willPlay, handle = PlaySoundFile(pack.dir .. "l" .. music.id .. ".ogg", channel)
            if not willPlay then music.ends = n.at return end
            stopHandle(music.prev)
            music.prev, music.handle = music.handle, handle
            music.began, music.seam = n.at, n.at + e.loopLen
            music.ends = music.seam + max(e.len - e.loopAt, 0.05)
        else
            music.ends = n.at               -- (the ticker starts the song again from its opening)
        end
        return
    end
    local willPlay, handle = PlaySoundFile(pack.dir .. "p" .. music.id .. "_" .. n.series .. n.k .. ".ogg", channel)
    if willPlay then
        stopHandle(music.prev)              -- (the piece before fades out by itself; it is only kept hold of so that
        if music.cut then stopHandle(music.handle, 80) music.cut = nil end      -- (gb-0.33, see carrySong)
        music.prev, music.handle = music.handle, handle         -- stopping the song stops it too)
        S.pieces = S.pieces + 1
    end
    -- (counted from where the piece should have started, so that lateness does not add up)
    local every = e.pieces.every
    music.next = { series = n.series, k = n.k + 1, count = n.count, at = n.at + (n.k + 1 >= n.count and n.last or every), last = n.last }
end
-- the game lets its song go on, `carry` frames from now: carry it on from where it was held
local function carrySong(carry)
    local e = music and music.held and pack.music[music.id]
    if not e then return end
    local t, now = music.held, GetTime()
    music.held, music.goingOn = nil, nil
    local at = now + carry / FRAMES_PER_SECOND                -- (when the game is heard going on)
    local series, k, into, ends, count = pieceAt(e, t)
    music.f0 = machine.frameNo + carry - t * FRAMES_PER_SECOND
    if not series then music.ends = now return end          -- (no piece for that place: the song from its opening)
    local every = e.pieces.every
    local function lastLen(kk) return ends - kk * every end
    local start = at - into
    -- (gb-0.33) a song kept as its pieces only, with copies of the piece it was held in going on unheard while it was
    -- held (shadowPiece): the one nearest the place carries on, at once. Within shadowEvery / 2 of it, the song goes
    -- on from that copy; one further back (a hold shorter than the way into the piece) is heard until the next piece
    -- starts where the song should be, and is then stopped (music.cut).
    local sh, near = music.shadow, shadowEvery(e) / 2 + 0.02
    music.shadow = nil
    if sh then
        local bi, best = nil, nil
        for i, c in ipairs(sh.list) do
            local d = math.abs((at - c.at) - into)
            if sh.series == series and sh.k == k and (not best or d < best) then bi, best = i, d end
        end
        for i, c in ipairs(sh.list) do if i ~= bi then stopHandle(c.h) end end
        -- (none as near as a copy started now would be, and that one near enough: one is started now)
        if into <= near and (not bi or into < best) then
            if bi then stopHandle(sh.list[bi].h) end
            local willPlay, handle = PlaySoundFile(pack.dir .. "p" .. music.id .. "_" .. series .. k .. ".ogg", ducking and "Music" or "SFX")
            bi, best, sh.list = 1, into, { willPlay and { h = handle, at = now } or nil }
            if not willPlay then bi = nil end
        end
        if bi then
            local c = sh.list[bi]
            local back = best > near and (at - c.at) < into
            local from = back and start or c.at
            music.handle, music.prev, music.cut = c.h, nil, back or nil
            music.began = from
            music.next = { series = series, k = k + 1, count = count, at = from + (k + 1 >= count and lastLen(k) or every), last = lastLen(count - 1) }
            S.pieces = S.pieces + 1
            if ducking then duckUntil = max(duckUntil, at) end
            hushed = false
            return
        end
    end
    -- (while the song is muted under the release's own sound the piece may start early, unheard, and be at the very
    -- place when the song is heard; otherwise it waits for the game to reach the next piece's start)
    if not (ducking and start >= now) then
        k, start = k + 1, at + (every - into)
        if k >= count then start = at + (lastLen(k - 1) - into) end
    end
    if ducking then duckUntil = max(duckUntil, at) end
    music.began = start
    music.next = { series = series, k = k, count = count, at = start, last = lastLen(count - 1) }
    hushed = false
end

-- --------------------------------------------------------- effects ---
local function stopEffects()
    for i = #effects, 1, -1 do
        stopHandle(effects[i].handle)
        effects[i] = nil
    end
    if danger then
        stopHandle(danger.handle)
        danger = nil
    end
    stopJingle()
    duckUntil, softUntil = 0, 0
end

local function stopEffectsOn(mask)
    for i = #effects, 1, -1 do
        if overlap(effects[i].mask, mask) then
            stopHandle(effects[i].handle)
            table.remove(effects, i)
        end
    end
end

local function playEffect(file, e, duck)
    local now = GetTime()
    for i = #effects, 1, -1 do
        local x = effects[i]
        if x.ends <= now then
            table.remove(effects, i)
        elseif overlap(x.mask, e.mask) then   -- a new sound takes over the channels it needs
            stopHandle(x.handle)
            table.remove(effects, i)
        end
    end
    local willPlay, handle = playFx(pack.dir .. file)
    if willPlay then
        effects[#effects + 1] = { handle = handle, mask = e.mask, ends = now + e.len }
    end
    -- On the console, a cry or a fanfare silences the song while it plays.
    if duck and ducking then
        duckUntil = max(duckUntil, now + e.busy)
        setVolume(quietLevel())
    end
    return willPlay and handle or nil
end

-- ------------------------------------------- what the game is doing ---
local function word(addr) return machine.peek(addr) + machine.peek(addr + 1) * 256 end

local function listening() return session and live and not paused end

-- a slip in here must never jam the game itself
local function safe(fn)
    return function(...) pcall(fn, ...) end
end

-- On the console a sound that takes most of the voices silences the song.
local function loud(x) return bits(x.mask) >= 3 and x.busy >= 0.5 end

local function playSong(key)
    if pack.music[key] then startMusic(key) else stopMusic() end
end

-- One driver per family of music program. A driver gives:
--   breakpoints   places in the game to watch, and what to do there
--   currentSong() the song the game is in the middle of, from its memory
--   fading()      nil, or how many milliseconds the game is fading the song out over
--   alarm()       is the low-health alarm sounding?
local drivers = {}

-- Pokemon Gold, Silver and Crystal
function drivers.pokecrystal()
    local h = hooks
    local bank = h.audioBank
    local function effect(d, e)
        local key = ("%03d"):format(d * 256 + e)
        local x = pack.sfx[key]
        if x then playEffect("s" .. key .. ".ogg", x, loud(x)) end
    end
    return {
        breakpoints = {
            { bank = bank, addr = h.playMusic, fn = safe(function(_, _, _, d, e)
                if listening() then playSong(("%03d"):format(d * 256 + e)) end
            end) },
            { bank = bank, addr = h.initSound, fn = safe(function()
                if not listening() then return end
                stopMusic()
                stopEffects()
            end) },
            { bank = bank, addr = h.playSFX, fn = safe(function(_, _, _, d, e)
                if listening() and not S.fast then effect(d, e) end
            end) },
            { bank = bank, addr = h.playStereoSFX, fn = safe(function(_, _, _, d, e)
                -- with the game's sound set to mono this routine hands over to the one above
                if not listening() or S.fast then return end
                if floor(machine.peek(h.wOptions) / 2 ^ h.stereoBit) % 2 == 1 then effect(d, e) end
            end) },
            { bank = bank, addr = h.playCry, fn = safe(function(_, _, _, d, e)
                if not listening() or S.fast then return end
                local key = ("%02x_%04x_%04x"):format(d * 256 + e, word(h.wCryPitch), word(h.wCryLength))
                local x = pack.cry[key]
                if x then playEffect("c" .. key .. ".ogg", x, true) end
            end) },
        },
        currentSong = function()
            for ch = 0, 3 do
                local base = h.wChannel1 + ch * h.chanSize
                if machine.peek(base + 3) % 2 == 1 then return ("%03d"):format(word(base)) end
            end
        end,
        fading = function()
            local fade = machine.peek(h.wMusicFade)
            if fade > 0 and fade < 128 then return floor(8 * (fade % 64 + 1) / 59.7 * 1000) end
        end,
        alarm = function() return machine.peek(h.wLowHealthAlarm) >= 128 end,
    }
end

-- Pokemon Red and Blue. The music program exists three times, in three ROM
-- banks, each with its own songs and sounds: a sound is its bank and number.
-- Cries and battle sounds are also bent in pitch and tempo by two settings,
-- so those are recorded once per setting the game is known to use.
function drivers.pokered()
    local h = hooks
    local pending = nil
    local list = {}
    local function bent(bank, id)
        return (id >= h.cryStart and id < h.cryEnd)
            or (bank == h.battleBank and id >= h.battleStart and id < h.battleEnd)
    end
    local nBanks = 0
    while h["bank" .. (nBanks + 1)] do nBanks = nBanks + 1 end     -- (three in Red and Blue, four in Yellow)
    for i = 1, nBanks do
        local bank, maxSfx = h["bank" .. i], h["maxSfx" .. i]
        -- the game asks for a sound...
        list[#list + 1] = { bank = bank, addr = h["playSound" .. i], fn = safe(function(a)
            pending = nil
            if not listening() then return end
            if a == 0xFF then                        -- "stop everything"
                stopMusic()
                stopEffects()
            elseif a > maxSfx then
                playSong(("%02x_%02x"):format(bank, a))
            elseif a >= h.cryStart and not S.fast then   -- (lower numbers are the songs' own drum sounds)
                pending = a
            end
        end) }
        -- ...and the sound is let through (a more important one may be playing instead)
        list[#list + 1] = { bank = bank, addr = h["playChannel" .. i], fn = safe(function()
            local id = pending
            pending = nil
            if not id or not listening() then return end
            local key, x
            if bent(bank, id) then
                key = ("%02x_%02x_%02x%02x"):format(bank, id, machine.peek(h.wFrequencyModifier), machine.peek(h.wTempoModifier))
                x = pack.sfx[key]
                if not x then                        -- a setting we have no recording of: play it unbent
                    key = ("%02x_%02x_0080"):format(bank, id)
                    x = pack.sfx[key]
                end
            else
                key = ("%02x_%02x"):format(bank, id)
                x = pack.sfx[key]
            end
            if x then playEffect("s" .. key .. ".ogg", x, loud(x)) end
        end) }
    end
    if h.pikaBank then
        -- Yellow: Pikachu's voice is recorded sound, played by a routine of its own (the game stands still for it)
        list[#list + 1] = { bank = h.pikaBank, addr = h.pikaClip, fn = safe(function(_, _, _, _, e)
            if not listening() or S.fast then return end
            local key = ("pk%02d"):format(e)
            local x = pack.sfx[key]
            if x then playEffect("s" .. key .. ".ogg", x, true) end
        end) }
    end
    return {
        breakpoints = list,
        currentSong = function()
            for ch = 0, 3 do
                local id = machine.peek(h.wChannelSoundIDs + ch)
                if id ~= 0 then return ("%02x_%02x"):format(machine.peek(h.wAudioROMBank), id) end
            end
        end,
        fading = function()
            if machine.peek(h.wAudioFadeOutControl) ~= 0 then
                return floor(8 * (machine.peek(h.wAudioFadeOutCounterReloadValue) + 1) / 59.7 * 1000)
            end
        end,
        alarm = function()
            local v = machine.peek(h.wLowHealthAlarm)
            return v >= 128 and v ~= 255 and machine.peek(h.wAudioROMBank) == h.battleBank
        end,
    }
end

-- (0.27) What the two drivers below share: a game whose music program the Workshop found by itself asks for a song
-- or a short tune by number, and nothing in its memory is known to say which song it is in the middle of. So the
-- last song asked for is remembered here (also while nobody is listening: the sound switched off, the console
-- paused or put away), and is the game's song again afterwards.
--   a song that goes round      becomes the song.
--   a short tune (ends by itself, up to JINGLE seconds)
--                               plays over the song, which is turned down to nothing for its length and carries on
--                               where it has got to (as a cry does over a Pokemon song), instead of starting again
--                               from its opening. Where the song cannot be kept going unheard (ducking off, or a
--                               client that cannot say whether a sound survived) the tune takes the song's place
--                               and the song starts again after it, as before. Skipped in fast-forward.
--   a long piece that ends      takes the song's place for good (an ending, say): nothing follows it.
-- hooks.resume = false (a game known not to go back to its song after a tune) makes every tune of the last kind.
local JINGLE = 16
local function playJingle(key, e)
    stopJingle()
    local willPlay, handle = playFx(pack.dir .. "m" .. key .. ".ogg")
    if not willPlay then return end
    jingle = { id = key, handle = handle, ends = GetTime() + e.len }
    setVolume(quietLevel())
end
local function songbook(h)
    local B = { last = nil }
    local resumes = h.resume ~= false
    -- the game asks for pack.music[key]. again: the way it asked starts the song that is already playing again from
    -- its opening (0.30, hooks.starts[i].again); otherwise that song goes on.
    function B.ask(key, again)
        local e = pack.music[key]
        local on = listening()
        if not e.once then
            B.last = key
            if not on then return end
            stopJingle()                                     -- (on the console a new song cuts the tune off)
            if again or not (music and music.id == key) then startMusic(key) end
        elseif resumes and e.len <= JINGLE then
            if not on or S.fast then return end
            if (jingle and jingle.id == key) or (music and music.id == key) then return end     -- (already sounding)
            if ducking and canAsk() and music and not music.once and not music.fading then
                playJingle(key, e)
            else
                stopJingle()
                startMusic(key)                              -- (the ticker goes back to B.last when it ends)
            end
        else
            B.last = nil
            if not on then return end
            stopJingle()
            if not (music and music.id == key) then startMusic(key) end
        end
    end
    function B.stop()
        B.last = nil
        if listening() then stopJingle() stopMusic() end
    end
    -- (from a memory valve or the resume point: the song that was the game's when it was kept; false = none)
    function B.set(key)
        if key == false then B.last = nil
        elseif type(key) == "string" and pack.music[key] and not pack.music[key].once then B.last = key end
    end
    return B
end

-- (0.27) Any other Game Boy game whose music program the Workshop found by watching it start up (sound/gbsfind.js):
-- one routine starts a song or a sound, given its number in a register. A breakpoint there reads the number and
-- plays the recording of it. A number that sounds the same as another (hooks.alias) plays that one's file.
-- Sound effects play over the song without stopping it; the song changes when the game starts another.
local REGS = { a = 1, b = 2, c = 3, d = 4, e = 5, h = 6, l = 7 }
local ARM_AFTER = 60        -- (calls of the once-a-frame routine: a second)
local OVER = 16             -- (0.31: the voices of a sound that plays over songs: a mask of its own)
local STILL_MARGIN = 12     -- (0.31: frames past a song's own longest stillness before the game is taken to have paused it)
local PAUSE_SOUND = 3       -- (0.31: seconds a pause's own sound may last before the game's registers stand still)
local STILL_MIN_HUSH, STILL_DRIFT = 15, 10     -- (0.31: frames of stillness the song does not have itself before the song is hushed; give in its place)
local RESUME_SURE = 0.3     -- (gb-0.33: seconds the registers must go on changing before a song held with copies is let go on)
function drivers.gbs()
    local h = hooks
    local at = REGS[h.reg] or 1
    local alias = h.alias or {}
    local quiet = h.quiet or {}         -- numbers that start nothing: the game passes one to stop the song
    local book = songbook(h)
    local peek = machine.peek
    -- (gb-0.35) An effect the music program holds the song for (pack.sfx[key].holds: frames; -1: until the game asks
    -- for one of the numbers that let it go on, hooks.pokes[i].resume): the song is held in its place (holdSong) and
    -- carried on from there (carrySong). A song with no pieces is not held.
    local fxHold = nil
    local function fxRelease()
        if fxHold and music == fxHold.m and music.held and music.heldBy == "fx" then carrySong(0) end
        fxHold = nil
    end
    local function effect(key)
        if listening() and not S.fast then
            local e = pack.sfx[key]
            playEffect("s" .. key .. ".ogg", e, false)
            if type(e.holds) == "number" and e.holds ~= 0 and music and not music.once and not music.held and holdSong("fx") then
                fxHold = { m = music, at = tonumber(machine.frameNo) or 0, n = e.holds }
            end
        end
    end
    -- (a game that asks for a song by writing its number where the music program looks: the breakpoint is on the
    -- once-a-frame routine, which reads it there. A program that clears the number once it has it gets a new
    -- request each time it is not 0; one that keeps it, each time it changes)
    --
    -- Just after power-on such a byte may hold anything, until the game has cleared its memory (one game "asks"
    -- for a song that way on its 15th frame). So a byte is not gone by until it has been seen at 0 once; or, for
    -- a byte that is never 0, until the routine has run ARM_AFTER times, when what it holds is taken as asked for.
    local calls = 0
    local function watcher(p)
        local was, armed = nil, false
        return function()
            local v = peek(p.addr)
            if not armed then
                if v == 0 then armed = true
                elseif calls >= ARM_AFTER then armed, was = true, nil
                else was = v return nil end
            end
            local before = was
            was = v
            if v ~= 0 and (p.clears or v ~= before) then return v end
        end
    end
    -- where the game itself keeps the number of the song it is playing, if the Workshop found such a place
    -- (hooks.playing = its address): then that is gone by after a memory valve is loaded, not what was last asked for
    local mirror = nil
    local function current()
        if mirror and calls > 0 then
            local k = ("%02x"):format(peek(mirror.addr))
            local key = mirror.tag .. ((mirror.alias and mirror.alias[k]) or k)
            local e = pack.music[key]
            if not e then book.last = nil                   -- (no song)
            elseif not e.once then book.last = key end      -- (a tune that ends: the song before it stands)
        end
        return book.last
    end
    local d = { currentSong = current, setSong = book.set, afterOnce = function() return book.last end, tracks = true,
                fading = function() return nil end, alarm = function() return false end }
    -- (0.31) The game leaves its sound chip alone (paused: its music program runs but plays nothing, or is not run at
    -- all): its song is not heard then, though nothing asked for it to stop. The Workshop notes, for each song that
    -- goes round, where the song itself leaves the voices' registers alone (pack.music[key].stills = { first frame,
    -- frames, ... } from the song's start; .turn = { first frame, frames } of the part that goes round; .still, the
    -- longest). The registers (as the machine keeps them, machine.io) are looked at with each poll, and the song's
    -- place is counted in the machine's own clock (a slow console is no pause). Once they have stood still for
    -- STILL_MIN_HUSH frames where the song itself would not (STILL_DRIFT frames of give either way), the song is
    -- hushed, going on unheard, and heard again as soon as one changes. A pack with only .still: hushed once they
    -- have stood still clearly longer than that. A song with neither is never hushed so.
    -- A song the pack has pieces of (pack.music[key].pieces, as for a Game Boy Advance game) is held in its place
    -- instead of hushed, and carried on from there when the registers change again (holdSong, carrySong): the game's
    -- music program stood still with it. For that the song's clock needs the game's frames, which the Game Boy
    -- machine does not count itself: machine.frameNo is kept here, in frames of the machine's own clock.
    local io, clock, peekIO = machine.io, machine.clock, machine.peek
    local sig, changedAt, stillHush, songOf, songAt, stillHeld = nil, nil, false, nil, nil, false
    local lastClock = nil
    local askedAt, carriedAt = nil, nil     -- (the machine's clock at the last thing the game asked for, song or sound; at the last carry)
    local goesOn = nil                      -- (gb-0.33: the machine's clock when the registers of a game holding its song changed again)
    local function asked() if clock then askedAt = clock() end end
    if io and clock and type(machine.frameNo) ~= "number" then machine.frameNo = 0 end
    -- (a Game Boy Color in double speed: twice the clock a frame. KEY1 reads 0xFF on a Game Boy game)
    local function frameLen() local k = machine.cgb and peekIO(0xFF4D) or 0 return (k >= 128 and k ~= 0xFF) and 2 * 70224 or 70224 end
    -- does the song itself leave the voices alone for n frames from its frame p0?
    local function itself(e, p0, n)
        local st = e.stills
        if type(st) ~= "table" then return n < e.still + max(STILL_MARGIN, e.still / 2) end
        if n < STILL_MIN_HUSH then return true end
        local t = e.turn
        if type(t) == "table" and t[2] and t[2] > 0 and p0 >= t[1] + t[2] then p0 = t[1] + (p0 - t[1]) % t[2] end
        for i = 1, #st - 1, 2 do
            local s0, len = st[i], st[i + 1]
            if s0 - STILL_DRIFT <= p0 and p0 <= s0 + len + STILL_DRIFT and s0 + len + STILL_DRIFT >= p0 + n then return true end
        end
        return false
    end
    d.poll = function()
        if not (io and clock) then return end
        local now = clock()
        local f = tonumber(machine.frameNo) or 0
        if lastClock and now > lastClock then f = f + (now - lastClock) / frameLen() end
        machine.frameNo, lastClock = f, now
        if fxHold and (music ~= fxHold.m or (fxHold.n > 0 and f - fxHold.at >= fxHold.n)) then fxRelease() end     -- (gb-0.35)
        if music ~= songOf then songOf, songAt = music, now end          -- (the song's own clock starts with it)
        local s = 0
        for i = 0x10, 0x25 do s = (s * 31 + (io[i] or 0)) % 2147483647 end
        -- (gb-0.33) A song held with copies of its piece going on unheard (holdSong, shadowPiece) is let go on only once
        -- the registers have kept changing for RESUME_SURE seconds: a stir of them in the pause (a frame or two, then
        -- still again for STILL_MIN_HUSH frames) is not the game going on. It is then carried on from the place it has
        -- got to since they began to change (a copy that far in is heard at once).
        if goesOn then
            if (now - changedAt) / frameLen() >= STILL_MIN_HUSH then goesOn = nil if music then music.goingOn = nil end
            elseif (now - goesOn) / frameLen() >= RESUME_SURE * FRAMES_PER_SECOND then
                local ago = (now - goesOn) / frameLen()
                goesOn, stillHeld = nil, false
                if music and music.held and music.heldBy == "game" then carrySong(-ago) carriedAt = now else hushed = false end
            end
        end
        if s ~= sig or not changedAt then
            sig, changedAt = s, now
            if stillHeld and music and music.held and music.shadow then
                if not goesOn then goesOn, music.goingOn = now, GetTime() end
            elseif stillHeld then
                stillHeld = false
                if music and music.held and music.heldBy == "game" then carrySong(0) carriedAt = now
                else hushed = false end                  -- (another song has taken its place meanwhile)
            end
            if stillHush then stillHush, hushed = false, false end
            return
        end
        local e = music and not music.once and not hushed and not stillHush and not stillHeld and pack.music[music.id]
        if not (e and type(e.still) == "number") then return end
        local fl = frameLen()
        -- (gb-0.34) the song's own place: where a song held in a pause was carried on from (carrySong re-bases
        -- music.f0), not counted through the pause (its stills would no longer line up with the game's and the song
        -- would be held again where it goes on)
        local p0 = floor((changedAt - songAt) / fl)
        if type(music.f0) == "number" then p0 = floor(f - (now - changedAt) / fl - music.f0) end
        if not itself(e, p0, (now - changedAt) / fl) and listening() then
            if holdSong("game") then
                -- (held where it was when the game stopped it: the last thing it asked for, a pause's own sound, if it
                -- asked for one within PAUSE_SOUND seconds before its registers stopped changing; or else then)
                local at = changedAt
                if askedAt and askedAt >= songAt and askedAt >= (carriedAt or 0) and askedAt <= changedAt and (changedAt - askedAt) / fl <= PAUSE_SOUND * FRAMES_PER_SECOND then at = askedAt end
                if music.held then music.held = max(0, music.held - (now - at) / fl / FRAMES_PER_SECOND) end
                stillHeld = true
            else stillHush, hushed = true, true end
        end
    end
    if h.pokes then
        -- Several request bytes (one for songs, others for sound effects): each is looked at when the once-a-frame
        -- routine is about to run, which is when it would take the number.
        local look = {}
        for i, p in ipairs(h.pokes) do
            look[i] = watcher(p)
            if p.musical and type(h.playing) == "number" and not mirror then mirror = { addr = h.playing, tag = p.tag, alias = p.alias } end
        end
        d.breakpoints = {
            { bank = h.bank, addr = h.addr, fn = safe(function()
                calls = calls + 1
                for i, p in ipairs(h.pokes) do
                    local v = look[i]()
                    if v then
                        asked()
                        local k = ("%02x"):format(v)
                        if p.resume and p.resume[k] then fxRelease() end       -- (gb-0.35: the song held by an effect goes on)
                        local key = p.tag .. ((p.alias and p.alias[k]) or k)
                        if pack.music[key] then book.ask(key, p.again == true or (stillHeld and music and music.id == key and music.held ~= nil))   -- (0.31: as below)
                        elseif pack.sfx[key] then effect(key)
                        -- (a number with no recording on the songs' byte: the song stops. A pack that lists the
                        -- numbers known to start nothing, p.quiet, stops it for those only)
                        elseif p.musical and (not p.quiet or p.quiet[k]) then book.stop() end
                    end
                end
            end) },
        }
        return d
    end
    if h.calls and not h.poke then
        -- (gb-0.34) Several start routines (hooks.calls), each given its number in a register: the songs' one (tag "",
        -- musical) as below, and others that start sound effects only ("s" .. tag .. number), played over the song.
        -- A number the songs' routine was found to start nothing with (c.quiet) stops the song; another routine's
        -- does not.
        -- (c.hi = { reg, v }: the high half of a number held in a pair of registers; several share one routine, and
        -- each answers only for its own high half)
        local bps, at = {}, {}
        for _, c in ipairs(h.calls) do
            local reg, tag, al, qt, musical = REGS[c.reg] or 1, c.tag or "", c.alias or {}, c.quiet or {}, c.musical
            local hiAt, hiV = c.hi and REGS[c.hi.reg], c.hi and c.hi.v
            local fn = function(...)
                if hiAt and select(hiAt, ...) ~= hiV then return end
                local g = c.gate
                if g and floor(peek(g.addr) / 2 ^ g.bit) % 2 == g.on then return end
                local v = select(reg, ...)
                asked()
                local k = ("%02x"):format(v or 0)
                local key = tag .. (al[k] or k)
                local e = musical and pack.music[key]
                if e and e.over and music and not music.once and music.id ~= key then
                    if listening() and not S.fast then playEffect("m" .. key .. ".ogg", { len = e.len, busy = 0, mask = OVER }, false) end
                elseif e then book.ask(key, c.again == true or (stillHeld and music and music.id == key and music.held ~= nil))
                elseif pack.sfx[key] then effect(key)
                elseif musical and qt[k] then book.stop() end
            end
            local key = c.bank * 65536 + c.addr
            if at[key] then table.insert(at[key], fn)
            else
                local list = { fn }
                at[key] = list
                bps[#bps + 1] = { bank = c.bank, addr = c.addr, fn = safe(function(...)
                    calls = calls + 1
                    for i = 1, #list do list[i](...) end
                end) }
            end
        end
        d.breakpoints = bps
        return d
    end
    local look = h.poke and watcher({ addr = h.poke, clears = h.clears })
    if look and type(h.playing) == "number" then mirror = { addr = h.playing, tag = "", alias = alias } end
    d.breakpoints = {
        { bank = h.bank, addr = h.addr, fn = safe(function(...)
            calls = calls + 1
            local v
            if look then
                v = look()
                if not v then return end
            else
                -- (0.31) hooks.gate = { addr, bit, on }: while that bit of that byte is `on`, the game's start routine
                -- does nothing with what it is handed (the search found so), and nor does the addon
                local g = h.gate
                if g and floor(peek(g.addr) / 2 ^ g.bit) % 2 == g.on then return end
                v = select(at, ...)
            end
            asked()
            local key = ("%02x"):format(v or 0)
            key = alias[key] or key
            local e = pack.music[key]
            -- (0.31) a sound the Workshop found to play over songs (e.over): over a song that is playing, it is an
            -- effect, and the song goes on; with no song, it is the song. Each such one takes the place of the last.
            if e and e.over and music and not music.once and music.id ~= key then
                if listening() and not S.fast then playEffect("m" .. key .. ".ogg", { len = e.len, busy = 0, mask = OVER }, false) end
            -- (0.31) h.again: asked for again, it starts again. And the song the game stood still in, asked for again, starts
            -- again: the game has started it over (a new level, a life lost), whatever the music program does by itself
            elseif e then book.ask(key, h.again == true or (stillHeld and music and music.id == key and music.held ~= nil))
            elseif pack.sfx[key] then effect(key)
            elseif quiet[key] then book.stop() end
        end) },
    }
    return d
end

-- (0.27) A Game Boy Advance game with a music program of its own, found by the Workshop watching the game start up
-- (sound/gbafind.lua): one or more routines that start a song or a sound, given its number (or where it lives in a
-- table of them) in a register. Each routine's first stretch of translated code is wrapped, so that a call to it is
-- noted (with that register) and acted on after the frame; the pack names the file for each number, and a number
-- that sounds the same as another plays that one's file (hooks.starts[i].alias). Routines that stop the sound
-- (hooks.stops) stop the song.
function drivers.gbafn()
    local h = hooks
    local m = machine
    local blocks, r, compile = m.blocks, m.r, m.compile
    if not (blocks and r and compile) then error("no way to watch this game") end
    local rd8, rd32 = m.rd8, m.rd32
    local events, wrapped, starts, byFn = {}, {}, {}, {}
    local book = songbook(h)
    for _, s in ipairs(h.starts or {}) do
        local reverse = nil
        if s.values then
            reverse = {}
            for k = #s.values, 1, -1 do reverse[s.values[k]] = k - 1 end
        elseif s.table then
            reverse = {}
            for k = s.table.n - 1, 0, -1 do reverse[rd32(s.table.base + k * s.table.stride)] = k end
        end
        -- (0.28) s.via: the routine is handed where a small record is, and the song is the word at that offset in
        -- it (GAX). s.own = { reg, at, flag, mask }: the routine is also handed, in register own.reg, the record of
        -- the player that is to play it; the request only counts if that record holds the song (at own.at) once the
        -- frame is over (the music program may turn a request down), and the song is over when the record's
        -- "playing" bit (own.mask of the byte at own.flag) goes out.
        -- (0.28) s.quiet: numbers the Workshop found to start nothing. true: the number stops the song (the game's
        -- "no music"); false: it does nothing at all.
        -- (0.30) s.hold: numbers after which the game holds its song, unheard, until it asks for anything again; the
        -- song goes on meanwhile and is heard again where it has got to
        -- (gen8) s.fixed: the routine starts one song whatever it is handed (its number 000)
        starts[#starts + 1] = { fn = s.fn, reg = s.reg or 0, tag = s.tag or "a", alias = s.alias or {}, reverse = reverse, via = s.via, own = s.own, quiet = s.quiet, hold = s.hold, again = s.again,
            fixed = s.fixed and true or nil }
    end
    local STOP = {}
    -- (0.30) hooks.stopIf = { { fn, reg, values } }: a stop routine that is the music program's one way in for every
    -- command stops the song only when handed one of `values` in register `reg`
    local stopIf = {}
    for _, c in ipairs(h.stopIf or {}) do
        local set = {}
        for _, v in ipairs(c.values or {}) do set[v] = true end
        stopIf[c.fn] = { stop = true, reg = c.reg or 0, values = set }
    end
    -- (several things may be watched at one routine: each is noted)
    local function wrap(fn)
        local cur = blocks[fn]
        if cur and cur == wrapped[fn] then return end
        local ok, orig = pcall(function() return cur or compile(fn) end)
        if not ok or not orig then return end
        local list = byFn[fn]
        local w = function()
            -- (noted with whether someone was listening: what is asked for while nobody is, is remembered as the
            -- game's song but never sounded later, when it would all sound at once)
            for i = 1, #list do
                local what = list[i]
                if #events < 32 then
                    if what == STOP then events[#events + 1] = { what, 0, listening(), nil, m.frameNo }
                    elseif what.stop then events[#events + 1] = { what, r[what.reg], listening(), nil, m.frameNo }
                    elseif what.pause or what.resume then events[#events + 1] = { what, what.reg and r[what.reg] or 0, listening() }
                    else
                        local v = r[what.reg]
                        if what.via then v = (v >= 0x02000000 and v < 0x04000000) and rd32(v + what.via) or -1 end
                        events[#events + 1] = { what, v, listening(), what.own and r[what.own.reg] or nil, m.frameNo }
                    end
                end
            end
            return orig()
        end
        blocks[fn] = w
        wrapped[fn] = w
    end
    local function watch(fn, what)
        local list = byFn[fn]
        if not list then list = {} byFn[fn] = list end
        list[#list + 1] = what
    end
    for _, s in ipairs(starts) do watch(s.fn, s) end
    -- (0.30-8) hooks.pauses = { { fn, resume, carry } }: the game pauses its song with routine fn (opening a menu, say)
    -- and lets it go on, from where it was, with routine resume: heard `carry` frames after that call (gbafind.lua
    -- FIND_PAUSES). The song's recording is held at the pause and carried on from its pieces (holdSong, carrySong);
    -- with no pieces of it in the pack it goes on unheard instead, and is heard again at the resume. The stop routine
    -- the pause calls on its way does not stop the song. p.volume: a byte of the game's own setting for its music,
    -- read as the song is let go on: while it holds 0 the song goes on unheard (the game's menu turned it off).
    for _, p in ipairs(h.pauses or {}) do
        if type(p.fn) == "number" and type(p.resume) == "number" then
            -- (gen7) p.reg, p.pauseV, p.resumeV: one routine pauses and resumes, told apart by what it is handed in
            -- register p.reg; handed anything else it does neither
            local reg = type(p.reg) == "number" and type(p.pauseV) == "number" and type(p.resumeV) == "number" and p.reg or nil
            watch(p.fn, { pause = true, reg = reg, v = reg and p.pauseV or nil })
            watch(p.resume, { resume = true, carry = type(p.carry) == "number" and p.carry or 0, volume = type(p.volume) == "number" and p.volume or nil,
                reg = reg, v = reg and p.resumeV or nil })
        end
    end
    -- (a stop routine that is itself the pause is noted as the pause first)
    for _, fn in ipairs(h.stops or {}) do watch(fn, stopIf[fn] or STOP) end
    local pauseHush, pauseNext = false, false
    local function install()
        for fn in pairs(byFn) do wrap(fn) end
    end
    install()
    local format = string.format
    local holder = nil                  -- (the player's record that holds the song, for a routine with `own`)
    -- (gen11) a song let go of while own.ticks had it unheard (holder.hush) is heard again: the next song is not
    local function dropHolder()
        if holder and holder.hush then hushed = false end
        holder = nil
    end
    -- (one wrapper around the machine's frame for good; it calls whichever driver is the newest: m.afterFrame)
    if m.runFrame and rd8 and not m.afterFrame then
        local run = m.runFrame
        m.runFrame = function(render)
            run(render)
            local f = m.afterFrame
            if f then f() end
        end
    end
    -- (0.30-8) The console's interrupts switched off for IOFF frames or more on end (the game writing its save, say):
    -- the game's music program cannot run then, and its song is not heard. The song is hushed for the rest of the
    -- stretch and heard again when they come back on. Asked for again within AGAIN frames of that, the song that was
    -- playing then is started again from its opening: the game started it over (a song asked for while it plays
    -- otherwise goes on). Looked at after every frame. (Measured on the test games: no game's song is heard with
    -- interrupts off for more than 8 frames on end; a save keeps them off for 26 to 62.)
    local IOFF, AGAIN = 20, 60
    local offFor, offSong, offHush, onAt, frameNo = 0, nil, false, nil, 0
    local function interruptsFrame()
        frameNo = frameNo + 1
        if rd8(0x04000208) % 2 == 1 and rd8(0x04000200) % 2 == 1 then
            if offFor >= IOFF then
                onAt = frameNo
                if offHush then offHush, hushed = false, false end
            end
            offFor = 0
        else
            offFor = offFor + 1
            if offFor == IOFF then
                offSong, onAt = music and not music.once and music.id or nil, nil
                if offSong and not hushed and listening() then offHush, hushed = true, true end
            end
        end
    end
    -- (asked for `key`: is it the song that was playing through such a stretch, asked for again just after it?)
    local function startsOver(key)
        if onAt and offSong == key and frameNo - onAt <= AGAIN then
            onAt, offSong = nil, nil
            return true
        end
        return false
    end
    -- (0.28) A game that asks for its songs and sounds by writing their numbers to bytes of its memory, where its
    -- music program looks for them (a cartridge that plays an older console's game does everything that way).
    -- hooks.pokes: the bytes the Workshop found (sound/gbafind.lua, "request bytes"). Each is read once after every
    -- frame; a number that was not there the frame before is a request.
    --   p.seen      the byte is not the one the game writes to but one that shows what the music program made of
    --               it: a number of its own for each sound (that number -> the request's)
    --   p.holds     it keeps the number for as long as a song lasts, so its going back to 0 ends the song
    --   p.quiet     numbers that stop the song
    --   p.hold / p.release   the song is kept going, unheard, between the two (the game is paused); it is heard
    --               again once the release's own sound is over, as in the game. A short tune caught by a hold is
    --               stopped, and played again from its opening at the release.
    -- (0.30-9) The game sending its sound to no speaker: neither recorded channel goes to one (SOUNDCNT_H bits 8, 9,
    -- 12 and 13 all off), and the tone channels are switched off or sent nowhere (SOUNDCNT_X bit 7, SOUNDCNT_L's high
    -- byte). Nothing of the game is heard then, its song included, though its music program may run on (doom2 does
    -- this for half a second at a time, as it writes its save). After UNHEARD frames of it on end the song is hushed,
    -- going on unheard, and heard again, where it has got to, once the game sends its sound out again. Looked at
    -- after every frame. (Measured on the test games: only doom2 does this after power-on.)
    local UNHEARD = 8
    local unheardFor, unheardHush = 0, false
    local function speakersFrame()
        local hi = rd8(0x04000083)
        local out = hi % 4 ~= 0 or floor(hi / 16) % 4 ~= 0 or (rd8(0x04000084) >= 128 and rd8(0x04000081) ~= 0)
        if out then
            unheardFor = 0
            if unheardHush then unheardHush, hushed = false, false end
        else
            unheardFor = unheardFor + 1
            if unheardFor == UNHEARD and music and not music.once and not hushed and listening() then unheardHush, hushed = true, true end
        end
    end
    local pokeFrame = nil
    local pokes, pokePoll = h.pokes, nil
    if pokes and #pokes > 0 and m.runFrame then
        local was, seenNow, songFrom, heldTune = {}, {}, nil, nil
        -- (just after power-on a game's memory may hold anything for a few frames, until the game has cleared it:
        -- nothing is taken for a request in the driver's first second)
        local frames, ARM = 0, 60
        for i = 1, #pokes do was[i] = rd8(pokes[i].addr) end
        pokeFrame = function()
            frames = frames + 1
            for i = 1, #pokes do
                local v = rd8(pokes[i].addr)
                if v ~= was[i] then
                    was[i] = v
                    if frames > ARM and #seenNow < 32 then seenNow[#seenNow + 1] = { i, v, listening() } end
                end
            end
        end
        pokePoll = function()
            if #seenNow == 0 then return end
            local list = seenNow
            seenNow = {}
            local now = listening()
            for _, e in ipairs(list) do
                local i, v = e[1], e[2]
                local p = pokes[i]
                local k = format("%03d", v)
                if v == 0 then
                    if p.holds and songFrom == i then songFrom, hushed = nil, false book.stop() end
                else
                    local released = p.release and p.release[k]
                    if released then hushed = false end
                    local n = v
                    if p.seen then n = p.seen[k] end
                    if n then
                        local kk = format("%03d", n)
                        local key = p.tag .. ((p.alias and p.alias[kk]) or kk)
                        if pack.music[key] then
                            hushed = false
                            book.ask(key, startsOver(key))
                            if not pack.music[key].once then songFrom = i end
                        elseif pack.sfx[key] then
                            if e[3] and now and not S.fast then playEffect("s" .. key .. ".ogg", pack.sfx[key], false) end
                            if released and now then
                                if music and ducking then duckUntil = math.max(duckUntil, GetTime() + pack.sfx[key].len) end
                                if heldTune and pack.music[heldTune] then book.ask(heldTune) end
                            end
                        elseif p.quiet and p.quiet[k] then
                            songFrom, hushed = nil, false
                            book.stop()
                        end
                    end
                    if released then heldTune = nil end
                    -- (0.29: a song the game carries on with from where it held it, p.carry frames after the release)
                    if released and now and music and music.held and music.heldBy == "game" and type(p.carry) == "number" then carrySong(p.carry) end
                    if p.hold and p.hold[k] and music and not music.fading then
                        if music.once then heldTune = music.id stopMusic()
                        elseif type(p.carry) == "number" and holdSong("game") then -- (its place kept)
                        elseif ducking then hushed = true
                        else stopMusic() end
                    end
                end
            end
        end
    end
    if m.runFrame and rd8 then
        m.afterFrame = function()
            interruptsFrame()
            speakersFrame()
            if pokeFrame then pokeFrame() end
        end
    end
    -- (0.30) the song held by one of the starts' s.hold numbers: the poll it was held in. It goes on unheard, and
    -- anything the game asks for in a later poll lets it be heard again (the start routine's own double, called in
    -- the same frame, does not). Without ducking the song cannot be kept going unheard: it plays on.
    -- (0.30) an effect that goes round (pack.sfx[key].loops: an engine's hum, say) is played again each time its
    -- recording ends, until the routine that started it asks for something else, a stop routine is called, or nobody
    -- is listening any more
    local fxLoop = nil
    -- (gen9) the loop a fixed start plays (s.fixed: a sound library's crowd or menu loop), stopped by the game and
    -- started again by the same routine within FIXED_GAP seconds (a whistle between two plays): the loop is kept going
    -- unheard in between and heard again where it has got to, instead of being cut off and started over. A loop has no
    -- opening to start over from that anyone could hear. Past FIXED_GAP, or another song asked for, it is stopped.
    local fixedKey, gap, FIXED_GAP = nil, nil, 2
    local function endLoop()
        if fxLoop then
            if fxLoop.handle then stopHandle(fxLoop.handle) end
            fxLoop = nil
        end
    end
    local function loopOn()
        if not fxLoop then return end
        if not listening() then endLoop() return end
        if GetTime() >= fxLoop.ends then
            local x = pack.sfx[fxLoop.key]
            fxLoop.handle = playEffect("s" .. fxLoop.key .. ".ogg", x, false)
            fxLoop.ends = GetTime() + x.len
        end
    end
    local polls, heldAt = 0, nil
    local songAt, TIDY = nil, 3         -- (0.30-9: the frame in which the song playing was asked for)
    local function letGo()
        if heldAt then heldAt, hushed = nil, false end
    end
    local function holdOn()
        if ducking and music and not music.once and not music.fading then hushed, heldAt = true, polls end
    end
    return {
        poll = function()
            install()                       -- (the game may have had its translated code thrown away and made again)
            polls = polls + 1
            if pokePoll then pokePoll() end
            if holder and holder.own.ticks then
                -- (gen11) own.ticks: the byte at own.flag of the player's record keeps changing while the song plays
                -- (its row or tick counter). Standing still for longer than own.ticks frames, the music program has
                -- stopped running (the game's pause menu): the song is held where it was, and carried on from there
                -- once the byte moves again. Without pieces of the song in the pack it goes on unheard instead.
                local o, b, f = holder.own, rd8(holder.at + holder.own.flag), m.frameNo
                if type(f) ~= "number" then f = polls end
                if b ~= holder.b or not holder.moved then
                    holder.b, holder.moved = b, f
                    if holder.still then
                        holder.still = false
                        if music and music.id == holder.key and music.held and music.heldBy == "game" then carrySong(0) end
                        if holder.hush then holder.hush, hushed = false, false end
                    end
                elseif not holder.still and f - holder.moved > o.ticks then
                    holder.still = true
                    -- (a tune that plays once has no pieces: it goes on unheard while the byte stands still)
                    if music and music.id == holder.key and not music.held and not music.fading then
                        if not music.once and holdSong("game") then
                            -- (the song stood still from the byte's last move on, not from now: held at that place)
                            music.held = max(0, music.held - (f - holder.moved) / FRAMES_PER_SECOND)
                        elseif ducking and not hushed then holder.hush, hushed = true, true end
                    end
                end
            elseif holder then
                local o = holder.own
                if floor(rd8(holder.at + o.flag) / o.mask) % 2 == 0 or rd32(holder.at + o.at) ~= holder.v then
                    -- (the song's player has stopped, or been given something else: the song is over, unless it
                    -- is a tune that plays once, which is left to end by itself)
                    local e = pack.music[holder.key]
                    holder = nil
                    if not (e and e.once) then book.stop() end
                end
            end
            loopOn()
            if gap and GetTime() > gap.till then
                gap, fixedKey = nil, nil
                hushed = false
                book.stop()
            end
            if #events == 0 then return end
            local list = events
            events = {}
            local now = listening()
            local started = false           -- (a start routine that calls another: the first one names the song)
            pauseNext = false
            for _, e in ipairs(list) do
                local s, v, on = e[1], e[2] or 0, e[3] and now
                -- (0.30) a stop routine handed one of the music program's other commands: nothing to do with the song
                local other = s.stop and not s.values[v]
                -- (gen7) a pause or resume told by its number, handed another: nothing to do with the song
                if (s.pause or s.resume) and s.v ~= nil and v ~= s.v then other = true end
                if heldAt and heldAt ~= polls and not other and not (s.pause or s.resume) then letGo() end
                if other then
                elseif s.pause then
                    -- (0.30-8) the game pauses its song: held in its place, or kept going unheard
                    if music and not music.once and not music.held and not music.fading then
                        if not holdSong("game") and ducking and not hushed then hushed, pauseHush = true, true end
                    end
                    pauseNext = true
                elseif s.resume then
                    -- (0.30-8) and lets it go on from there; unheard if the game's own setting says so
                    pauseNext = false
                    local quiet = s.volume and rd8 and rd8(s.volume) == 0 or false
                    if music and music.held and music.heldBy == "game" then
                        carrySong(s.carry)
                        pauseHush = false
                    end
                    if pauseHush and not quiet then hushed, pauseHush = false, false
                    elseif quiet and not pauseHush and music and not music.once and ducking then hushed, pauseHush = true, true end
                elseif s == STOP or s.stop then
                    endLoop()
                    -- (a stop routine called after a song was asked for in the same frame is the start routine's
                    -- own tidying up before it starts the song: it does not stop the song just asked for. Nor does
                    -- the one a pause calls on its way, 0.30-8)
                    -- (0.30-9: nor one called in the TIDY frames after a song was asked for, as the search has it: a
                    -- stop called only that soon after a start is part of starting a song)
                    local f = e[5]
                    if pauseNext then pauseNext = false
                    elseif not started and not (songAt and type(f) == "number" and f >= songAt and f - songAt <= TIDY) then
                        dropHolder()
                        if fixedKey and ducking and music and music.id == fixedKey and not music.once and not music.held and now then
                            if not gap then gap = { key = fixedKey, till = GetTime() + FIXED_GAP } hushed = true end
                        else
                            gap, fixedKey = nil, nil
                            book.stop()
                        end
                    end
                else
                    pauseNext = false
                    local n = s.reverse and s.reverse[v] or (not s.reverse and v) or nil
                    if s.fixed then n = 0 end
                    local own, at = s.own, e[4]
                    if n and own and not own.ticks and not (at and at >= 0x02000000 and at < 0x04000000 and rd32(at + own.at) == v) then n = nil end
                    if n then
                        -- (gen10: a number of four digits or more written out whole, as the Workshop keys it: a value the
                        -- game hands outside its list, 4294967295 for -1)
                        local k = n >= 1000 and format("%.0f", n) or format("%03d", n)
                        local key = s.tag .. (s.alias[k] or k)
                        local quiet = s.quiet and s.quiet[k]
                        -- (gen10: a number that does nothing at all does not end the routine's sound that goes round)
                        if fxLoop and fxLoop.s == s and fxLoop.key ~= key and quiet ~= false then endLoop() end
                        if quiet ~= nil then
                            if quiet and not started then
                                dropHolder()
                                book.stop()
                            end
                        elseif pack.music[key] then
                            if not started and s.fixed and gap and gap.key == key and music and music.id == key then
                                -- (gen9: the fixed start's loop again, within FIXED_GAP: heard again where it has got to)
                                started, gap = true, nil
                                hushed = false
                                songAt = e[5]
                            elseif not started then
                                started = true
                                -- (gen10) a new song asked for ends an effect that goes round, unless it was asked for in
                                -- this same poll (nfsu2's pause menu takes its race engine away; it asks for it again, with
                                -- the race song, as the race goes on)
                                if fxLoop and fxLoop.poll ~= polls and not (music and music.id == key) then endLoop() end
                                -- (0.30) a song asked for is heard, whatever another program of the game hushed before
                                if not pack.music[key].once then
                                    hushed = false
                                    gap = nil
                                    fixedKey = s.fixed and key or nil
                                end
                                book.ask(key, s.again or startsOver(key))
                                if not pack.music[key].once then songAt = e[5] end
                                dropHolder()
                                holder = own and at and { at = at, v = v, own = own, key = key } or nil
                            end
                        elseif pack.sfx[key] then
                            local x = pack.sfx[key]
                            if x.loops then
                                if on and not S.fast and not (fxLoop and fxLoop.key == key) then
                                    endLoop()
                                    fxLoop = { key = key, s = s, handle = playEffect("s" .. key .. ".ogg", x, false), ends = GetTime() + x.len, poll = polls }
                                end
                            elseif on and not S.fast then playEffect("s" .. key .. ".ogg", x, false) end
                        end
                        if s.hold and (s.hold[k] or s.hold[s.alias[k] or k]) and on and not started then holdOn() end
                    end
                end
            end
        end,
        -- (the song the game last asked for: it is still the game's song after the console was put away and taken
        -- out again, or the sound switched off and on)
        currentSong = function() return book.last end,
        setSong = book.set,
        afterOnce = function() return book.last end,
        tracks = true,
        fading = function() return nil end,
        alarm = function() return false end,
    }
end

-- Game Boy Advance games: the music program nearly all of them share ("m4a"). There is nowhere
-- to set a breakpoint in a translated game, and no need: the program keeps a small record for each
-- of its players (one for the song, three for sound effects, two for cries) saying which piece it
-- holds, whether it is going, and how far in it is. Those records are read after every frame.
function drivers.m4a()
    local h = hooks
    local handover = h.handover and true or false
    local rd8, rd32 = machine.rd8, machine.rd32
    local number = {}                       -- where a piece lives in the cartridge -> its number in the game's list
    for n = h.songs - 1, 0, -1 do number[rd32(h.songTable + n * 8)] = n end
    local cries = h.cryTable and (h.cryTableReverse - h.cryTable) / 12 or 0
    -- Which player carries the music: the first, unless the pack says otherwise (h.bgm; a few games keep their
    -- songs on another, The Minish Cap on its 32nd). Every other player is a channel for sound effects, and a new
    -- sound on a channel cuts off the one before it (the "mask" is that channel's own bit).
    local bgmAt = h.bgm or 1
    local players = {}
    for i, at in ipairs(h.players) do
        local mask = 0
        if i ~= bgmAt then mask = h.bgm and 2 ^ (i - 1) or 2 ^ (i - 2) end
        players[#players + 1] = { at = at, bgm = (i == bgmAt), mask = mask, hdr = 0, on = false, clock = 0 }
    end
    local bgmPlayer = h.players[bgmAt]
    for _, at in ipairs(h.cryPlayers or {}) do players[#players + 1] = { at = at, cry = true, mask = 256, hdr = 0, on = false, clock = 0 } end
    local function keyOf(hdr)
        local n = number[hdr]
        return n and ("%03d"):format(n)
    end
    local function going(status) return status < 2147483648 and status % 65536 ~= 0 end
    local function cry(hdr)
        if hdr < 33554432 or hdr >= 67108864 then return end
        local idx = (rd32(hdr + 4) - h.cryTable) / 12
        if idx < 0 or idx >= cries or idx % 1 ~= 0 then return end      -- (played backwards for a move, or not a cry at all)
        -- the game bends a cry by pitch and length; pick the recording made the same way
        local length = rd8(hdr + 0x2E) + rd8(hdr + 0x2F) * 256
        local pitch = rd8(hdr + 0x2A) * 256 + rd8(hdr + 0x12) * 2 - 128
        local how = (length <= 30 and "d") or (pitch < 14720 and "f") or (pitch < 15180 and "w") or "n"
        local key = ("%03d_%s"):format(idx, how)
        if not pack.cry[key] then key = ("%03d_n"):format(idx) end
        local x = pack.cry[key]
        if x then
            playEffect("c" .. key .. ".ogg", x, false)
            softUntil = GetTime() + x.len
        end
    end
    local function look(act)
        for i = 1, #players do
            local p = players[i]
            local hdr, status, clock = rd32(p.at), rd32(p.at + 4), rd32(p.at + 12)
            -- (0.30) a record whose piece is not in the cartridge is no player's any more: a game with a second music
            -- program of its own may have written over the shared driver's records. It plays nothing.
            local on = hdr >= 0x08000000 and hdr < 0x0A000000 and going(status)
            -- (0.30) hooks.handover: the game hands its music over to a program of its own (pack.also) and writes over
            -- these records: only a song of the cartridge's list counts on the song's player
            if handover and p.bgm and on and not keyOf(hdr) then on = false end
            -- a fresh start: another piece, or the count of beats gone back to the beginning
            -- (a piece carried on with after a pause keeps its count)
            local started = on and (hdr ~= p.hdr or clock < p.clock or (not p.on and p.clock == 0))
            if not act then
                -- (just taking stock)
            elseif p.bgm then
                if started then
                    hushed = false
                    playSong(keyOf(hdr) or "")
                elseif on and not p.on then                 -- carried on with, after a fanfare say
                    hushed = false
                    local key = keyOf(hdr)
                    if key and not (music and music.id == key) then playSong(key) end
                elseif p.on and not on then
                    -- (0.30: after a hand-over, only the song this program started is its to hush or stop)
                    if handover and not (music and music.id == keyOf(p.hdr)) then
                    elseif ducking and music and not music.fading then hushed = true else stopMusic() end
                end
            elseif p.cry then
                if started and not S.fast then cry(hdr) end
            else
                if started then
                    local key = keyOf(hdr)
                    local x = key and pack.sfx[key]
                    p.fx = nil
                    stopEffectsOn(p.mask)
                    if x and not S.fast then
                        playEffect("s" .. key .. ".ogg", x, false)
                        p.fx = { key = key, ends = GetTime() + x.len, loops = x.loops }
                    end
                elseif p.on and not on then
                    if p.fx and p.fx.loops then stopEffectsOn(p.mask) end
                    p.fx = nil
                elseif on and p.fx and p.fx.loops and GetTime() >= p.fx.ends then
                    -- a sound that goes round and round (rain, say) has reached the end of its recording
                    local x = pack.sfx[p.fx.key]
                    playEffect("s" .. p.fx.key .. ".ogg", x, false)
                    p.fx.ends = GetTime() + x.len
                end
            end
            p.hdr, p.on, p.clock = hdr, on, clock
        end
    end
    return {
        poll = function() look(true) end,
        prime = function() hushed = false look(false) end,
        currentSong = function()
            local at = bgmPlayer
            if going(rd32(at + 4)) then return keyOf(rd32(at)) end
        end,
        fading = function()
            local at = bgmPlayer
            local every = machine.rd16(at + 0x24)
            local level = machine.rd16(at + 0x28)
            local hdr = rd32(at)
            if every > 0 and level % 4 < 2 and going(rd32(at + 4)) and hdr >= 0x08000000 and hdr < 0x0A000000 and not (handover and not keyOf(hdr)) then
                return floor(floor(level / 16) * every / 59.7 * 1000)
            end
        end,
        alarm = function() return false end,
    }
end

-- MekkaBoy's own games (games/gba): the game writes what it wants into a mailbox in its working memory
-- (a magic word, song number, a count that changes with each request, sound number, its count), and the
-- recording of that number plays. Song 255 means silence.
function drivers.native()
    local rd8, rd32 = machine.rd8, machine.rd32
    local at = hooks.mailbox or 0x03007E00
    local last = {}
    local function key(n) return ("%03d"):format(n) end
    local function look(act)
        if rd32(at) ~= 0x4E53424D then return end
        local song, songSeq, fx, fxSeq = rd8(at + 4), rd8(at + 5), rd8(at + 6), rd8(at + 7)
        if act then
            if songSeq ~= last.songSeq then
                hushed = false
                if song == 255 then stopMusic() else playSong(key(song)) end
            end
            if fxSeq ~= last.fxSeq and not S.fast then
                local x = pack.sfx[key(fx)]
                if x then playEffect("s" .. key(fx) .. ".ogg", x, x.duck and true or false) end
            end
        end
        last.songSeq, last.fxSeq = songSeq, fxSeq
    end
    return {
        poll = function() look(true) end,
        prime = function() look(false) end,
        currentSong = function()
            if rd32(at) ~= 0x4E53424D then return nil end
            local song = rd8(at + 4)
            if song ~= 255 then return key(song) end
        end,
        fading = function() return nil end,
        alarm = function() return false end,
    }
end

local function resync()
    stopEffects()
    hushed = false
    if driver.prime then driver.prime() end
    local key = driver.currentSong()
    if key and pack.music[key] then
        startMusic(key)
    else
        stopMusic()
    end
end

local function setBreakpoints()
    if not (machine and machine.setBreakpoints) then return end
    -- (a driver that keeps count of the game's song by itself goes on doing so with the sound switched off)
    if not (pack and driver and (enabled() or driver.tracks)) then
        machine.setBreakpoints(nil)
        return
    end
    machine.setBreakpoints(driver.breakpoints)
end

-- ----------------------------------------------------------- ticker ---
local ticker = CreateFrame("Frame")
ticker:Hide()
local pollAcc = 0
ticker:SetScript("OnUpdate", function(_, elapsed)
    if not session then return end
    local now = GetTime()
    if jingle and now >= jingle.ends then jingle = nil end
    if music and music.seam and now >= music.seam - loopLead() then chainLoop() end
    if music and music.next and now >= music.next.at - loopLead() then nextPiece() end
    if music and now >= music.ends then
        if music.once then
            music = nil
            -- (a game found by the Workshop: a short tune played over the song; the song carries on after it)
            if driver and driver.afterOnce and listening() then
                local key = driver.afterOnce()
                if key and pack.music[key] then startMusic(key) end
            end
        else startMusic(music.id) end
    end
    local base = level()
    tuneEffects()
    -- The game client drops a song left at no volume at all (and will not start one there), so a
    -- song does not come back by itself when the volume does: it is started again from its opening.
    if base <= 0 then
        silenced = true
    elseif silenced and machine and pack and driver and listening() then
        silenced = false
        resync()
    end
    if paused or hushed or jingle or now < duckUntil then setVolume(math.min(quietLevel(), base))
    elseif now < softUntil then setVolume(base * 0.35)
    else setVolume(base) end

    -- a song that should be heard: is it still there? (see `sounding`; a start the client refused counts as gone)
    if paused or hushed or jingle or now < duckUntil or base <= 0 then quietAt = now end
    if music and not music.once and quietAt ~= now and now >= lookAt and machine and listening() then
        lookAt = now + 0.5
        if now - music.began >= 1 and now - quietAt >= 0.5 and now < music.ends - 1 then
            local there = true
            if not music.handle then there = false else there = sounding(music.handle) end
            if there == false then
                misses = misses + 1
                if music.handle and not everHeard and misses > 3 then
                    askOK, note.gaveUp = false, "never a yes"       -- (it says no to everything: not to be gone by)
                else
                    note.back = note.back + 1
                    if not music.handle then note.failedStarts = note.failedStarts + 1 end
                    if now - quietAt < 10 then note.afterQuiet = note.afterQuiet + 1 end
                    startMusic(music.id)
                    lookAt = now + lookWait
                    lookWait = math.min(lookWait * 2, 8)
                end
            elseif there then misses, lookWait = 0, 1 end
        end
    end

    pollAcc = pollAcc + elapsed
    if pollAcc < 0.1 then return end
    pollAcc = 0
    if not (machine and listening()) then return end
    -- the game fading a song out
    local fadeMs = music and not music.fading and driver.fading()
    if fadeMs then
        music.fading = true
        stopHandle(music.handle, fadeMs)
        music.handle = nil
        music.once = true
    end
    -- the low-health alarm
    if pack.danger then
        local on = driver.alarm() and not S.fast
        if on and (not danger or now >= danger.ends) then
            local willPlay, handle = playFx(pack.dir .. "danger.ogg")
            danger = { handle = willPlay and handle or nil, ends = now + pack.danger }
        elseif not on and danger then
            stopHandle(danger.handle)
            danger = nil
        end
    end
end)

local function beginSession()
    if session then return end
    session = true
    ducking = MB.Opt("duck", true)
    volume = nil
    if ducking then
        local db = MB.DB()
        if not db.soundRestore then
            db.soundRestore = { volume = GetCVar("Sound_MusicVolume"), enable = GetCVar("Sound_EnableMusic") }
        end
        SetCVar("Sound_EnableMusic", "1")
        setVolume(level())
    end
    fxVolume = nil
    silenced = false
    tuneEffects()
    borrowBackground()
    PlayMusic(SILENCE)      -- hushes the world's music while the console plays
    ticker:Show()
end

local function endSession()
    if not session then return end
    session = false
    ticker:Hide()
    stopMusic()
    stopEffects()
    StopMusic()
    restoreSettings()
end

-- (0.28) a game with two music programs (the shared one for part of it, another for the rest: the Workshop writes
-- the second under pack.also = { engine, hooks }): both are listened to. Their files never clash: the second
-- program's are named by start routine and number ("a012").
local function both(a, b)
    return {
        poll = function() if a.poll then a.poll() end if b.poll then b.poll() end end,
        prime = function() if a.prime then a.prime() end if b.prime then b.prime() end end,
        currentSong = function() return a.currentSong() or b.currentSong() end,
        setSong = (a.setSong or b.setSong) and function(key) if a.setSong then a.setSong(key) end if b.setSong then b.setSong(key) end end or nil,
        afterOnce = (a.afterOnce or b.afterOnce) and function() return (a.afterOnce and a.afterOnce()) or (b.afterOnce and b.afterOnce()) or nil end or nil,
        tracks = a.tracks or b.tracks,
        fading = function() return a.fading() or b.fading() end,
        alarm = function() return a.alarm() or b.alarm() end,
        breakpoints = a.breakpoints or b.breakpoints,
    }
end
local function makeDriver(p)
    hooks = p.hooks
    local ok, d = pcall(drivers[p.engine] or error)         -- a pack for a music program this version does not know
    if not (ok and hooks) then return nil end
    if p.also and p.also.hooks and drivers[p.also.engine] then
        hooks = p.also.hooks
        local ok2, d2 = pcall(drivers[p.also.engine])
        hooks = p.hooks
        if ok2 and d2 then d = both(d, d2) end
    end
    return d
end

-- ------------------------------------------------ the console's calls ---
-- a game has been switched on (or replaced)
function S.Attach(m, title)
    if session then stopMusic() stopEffects() end
    machine = m
    pack = m and MB.SoundPacks[title] or nil
    hooks = pack and pack.hooks
    driver = nil
    if pack then
        driver = makeDriver(pack)
        if not driver then pack, hooks = nil, nil end
    end
    setBreakpoints()
end

-- the game is running
function S.Run()
    if not (machine and pack and enabled()) then return end
    local fresh = not session
    beginSession()
    paused, live = false, true
    if fresh or not music then
        local base = level()
        if base > 0 then setVolume(base) silenced = false end     -- (a song will not start at no volume)
        resync()
    elseif music.held and music.heldBy == "console" then carrySong(0)   -- (0.29: from where the console held it)
    end
end

-- (Game Boy Advance) a frame or more of the game has gone by: see what its music program is up to
function S.Poll()
    if driver and driver.poll and (driver.tracks or (session and listening())) then pcall(driver.poll) end
end

-- the game is paused. A song cannot be paused: it carries on unheard and is heard again, further along, when the
-- game carries on (see HUSH). Where the client cannot say afterwards whether the song is still there, it is
-- stopped instead and starts again from its opening. (0.29) A song the pack has pieces of is held in its place
-- instead, and carried on from there (holdSong).
function S.Pause()
    if not session then return end
    paused = true
    for i = #effects, 1, -1 do
        stopHandle(effects[i].handle)
        effects[i] = nil
    end
    if danger then stopHandle(danger.handle) danger = nil end
    stopJingle()
    -- (0.29) a song with pieces is held in its place, and carried on from there when the game is (carrySong)
    if holdSong("console") then setVolume(math.min(quietLevel(), level())) return end
    if ducking and canAsk() then setVolume(math.min(HUSH, level()))
    else
        stopMusic()
        if ducking then setVolume(0) end
    end
end

-- for the notes kept at logout: can this client say whether a sound is still sounding, and how often a song had
-- to be brought back
function S.Notes()
    return { canAsk = (C_Sound and C_Sound.IsPlaying) and true or false, trusted = askOK, heardYes = everHeard, gaveUp = note.gaveUp,
             broughtBack = note.back, afterQuiet = note.afterQuiet, failedStarts = note.failedStarts, loops = S.loops, pieces = S.pieces,
             inBackground = select(2, pcall(GetCVar, "Sound_EnableSoundWhenGameIsInBG")) }
end

-- the console was put away, or the game stopped
function S.Stop()
    live, paused = false, false
    endSession()
end

-- the game jumped somewhere else (a memory valve was loaded)
-- song: the game's song when that valve was kept (S.Song(); false = none), for a game whose memory does not say
function S.Resync(song)
    if song ~= nil and pack and driver and driver.setSong then pcall(driver.setSong, song) end
    if session and machine and pack then resync() end
end

-- the game's song as far as only we know it, to keep with a memory valve or the resume point: a name, false for
-- none, or nil for a game whose memory says which song it is in (nothing to keep)
function S.Song()
    if not (pack and driver and driver.setSong) then return nil end
    local ok, key = pcall(driver.currentSong)
    return ok and key or false
end

-- rewinding: silence, then pick the song up again where the game ends up
function S.SetRewinding(on)
    if not session then return end
    if on and live then
        live = false
        stopMusic()
        stopEffects()
    elseif not on and not live then
        live = true
        resync()
    end
end

S.fast = false   -- fast-forward: songs carry on, effects are skipped

function S.Describe()
    if not machine then return "Switch the console on first." end
    if not pack then
        return "No sound for this game. Pick its file at workshop.mekkaboy.com and press Make the cartridge: the Workshop records the sound it can find into the cartridge folder, and says so when it finds none."
    end
    local songs, fx, cries = 0, 0, 0
    for _ in pairs(pack.music) do songs = songs + 1 end
    for _ in pairs(pack.sfx) do fx = fx + 1 end
    for _ in pairs(pack.cry) do cries = cries + 1 end
    return ("Sound is %s, ducking %s, in the background %s. Pack: %s - %d songs, %d sound effects, %d cries. %s")
        :format(enabled() and "on" or "off", MB.Opt("duck", true) and "on" or "off", MB.Opt("soundBackground", true) and "on" or "off",
                pack.game or "?", songs, fx, cries, S.DescribeVolume())
end

-- ------------------------------------------------------------ volume ---
function S.Level() return level() end              -- 0..1, for the wheel on the body
function S.DescribeVolume()
    local v = own()
    if not v then return "Volume follows your Sound Effects slider (turn the console's wheel, or /mb volume 0-100, for a volume of its own)." end
    if not MB.Opt("duck", true) then return "The console's own volume needs /mb sound duck on; until then it follows your Sound Effects slider." end
    if fxRefused then
        return ("Console volume %d%% for songs. This game client would not give effects a channel of their own, so those follow your Sound Effects slider."):format(floor(v * 100 + 0.5))
    end
    return ("Console volume %d%%, apart from the rest of WoW (/mb volume auto goes back to following the Sound Effects slider)."):format(floor(v * 100 + 0.5))
end

-- set the console's own volume: 0..1, or nil to follow the Sound Effects slider again
function S.SetVolume(v)
    local db = MB.DB()
    if v == nil then
        db.opt.volume = nil
        -- hand Ambience back now; effects still sounding there finish at the world's level
        local keep = db.soundRestore
        if keep and keep.fxVolume then
            SetCVar("Sound_AmbienceVolume", keep.fxVolume)
            SetCVar("Sound_EnableAmbience", keep.fxEnable)
            keep.fxVolume, keep.fxEnable = nil, nil
        end
        fxChannel, fxVolume = "SFX", nil
    else
        db.opt.volume = (v < 0 and 0) or (v > 1 and 1) or v
        if session then tuneEffects() end
    end
    return level()
end

-- one notch up or down (a tenth). Returns the new level.
function S.Nudge(steps)
    local now = floor(level() * 10 + 0.5) + steps
    return S.SetVolume(((now < 0 and 0) or (now > 10 and 10) or now) / 10)
end

MB.AddCommand("volume", "volume <0-100>|up|down|auto - the console's own volume, apart from the rest of WoW (auto: follow the Sound Effects slider)", function(rest)
    rest = (rest or ""):lower()
    local n = tonumber(rest)
    if rest == "auto" then S.SetVolume(nil)
    elseif rest == "up" then S.Nudge(1)
    elseif rest == "down" then S.Nudge(-1)
    elseif n and n >= 0 and n <= 100 then S.SetVolume(n / 100)
    elseif rest ~= "" then MB.Print("Use /mb volume 0 to 100, up, down, or auto.") return end
    if MB.SetVolumeKnob then MB.SetVolumeKnob(level()) end
    MB.Print(S.DescribeVolume())
end)

-- the sound settings changed: start again the new way
function S.Reapply()
    setBreakpoints()
    local was = live
    S.Stop()                      -- hands back anything borrowed; the new way starts clean
    if enabled() and (was or (MB.IsRunning and MB.IsRunning()) or (MB.Advance and MB.Advance.IsOpen and MB.Advance.IsOpen())) then S.Run() end
end
function S.SetEnabled(on)
    MB.DB().opt.sound = on and true or false
    S.Reapply()
end

function S.SetBackground(on)
    MB.DB().opt.soundBackground = on and true or false
    S.Reapply()
end
MB.AddCommand("sound", "sound on|off, sound duck on|off, sound background on|off - the game's music and sounds (needs a soundtrack pack); duck: songs go silent under cries, as on the console; background: sound carries on while another window is in front", function(rest)
    local db = MB.DB()
    local changed = true
    if rest == "on" then db.opt.sound = true
    elseif rest == "off" then db.opt.sound = false
    elseif rest == "duck on" then db.opt.duck = true
    elseif rest == "duck off" then db.opt.duck = false
    elseif rest == "background on" then db.opt.soundBackground = true
    elseif rest == "background off" then db.opt.soundBackground = false
    else changed = false end
    if changed then S.Reapply() end
    MB.Print(S.Describe())
end)

-- If the game client closed while the console was open, the borrowed
-- settings are still in our keeping: put them back first thing.
MB.onLogin[#MB.onLogin + 1] = restoreSettings
local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGOUT")
ev:SetScript("OnEvent", function() S.Stop() restoreSettings() end)
