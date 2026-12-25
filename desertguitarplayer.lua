--[[
  DESERT BUS - ADVANCED GUITAR MIDI PLAYER  (N3ON build)
  Drop a MIDI at:  <executor workspace>/desertguitarplayer/yourmidihere.mid
  Optional config: <executor workspace>/desertguitarplayer/config.json
      {"SPEED":1.0,"TRANSPOSE":0,"LEAD_IN":1.0,"ANALYZE_ONLY":false,"AUTOSTART":false,"FILE":"yourmidihere.mid"}

  Hotkeys:  F6 = play   F7 = stop   F8 = reload MIDI + re-analyse

  HOW IT PLAYS (verified from the game's own Guitar scripts):
    Advanced mode has 20 "column" keys (fret) + 6 "string" keys.
      columns : E R T Y U P - = [ ] F G H J K L ; ' M ,   (col 1..20)
      strings : N B V C X Z  (string 1..6)  open notes 65 60 56 51 46 41
      note    = open + col - 1      (game note number == MIDI note number)
    The game only plays a note from a REAL InputBegan (keyboard) event, which then
    fires RemoteEvent:FireServer(note, keyIdx) -> server plays it for everyone.
    So this script presses real OS keys (keyclick). Roblox window MUST be focused;
    it auto-pauses when you alt-tab.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local StarterGui = game:GetService("StarterGui")
local GuiService = game:GetService("GuiService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

-- Singleton kill-switch: tear down ANY previous copy even if run outside live-reload
do
	local old = CoreGui:FindFirstChild("__DGP_KILL")
	if old and old:IsA("BindableEvent") then
		pcall(function() old:Fire() end)
		pcall(function() old:Destroy() end)
	end
	for _, sg in ipairs(CoreGui:GetChildren()) do
		if sg:IsA("ScreenGui") then
			for _, d in ipairs(sg:GetDescendants()) do
				if d:IsA("TextLabel") and d.Text == "Desert Guitar Player" then
					pcall(function() sg:Destroy() end)
					break
				end
			end
		end
	end
end
local killEvt = Instance.new("BindableEvent")
killEvt.Name = "__DGP_KILL"
killEvt.Parent = CoreGui

local CFG = {
	FOLDER = "desertguitarplayer",
	FILE = "yourmidihere.mid",
	SPEED = 1.0,          -- playback speed multiplier
	TRANSPOSE = 0,        -- semitones, applied before octave folding
	LEAD_IN = 1.0,        -- seconds of silence after pressing F6
	MAX_PER_FRAME = 32,
	MAX_NPS = 0,          -- optional onset thinning (0 = keep all onsets, let Auto BPM handle speed)
	CHORD_MAX = 3,        -- notes kept per slot (melody + bass + harmony)
	DROP_LOW = false,     -- false = fold low bass notes up an octave so beats never vanish
	SAFE_NPS = 35,        -- peak notes/sec the guitar handled cleanly in testing (29 ok)   -- safety cap on notes fired in one frame
	AUTO_EQUIP = true,
	AUTO_ADVANCED = true,
	AUTO_BPM = true,      -- auto-detect safe BPM per section from the .mid's onset spacing
	TARGET_GAP_MS = 20,   -- min ms between consecutive onsets (20ms = 50 onsets/sec, safe at 60 FPS)
	AUTO_MIN_SPEED = 0.35, -- floor for dynamic auto-BPM multiplier
	AUTO_ADJUST = false,
	AUTOSTART = false,
	ANALYZE_ONLY = false,
	START_KEY = Enum.KeyCode.F6,
	STOP_KEY = Enum.KeyCode.F7,
	RELOAD_KEY = Enum.KeyCode.F8,
}

-- guitar layout ---------------------------------------------------------------
local OPEN = { 65, 60, 56, 51, 46, 41 }                 -- string 1..6 (N B V C X Z)
local STRING_VK = { 0x4E, 0x42, 0x56, 0x43, 0x58, 0x5A } -- N B V C X Z
local COL_VK = {                                          -- col 1..20
	0x45, 0x52, 0x54, 0x59, 0x55, 0x50, 0xBD, 0xBB, 0xDB, 0xDD,
	0x46, 0x47, 0x48, 0x4A, 0x4B, 0x4C, 0xBA, 0xDE, 0x4D, 0xBC,
}
local NOTE_MIN, NOTE_MAX = 41, 65 + 19 -- 41..84

local function log(...) print("[DGP]", ...) end
local function notify(title, text)
	pcall(function()
		StarterGui:SetCore("SendNotification", { Title = title, Text = text, Duration = 5 })
	end)
	log(title, text)
end

-- cross-executor compatibility shim -------------------------------------------
local _tapKey = keyclick
if typeof(_tapKey) ~= "function" then
	if typeof(keypress) == "function" and typeof(keyrelease) == "function" then
		_tapKey = function(vk)
			keypress(vk)
			keyrelease(vk)
		end
		log("compat: using keypress/keyrelease fallback for keyclick")
	else
		error("[DGP] Executor is missing keyclick() and keypress()/keyrelease() - unsupported.")
	end
end
local _isActive = (typeof(isrbxactive) == "function" and isrbxactive)
	or (typeof(iswindowactive) == "function" and iswindowactive)
	or (typeof(isgameactive) == "function" and isgameactive)
	or function() return true end
if typeof(readfile) ~= "function" or typeof(isfile) ~= "function" or typeof(listfiles) ~= "function" then
	error("[DGP] Executor is missing required filesystem APIs (isfile / listfiles / readfile).")
end
if typeof(writefile) == "function" then
	local okBin, binLen = pcall(function()
		local tp = "__dgp_bintest.tmp"
		writefile(tp, "MThd\0\0\0\6")
		local d = readfile(tp)
		if typeof(delfile) == "function" then pcall(delfile, tp) end
		return #d
	end)
	if okBin and binLen ~= 8 then
		log("WARNING: readfile() appears to truncate null bytes - .mid parsing will fail on this executor!")
	end
end

-- config file -----------------------------------------------------------------
pcall(function()
	local p = CFG.FOLDER .. "/config.json"
	if isfile(p) then
		for k, v in pairs(HttpService:JSONDecode(readfile(p))) do
			if CFG[k] ~= nil and type(CFG[k]) == type(v) then CFG[k] = v end
		end
	end
end)
pcall(function() if not isfolder(CFG.FOLDER) then makefolder(CFG.FOLDER) end end)

-- MIDI parser -----------------------------------------------------------------
local function parseMidi(data)
	local pos = 1
	local function u8() local b = data:byte(pos); pos += 1; return b end
	local function u16() local a, b = data:byte(pos, pos + 1); pos += 2; return a * 256 + b end
	local function u32()
		local a, b, c, d = data:byte(pos, pos + 3); pos += 4
		return ((a * 256 + b) * 256 + c) * 256 + d
	end
	local function vlq()
		local v = 0
		while true do
			local b = u8()
			v = v * 128 + (b % 128)
			if b < 128 then return v end
		end
	end

	assert(data:sub(1, 4) == "MThd", "not a MIDI file (no MThd)")
	pos = 5
	local hlen = u32()
	local format, ntrk, div = u16(), u16(), u16()
	pos = 9 + hlen
	assert(div < 0x8000, "SMPTE time division not supported")

	local notes, tempos, names = {}, {}, {}
	for _ = 1, ntrk do
		if data:sub(pos, pos + 3) ~= "MTrk" then break end
		pos += 4
		local len = u32()
		local tend = pos + len
		local tick, status = 0, 0
		while pos < tend do
			tick += vlq()
			local b = data:byte(pos)
			if b >= 0x80 then status = b; pos += 1 end
			if status == 0xFF then
				local mt = u8()
				local ml = vlq()
				if mt == 0x51 and ml == 3 then
					local a, b2, c = data:byte(pos, pos + 2)
					tempos[#tempos + 1] = { tick = tick, us = (a * 256 + b2) * 256 + c }
				elseif (mt == 0x03 or mt == 0x01) and ml > 0 then
					names[#names + 1] = data:sub(pos, pos + ml - 1)
				end
				pos += ml
			elseif status == 0xF0 or status == 0xF7 then
				pos += vlq()
			else
				local hi, ch = status - status % 16, status % 16
				local d1 = u8()
				local d2
				if hi ~= 0xC0 and hi ~= 0xD0 then d2 = u8() end
				if hi == 0x90 and d2 and d2 > 0 and ch ~= 9 then
					notes[#notes + 1] = { tick = tick, note = d1, vel = d2 }
				end
			end
		end
		pos = tend
	end

	table.sort(tempos, function(a, b) return a.tick < b.tick end)
	table.sort(notes, function(a, b) if a.tick ~= b.tick then return a.tick < b.tick end return a.note < b.note end)
	if #tempos == 0 or tempos[1].tick > 0 then table.insert(tempos, 1, { tick = 0, us = 500000 }) end

	-- tick -> seconds
	local segs, t0 = {}, 0
	for i, tp in ipairs(tempos) do
		segs[i] = { tick = tp.tick, sec = t0, us = tp.us }
		local nxt = tempos[i + 1]
		if nxt then t0 += (nxt.tick - tp.tick) * tp.us / 1e6 / div end
	end
	local si = 1
	for _, n in ipairs(notes) do
		while segs[si + 1] and segs[si + 1].tick <= n.tick do si += 1 end
		local s = segs[si]
		n.t = s.sec + (n.tick - s.tick) * s.us / 1e6 / div
	end
	return { notes = notes, tempos = tempos, segs = segs, names = names, div = div, format = format }
end

-- analysis --------------------------------------------------------------------
local PC = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }

local function analyse(m, fileName)
	local notes = m.notes
	local r = { count = #notes }
	if #notes == 0 then return r end
	r.duration = notes[#notes].t
	local minB, maxB = math.huge, 0
	for _, tp in ipairs(m.tempos) do
		local bpm = 60e6 / tp.us
		minB, maxB = math.min(minB, bpm), math.max(maxB, bpm)
	end
	r.bpmStart, r.bpmMin, r.bpmMax = 60e6 / m.tempos[1].us, minB, maxB
	-- average bpm = total beats / total minutes
	r.bpmAvg = (notes[#notes].tick / m.div) / (math.max(r.duration, 0.001) / 60)
	-- peak notes per second (1s window)
	local j, peak = 1, 0
	for i = 1, #notes do
		while notes[i].t - notes[j].t > 1 do j += 1 end
		peak = math.max(peak, i - j + 1)
	end
	r.peakNps, r.avgNps = peak, #notes / math.max(r.duration, 0.001)
	-- pitch stats
	local hist, lo, hi = {}, 127, 0
	for _, n in ipairs(notes) do
		local pc = n.note % 12
		hist[pc] = (hist[pc] or 0) + 1
		lo, hi = math.min(lo, n.note), math.max(hi, n.note)
	end
	local topPc, topC = 0, 0
	for pc, c in pairs(hist) do if c > topC then topPc, topC = pc, c end end
	r.lo, r.hi, r.topPc = lo, hi, PC[topPc + 1]
	r.outOfRange = 0
	for _, n in ipairs(notes) do if n.note < NOTE_MIN or n.note > NOTE_MAX then r.outOfRange += 1 end end

	-- Rush E detection (heuristic)
	local hay = (fileName .. " " .. table.concat(m.names, " ")):lower():gsub("[%s_%-%.]", "")
	if hay:find("rushe", 1, true) then
		r.rushE = "YES (name match)"
	elseif topPc == 4 and r.peakNps >= 12 and #notes >= 800 then
		r.rushE = "LIKELY (E-centred, very dense)  [heuristic]"
	else
		r.rushE = "NO"
	end
	return r
end

local function report(r, fileName)
	log("==== MIDI REPORT: " .. fileName .. " ====")
	if r.count == 0 then log("no notes found") return end
	log(("notes: %d | length: %.1fs | range: %d..%d (guitar can do %d..%d) | out of range: %d (octave-folded)")
		:format(r.count, r.duration, r.lo, r.hi, NOTE_MIN, NOTE_MAX, r.outOfRange))
	log(("BPM start %.1f | min %.1f | max %.1f | avg %.1f"):format(r.bpmStart, r.bpmMin, r.bpmMax, r.bpmAvg))
	log(("notes/sec: avg %.1f | PEAK %d  (each note = 1-2 key presses, game reads input once per frame)")
		:format(r.avgNps, r.peakNps))
	log("most common pitch class: " .. r.topPc)
	log("RUSH E: " .. r.rushE)
end

-- planner: MIDI note -> (column, string) --------------------------------------
local function fold(note)
	note += CFG.TRANSPOSE
	while note < NOTE_MIN do note += 12 end
	while note > NOTE_MAX do note -= 12 end
	return note
end

local function candidates(note)
	local c = {}
	for s = 1, 6 do
		local col = note - OPEN[s] + 1
		if col >= 1 and col <= 20 then c[#c + 1] = { s = s, col = col } end
	end
	return c
end

local function plan(m)
	local ev, cur = {}, nil
	local notes, i = m.notes, 1
	while i <= #notes do
		local j = i
		while j < #notes and math.abs(notes[j + 1].t - notes[i].t) < 0.0005 do j += 1 end
		local pending, seen = {}, {}
		for k = i, j do
			local n = fold(notes[k].note)
			if not seen[n] then seen[n] = true; pending[#pending + 1] = n end
		end
		local usedStr = {}
		while #pending > 0 do
			local bestI, bestC, bestCost
			for pi, n in ipairs(pending) do
				for _, c in ipairs(candidates(n)) do
					local cost = (cur and math.abs(c.col - cur) or 0) + (usedStr[c.s] and 100 or 0)
					if not bestCost or cost < bestCost then bestI, bestC, bestCost = pi, c, cost end
				end
			end
			table.remove(pending, bestI)
			usedStr[bestC.s] = true
			local e = { t = notes[i].t, strVK = STRING_VK[bestC.s], colVKRaw = COL_VK[bestC.col] }
			if bestC.col ~= cur then e.colVK = COL_VK[bestC.col]; cur = bestC.col end
			ev[#ev + 1] = e
		end
		i = j + 1
	end
	return ev
end

-- game helpers ----------------------------------------------------------------
local lp = Players.LocalPlayer

local function findGui()
	local pg = lp:FindFirstChild("PlayerGui")
	if not pg then return end
	for _, g in ipairs(pg:GetChildren()) do
		if g.Name == "GUI" and g:FindFirstChild("Advanced") and g:FindFirstChild("Simple") then return g end
	end
end

local function ensureReady()
	local ch = lp.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if not hum then return false, "no character" end
	local tool = ch:FindFirstChild("Guitar")
	if not (tool and tool:IsA("Tool")) then
		if not CFG.AUTO_EQUIP then return false, "equip the Guitar first" end
		tool = lp.Backpack:FindFirstChild("Guitar")
		if not tool then return false, "no Guitar in backpack" end
		hum:EquipTool(tool)
	end
	local gui
	for _ = 1, 40 do
		gui = findGui()
		if gui then break end
		task.wait(0.1)
	end
	if not gui then return false, "guitar GUI did not appear" end
	if not gui.Advanced.Visible then
		if not CFG.AUTO_ADVANCED then return false, "switch the guitar to ADVANCED" end
		local btn = gui.Simple:FindFirstChild("TextButton")
		if btn and typeof(mousemoveabs) == "function" and typeof(mouse1click) == "function" then
			for _ = 1, 3 do
				if gui.Advanced.Visible then break end
				local inset = gui.IgnoreGuiInset and 0 or GuiService:GetGuiInset().Y
				mousemoveabs(btn.AbsolutePosition.X + btn.AbsoluteSize.X / 2, btn.AbsolutePosition.Y + btn.AbsoluteSize.Y / 2 + inset)
				task.wait(0.15)
				mouse1click()
				task.wait(0.5)
			end
		end
		if not gui.Advanced.Visible then return false, "click the ADVANCED button yourself" end
	end
	return true
end

-- player state ----------------------------------------------------------------
local S = {
	ev = {}, idx = 1, t = 0, state = "stopped", -- stopped | playing | paused
	conns = {}, m = nil, info = nil, file = nil, loop = false, loops = 0,
}
local UI = {} -- fluent elements (may stay empty if the library fails to load)
local Fluent

local function fmt(sec)
	sec = math.max(sec, 0)
	return ("%02d:%02d"):format(math.floor(sec / 60), math.floor(sec % 60))
end

local function toast(title, text)
	if Fluent then pcall(function() Fluent:Notify({ Title = title, Content = text, Duration = 4 }) end) end
	log(title, text)
end

local function setDesc(el, text)
	if not el then return end
	pcall(function() el:SetDesc(text) end)
end

local function listMidis()
	local out = {}
	local ok, files = pcall(listfiles, CFG.FOLDER)
	if ok then
		for _, p in ipairs(files) do
			local n = p:gsub("\\", "/"):match("([^/]+)$")
			if n and n:lower():match("%.midi?$") then out[#out + 1] = n end
		end
	end
	table.sort(out)
	return out
end

-- BPM <-> Speed helpers -------------------------------------------------------
local function bpmAt(sec)
	local segs = S.m and S.m.segs
	if not segs or #segs == 0 then
		return (S.info and S.info.bpmStart) or 120
	end
	sec = math.max(sec or 0, 0)
	local cur = segs[1]
	for i = 2, #segs do
		if segs[i].sec <= sec then
			cur = segs[i]
		else
			break
		end
	end
	return 60e6 / cur.us
end

local function baseBpm()
	return (S.info and S.info.bpmStart and S.info.bpmStart > 0) and S.info.bpmStart or 120
end

local function bpmToSpeed(targetBpm)
	return math.clamp(targetBpm / baseBpm(), 0.1, 4)
end

local function speedToBpm(speed, sec)
	return bpmAt(sec ~= nil and sec or math.max(S.t, 0)) * (speed or CFG.SPEED)
end

S.bpmAt = bpmAt
S.bpmToSpeed = bpmToSpeed
S.speedToBpm = speedToBpm

local syncingBpm = false
local function syncBpmInput()
	if not UI.bpm then return end
	syncingBpm = true
	pcall(function() UI.bpm:SetValue(("%.0f"):format(baseBpm() * CFG.SPEED)) end)
	syncingBpm = false
end

local function statusText()
	local total = S.info and S.info.duration or 0
	local icon = ({ stopped = "STOPPED", playing = "PLAYING", paused = "PAUSED" })[S.state]
	local bNow = bpmAt(math.max(S.t, 0))
	local autoMul = (CFG.AUTO_BPM and S.curAutoMul) or 1
	local effMul = CFG.SPEED * autoMul
	local effBpm = bNow * effMul
	local bpmStr
	if CFG.AUTO_BPM and autoMul < 0.995 then
		bpmStr = ("%.1f (auto %.2fx)"):format(effBpm, effMul)
	elseif math.abs(effMul - 1) > 0.005 then
		bpmStr = ("%.1f (base %.0f x %.2fx)"):format(effBpm, bNow, effMul)
	else
		bpmStr = ("%.1f (%.2fx)"):format(effBpm, effMul)
	end
	return ("%s | %s / %s | event %d/%d | loop %s (%d) | BPM %s | ~%d/s peak | keys %s"):format(
		icon, fmt(math.max(S.t, 0)), fmt(total), math.min(S.idx, #S.ev), #S.ev, S.loop and "ON" or "off", S.loops,
		bpmStr, (S.keptPeak or 0) * effMul, S.okPct and ("%.1f%%"):format(S.okPct) or "-")
end

local function thin(m)
	if S.file and S.file:lower():find("_guitar%.mid") then return m end -- already fitted by guitarfit.py
	local out, tr, mergeS, minGap = {}, CFG.TRANSPOSE, 0.006, (CFG.MAX_NPS > 0 and 1 / CFG.MAX_NPS or 0)
	local lastT = -1e9
	local notes = m.notes
	local i = 1
	while i <= #notes do
		local n0 = notes[i]
		if (CFG.DROP_LOW and n0.note + tr < NOTE_MIN) or (minGap > 0 and (n0.t - lastT) < minGap) then
			i += 1
		else
			local t0 = n0.t
			lastT = t0
			local group = { n0 }
			local j = i + 1
			while j <= #notes and (notes[j].t - t0) < mergeS do
				local nj = notes[j]
				if not (CFG.DROP_LOW and nj.note + tr < NOTE_MIN) then
					group[#group + 1] = nj
				end
				j += 1
			end
			table.sort(group, function(a, b) return a.note > b.note end)
			local seen, k, str0Used, usedPc = {}, 0, false, {}
			local function tryAdd(gn)
				local p = fold(gn.note)
				if seen[p] or k >= CFG.CHORD_MAX then return false end
				if p >= 80 and str0Used then return false end
				seen[p] = true; k += 1; usedPc[p % 12] = true
				if p >= 80 then str0Used = true end
				out[#out + 1] = { t = t0, note = gn.note, tick = gn.tick }
				return true
			end
			if #group > 0 then
				tryAdd(group[1])                  -- 1. melody (highest)
				if #group > 1 then tryAdd(group[#group]) end -- 2. bass (lowest)
				for _, gn in ipairs(group) do     -- 3. distinct harmony pitch classes
					if k >= CFG.CHORD_MAX then break end
					if not usedPc[fold(gn.note) % 12] then tryAdd(gn) end
				end
				for _, gn in ipairs(group) do     -- 4. fill remaining slots
					if k >= CFG.CHORD_MAX then break end
					tryAdd(gn)
				end
			end
			i = j
		end
	end
	return { notes = out, tempos = m.tempos, segs = m.segs, names = m.names, div = m.div }
end

local function peakOf(notes)
	local j, peak = 1, 0
	for i = 1, #notes do
		while notes[i].t - notes[j].t > 1 do j += 1 end
		peak = math.max(peak, i - j + 1)
	end
	return peak
end

-- Auto-BPM detector: scans the planned events' onset spacing and stamps each event
-- with `autoMul` (<= 1.0) so dense passages automatically slow down to fit the guitar
-- and easy passages (like Rush E's speeding-up intro) stay at full 1.00x BPM.
local function computeAutoBpm(ev)
	S.autoMinSpeed, S.autoMinBpm, S.autoSlowPct, S.curAutoMul = 1, baseBpm(), 0, 1
	if not ev or #ev < 2 then return end
	local targetGap = (CFG.TARGET_GAP_MS or 20) / 1000
	local floorMul = CFG.AUTO_MIN_SPEED or 0.35

	-- collect unique onset groups [startIdx, endIdx, time]
	local onsets = {}
	local i = 1
	while i <= #ev do
		local t0, j = ev[i].t, i
		while j < #ev and math.abs(ev[j + 1].t - t0) < 0.0005 do j += 1 end
		onsets[#onsets + 1] = { a = i, b = j, t = t0 }
		i = j + 1
	end
	if #onsets < 2 then
		for k = 1, #ev do ev[k].autoMul = 1 end
		return
	end

	-- raw multiplier per onset gap
	local raw = table.create(#onsets, 1)
	for k = 1, #onsets - 1 do
		local dt = math.max(onsets[k + 1].t - onsets[k].t, 1e-5)
		local need = dt / targetGap
		raw[k] = need < 1 and math.max(floorMul, need) or 1
	end
	raw[#onsets] = raw[#onsets - 1]

	-- smooth ±2 onsets (slowest wins) so speed transitions don't jitter note-to-note
	local minMul, slowed = 1, 0
	for k = 1, #onsets do
		local lo, hi = math.max(1, k - 2), math.min(#onsets, k + 2)
		local m = 1
		for q = lo, hi do
			if raw[q] < m then m = raw[q] end
		end
		if m < minMul then minMul = m end
		if m < 0.995 then slowed += 1 end
		for idx = onsets[k].a, onsets[k].b do
			ev[idx].autoMul = m
		end
	end

	local base = baseBpm()
	S.autoMinSpeed = math.floor(minMul * 100 + 0.5) / 100
	S.autoMinBpm = base * minMul
	S.autoSlowPct = slowed / #onsets * 100
	S.curAutoMul = ev[1].autoMul or 1
	log(("Auto BPM detected: %.1f..%.1f BPM (%.2fx..1.00x, %.1f%% of onsets slowed, target %dms gap)")
		:format(S.autoMinBpm, base, minMul, S.autoSlowPct, CFG.TARGET_GAP_MS))
end

local function infoText()
	local i = S.info
	if not i or i.count == 0 then return "no notes in this file" end
	local bpmInfo = math.abs((i.bpmMax or 0) - (i.bpmMin or 0)) > 0.5
		and ("BPM %.0f (range %.0f-%.0f, avg %.0f)"):format(i.bpmStart, i.bpmMin, i.bpmMax, i.bpmAvg)
		or ("BPM %.0f"):format(i.bpmStart)
	local autoInfo = (S.autoMinSpeed and S.autoMinSpeed < 0.995)
		and ("Auto BPM: %.0f-%.0f (%.0f%% slowed to fit %dms gap)"):format(S.autoMinBpm, i.bpmStart, S.autoSlowPct or 0, CFG.TARGET_GAP_MS)
		or ("Auto BPM: %.0f (fits 100%% at 1.00x)"):format(i.bpmStart)
	return ("%d notes | %s long | %s\n%s\nPeak %d notes/sec in file | playing %d notes (peak %d/s at 1x)\nRush E: %s")
		:format(i.count, fmt(i.duration), bpmInfo, autoInfo, i.peakNps, S.kept or 0, S.keptPeak or 0, i.rushE)
end

local function planNow()
	if S.m then
		local tm = thin(S.m)
		S.kept, S.keptPeak = #tm.notes, peakOf(tm.notes)
		S.ev = plan(tm)
		computeAutoBpm(S.ev)
		setDesc(UI.info, infoText())
	end
	S.idx, S.t = 1, 0
end

local function loadFile(name)
	S.state = "stopped"
	S.file = name
	local path = CFG.FOLDER .. "/" .. name
	if not isfile(path) then toast("DGP", "missing: workspace/" .. path) return false end
	local ok, m = pcall(parseMidi, readfile(path))
	if not ok then toast("DGP", "MIDI parse failed: " .. tostring(m)) return false end
	S.m = m
	S.info = analyse(m, name)
	report(S.info, name)
	planNow()
	syncBpmInput()
	toast("Loaded", name)
	return true
end

local function play()
	if S.state == "playing" then return end
	if #S.ev == 0 then toast("DGP", "pick a MIDI first") return end
	if S.state == "paused" then S.curColVK = nil; S.state = "playing"; toast("DGP", "resumed"); return end
	task.spawn(function()
		local ok, why = ensureReady()
		if not ok then toast("DGP", why) return end
		S.idx, S.t, S.state, S.curColVK = 1, -CFG.LEAD_IN, "playing", nil
		local V = S.verify
		V.sent, V.recv, V.winSent, V.winRecv, V.lag, V.clean, V.winAt = 0, 0, 0, 0, 0, 0, os.clock()
		S.target = CFG.SPEED
		toast("DGP", "playing (real key presses - keep Roblox focused)")
	end)
end

local function pause()
	if S.state == "playing" then S.state = "paused" toast("DGP", "paused") end
end

local function stop()
	if S.state ~= "stopped" then toast("DGP", "stopped") end
	S.state, S.idx, S.t, S.curColVK = "stopped", 1, 0, nil
end

local function toggle()
	if S.state == "playing" then pause() else play() end
end

-- key verification: does the game actually SEE the keys we send? ----------------
local KC = {}
for vk = 0x41, 0x5A do KC[Enum.KeyCode[string.char(vk)]] = true end
for _, k in ipairs({ "Minus", "Equals", "LeftBracket", "RightBracket", "Semicolon", "Quote", "Comma" }) do KC[Enum.KeyCode[k]] = true end
local V = { sent = 0, recv = 0, lag = 0, clean = 0, winSent = 0, winRecv = 0, winAt = 0 }
S.verify = V
S.target = CFG.SPEED

local function setSpeed(v, fromAuto)
	v = math.floor(math.clamp(v, 0.1, 4) * 100 + 0.5) / 100
	CFG.SPEED = v
	if not fromAuto then S.target = v end
	if UI.speed then pcall(function() UI.speed:SetValue(v) end) end
	syncBpmInput()
end

local function verifyStep(now)
	if now - V.winAt < 2 then return end
	local sent, recv, lag = V.sent - V.winSent, V.recv - V.winRecv, V.lag
	V.winAt, V.winSent, V.winRecv, V.lag = now, V.sent, V.recv, 0
	if sent < 20 then return end
	local loss = 1 - math.min(recv / sent, 1)
	S.okPct = (1 - loss) * 100
	if not CFG.AUTO_ADJUST then return end
	if loss > 0.05 or lag >= 3 then
		V.clean = 0
		setSpeed(math.max(CFG.SPEED * 0.9, S.target * 0.4), true)
		toast("Auto-speed", ("keys lost %.0f%% / overload x%d -> speed %.2fx"):format(loss * 100, lag, CFG.SPEED))
	else
		V.clean += 2
		if V.clean >= 10 and CFG.SPEED < S.target - 0.004 then
			V.clean = 0
			setSpeed(math.min(S.target, CFG.SPEED * 1.05), true)
		end
	end
end

-- main loop -------------------------------------------------------------------
local lastUi = 0
S.conns[#S.conns + 1] = RunService.RenderStepped:Connect(function(dt) -- render frame = what the game reads input on
	if S.state == "playing" and _isActive() then
		local ch = lp.Character
		if not (ch and ch:FindFirstChild("Guitar")) then
			stop() toast("DGP", "guitar unequipped")
		else
			local curEv = S.ev[S.idx]
			local autoMul = (CFG.AUTO_BPM and curEv and curEv.autoMul) or 1
			S.curAutoMul = autoMul
			S.t += math.min(dt, 0.1) * CFG.SPEED * autoMul
			local fired, used = 0, {}
			while S.idx <= #S.ev and S.ev[S.idx].t <= S.t and fired < CFG.MAX_PER_FRAME do
				local e = S.ev[S.idx]
				local needCol = (e.colVKRaw ~= S.curColVK) and e.colVKRaw or nil
				-- the game reads input once per frame: never press the same key twice in one frame
				if used[e.strVK] or (needCol and used[needCol]) then break end
				if needCol then _tapKey(needCol); used[needCol] = true; S.curColVK = needCol; V.sent += 1 end
				_tapKey(e.strVK); used[e.strVK] = true; V.sent += 1
				S.idx += 1; fired += 1
			end
			-- if we fall behind (dense passage), let the clock wait instead of dropping the backlog
			if S.idx <= #S.ev and S.ev[S.idx].t < S.t - 0.25 then S.t = S.ev[S.idx].t + 0.25 V.lag += 1 end
			if S.idx > #S.ev then
				if S.loop then
					S.idx, S.t, S.loops, S.curColVK = 1, -0.5, S.loops + 1, nil
				else
					stop() toast("DGP", "finished")
				end
			end
		end
	end
	local now = os.clock()
	if S.state == "playing" then verifyStep(now) end
	if now - lastUi > 0.25 then
		lastUi = now
		setDesc(UI.status, statusText())
	end
end)

S.conns[#S.conns + 1] = UIS.InputBegan:Connect(function(i, gpe)
	if S.state == "playing" and not gpe and KC[i.KeyCode] then V.recv += 1 end
	if i.KeyCode == CFG.START_KEY then toggle()
	elseif i.KeyCode == CFG.STOP_KEY then stop()
	elseif i.KeyCode == CFG.RELOAD_KEY and S.file then loadFile(S.file) end
end)

-- GUI (Fluent) ----------------------------------------------------------------
local function buildUi()
	local ok, lib = pcall(function()
		return loadstring(game:HttpGet("https://github.com/dawid-scripts/Fluent/releases/latest/download/main.lua"))()
	end)
	if not ok or not lib then log("Fluent failed to load: " .. tostring(lib)) return end
	Fluent = lib

	local Window = Fluent:CreateWindow({
		Title = "Desert Guitar Player", SubTitle = "MIDI -> Advanced Guitar",
		TabWidth = 140, Size = UDim2.fromOffset(520, 470),
		Acrylic = false, Theme = "Dark", MinimizeKey = Enum.KeyCode.RightControl,
	})
	local Tab = Window:AddTab({ Title = "Player", Icon = "music" })

	local files = listMidis()
	local dd = Tab:AddDropdown("File", {
		Title = "MIDI file",
		Description = "workspace/" .. CFG.FOLDER .. "/*.mid",
		Values = #files > 0 and files or { "(no .mid files found)" },
		Multi = false, Default = 1,
	})
	UI.dropdown = dd
	dd:OnChanged(function(v)
		if v and v:lower():match("%.midi?$") and v ~= S.file then loadFile(v) end
	end)

	Tab:AddButton({ Title = "Refresh file list", Description = "rescan the folder after dropping new MIDIs in",
		Callback = function()
			local f = listMidis()
			pcall(function() dd:SetValues(#f > 0 and f or { "(no .mid files found)" }) end)
			toast("DGP", #f .. " MIDI file(s)")
		end })

	UI.info = Tab:AddParagraph({ Title = "Song info", Content = "-" })
	UI.status = Tab:AddParagraph({ Title = "Status", Content = "STOPPED" })

	Tab:AddButton({ Title = "Play / Resume", Description = "F6 toggles play and pause", Callback = play })
	Tab:AddButton({ Title = "Pause", Callback = pause })
	Tab:AddButton({ Title = "Stop", Description = "F7 - resets to the start", Callback = stop })

	local lt = Tab:AddToggle("Loop", { Title = "Loop", Description = "restart automatically when the song ends", Default = false })
	lt:OnChanged(function() S.loop = lt.Value end)

	local sp = Tab:AddSlider("Speed", { Title = "Speed", Description = "playback speed multiplier (1 = the MIDI's own tempo)",
		Default = 1, Min = 0.1, Max = 4, Rounding = 2, Callback = function() end })
	sp:OnChanged(function(v)
		if math.abs(v - CFG.SPEED) > 0.006 then
			CFG.SPEED = v
			S.target = v
			syncBpmInput()
		end -- a real user change (auto changes already equal CFG.SPEED)
	end)
	UI.speed = sp

	local bi = Tab:AddInput("TargetBpm", {
		Title = "Target BPM -> Speed",
		Description = "type a BPM and press Enter to calculate Speed (target / base BPM)",
		Default = tostring(math.floor(baseBpm() * CFG.SPEED + 0.5)),
		Placeholder = "e.g. 180 or 270",
		Numeric = true,
		Finished = true,
		Callback = function(v)
			if syncingBpm then return end
			local target = tonumber(v)
			if not target or target <= 0 then return end
			local base = baseBpm()
			local spd = bpmToSpeed(target)
			setSpeed(spd)
			toast("BPM -> Speed", ("%.0f BPM / %.0f base = %.2fx"):format(target, base, CFG.SPEED))
		end,
	})
	UI.bpm = bi

	local ab = Tab:AddToggle("AutoBpm", {
		Title = "Auto BPM (detect .mid)",
		Description = "reads the .mid's note gaps and slows only dense parts so every note fits at 60 FPS",
		Default = CFG.AUTO_BPM,
	})
	ab:OnChanged(function() CFG.AUTO_BPM = ab.Value end)

	Tab:AddButton({
		Title = "Apply safe constant BPM",
		Description = "locks Speed to the detected slowest safe BPM for the whole song",
		Callback = function()
			local spd = S.autoMinSpeed or 1
			setSpeed(spd)
			toast("Auto BPM", ("%.0f BPM -> %.2fx"):format(baseBpm() * CFG.SPEED, CFG.SPEED))
		end,
	})

	local aa = Tab:AddToggle("AutoAdjust", { Title = "Auto-adjust speed (verify keys)",
		Description = "while playing, checks the game really received every key; slows down on loss/lag, creeps back up toward your speed when clean",
		Default = CFG.AUTO_ADJUST })
	aa:OnChanged(function() CFG.AUTO_ADJUST = aa.Value end)

	Tab:AddButton({ Title = "Reset speed to 1.00x", Description = "files made by guitarfit.py carry their own tempo changes - play them at 1.00x",
		Callback = function() setSpeed(1) end })

	local tr = Tab:AddSlider("Transpose", { Title = "Transpose", Description = "semitones (replans the song, stops playback)",
		Default = 0, Min = -24, Max = 24, Rounding = 0, Callback = function() end })
	tr:OnChanged(function(v)
		if v ~= CFG.TRANSPOSE then
			CFG.TRANSPOSE = v
			stop()
			planNow()
		end
	end)

	local function replan() stop() planNow() end
	local ms = Tab:AddSlider("MaxNps", { Title = "Thinning: max notes/sec", Description = "caps dense passages by keeping the highest notes (0 = play everything)",
		Default = CFG.MAX_NPS, Min = 0, Max = 80, Rounding = 0, Callback = function() end })
	ms:OnChanged(function(v) if v ~= CFG.MAX_NPS then CFG.MAX_NPS = v replan() end end)
	local cm = Tab:AddSlider("ChordMax", { Title = "Notes per slot", Description = "1 = melody only, 2-3 = add harmony",
		Default = CFG.CHORD_MAX, Min = 1, Max = 3, Rounding = 0, Callback = function() end })
	cm:OnChanged(function(v) if v ~= CFG.CHORD_MAX then CFG.CHORD_MAX = v replan() end end)
	local dl = Tab:AddToggle("DropLow", { Title = "Drop notes below the guitar's range", Description = "off = fold them up an octave (muddier)", Default = CFG.DROP_LOW })
	dl:OnChanged(function() if dl.Value ~= CFG.DROP_LOW then CFG.DROP_LOW = dl.Value replan() end end)

	Tab:AddParagraph({ Title = "Hotkeys", Content = "F6 play/pause  |  F7 stop  |  F8 reload file  |  RightCtrl hide window\nThe Roblox window must stay focused - it pauses itself when you alt-tab." })

	Window:SelectTab(1)
	if #files > 0 then
		local want = table.find(files, CFG.FILE) and CFG.FILE or files[1]
		pcall(function() dd:SetValue(want) end)
		loadFile(want) -- always: the dropdown may have fired before the info paragraph existed
	else
		setDesc(UI.info, "drop a .mid into workspace/" .. CFG.FOLDER .. " then press Refresh")
	end
end

local uiOk, uiErr = pcall(buildUi)
if not uiOk then log("UI error: " .. tostring(uiErr)) end

local cleaned = false
local function cleanup()
	if cleaned then return end
	cleaned = true
	S.state = "stopped"
	for _, c in ipairs(S.conns) do pcall(function() c:Disconnect() end) end
	if Fluent then pcall(function() Fluent:Destroy() end) end
	if killEvt and killEvt.Parent then pcall(function() killEvt:Destroy() end) end
end
S.conns[#S.conns + 1] = killEvt.Event:Connect(cleanup)
if STATE and STATE.onCleanup then STATE.onCleanup(cleanup) end

return S
