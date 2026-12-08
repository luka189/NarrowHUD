-- NarrowHUD, core: game data (types, roles), guarded engine reads, the game version check.
-- (tools/build.py puts src/narrowhud.lua and these modules together, each module in a function of its own; N holds
-- what they share: imported as locals below when set once, used as N.x when it changes later)

------------------------------------------------------------------------------------------------ game data
local ROLE = {}            -- role -> { letter, id, name }
for role, r in pairs(DATA.roles) do ROLE[role] = r end
local LETTER = {}          -- letter -> role
for role, r in pairs(ROLE) do LETTER[r.letter] = role end

local TYPES = {}           -- list of { id, name, has = { role = true }, pack = bool }
local function add_types(text, pack)
  for line in string.gmatch(text, '[^\n]+') do
    local id, name, letters = string.match(line, '^(%x+) (%S+) ?(%a*)$')
    if id then
      local has = {}
      for c in string.gmatch(letters, '.') do if LETTER[c] then has[LETTER[c]] = true end end
      -- fed: a weapon with no ammo of its own (it fires straight from its backpack)
      -- (and a reload stage: the types without one ride along with other equipment, seen 2026-10-24)
      local fed = not pack and not (has.rounds or has.slot0 or has.heat) and has.reload_stage == true
      local noammo = not pack and not (has.rounds or has.slot0 or has.heat) and not fed and has.held == true
      TYPES[#TYPES + 1] = { id = id, name = name, has = has, pack = pack, fed = fed, noammo = noammo }
    end
  end
end
-- the player and avatar first (one of each), then backpacks, then weapons
TYPES[1] = { id = DATA.player.id, name = DATA.player.name, has = {}, player = true }
TYPES[2] = { id = DATA.avatar.id, name = DATA.avatar.name, has = {}, avatar = true }
add_types(DATA.backpacks, true)
add_types(DATA.weapons, false)
-- In a hand: only types with an owner field. Every weapon learned in testing has one (59 types); a player's log as host
-- (1.0.1) had two without it (e45066e4, b747653b: objects a host owns, fired as the player fired) learned to the
-- rifles' pose and shown in place of the player's own weapon.
-- (1.5.39) never in a hand: the guard dogs' guns (the AX/AR-23, the Rover's laser, the Hot Dog, the K-9, the Dog
-- Breath and their mounts), weapons of yours that fire by themselves from your backpack; the ids as HUDdle 0.5.11
-- lists them (named through HD2Runtime), an idea taken from its guard-dog fix (docs/RESEARCH.md). The learning
-- rules below catch them too (they fire with their trigger never held, they aim by themselves); this is first.
local NOHAND = {}
for id in string.gmatch('1f3765c1 60cac78a 530e19df 5ada6b71 76120872 86709cb9 53dc48fe', '%x+') do NOHAND[id] = true end
local HANDHELD = {}
for _, t in ipairs(TYPES) do if t.has.owner and not NOHAND[t.id] then HANDHELD[t.id] = true end end
log('NarrowHUD %s: %d types (game build %s)', M.version, #TYPES, tostring(DATA.build))

local AVATAR_RESOURCE = '4d1c334d294dfa97'   -- the third-person Helldiver unit
local GRIP_VARIABLE = 'weapon_selected'      -- the avatar's hand pose (0: nothing in hand)
local NO_OBJECT = 32767
local THROWABLE = { [40] = true, [41] = true }   -- (42 is the C4 detonator's, and the underhand throw's: 12_throw)

------------------------------------------------------------------------------------------------ engine reads
-- (1.5.34) "Testing: reads" (F9, with the research log): which of the mod's engine reads are made, for the disconnect
-- bisection on a machine that drops with R1 (reads everything, draws nothing): 2 no host objects (04_objects's scan),
-- 3 no field reads, 4 no object reads at all (the scan neither), 5 no Unit calls (the hand pose), 6 no floor /
-- underbarrel reads (field(), below: the 1.5.13 reads). N.read_level.
local OFF = 'off (Testing: reads)'
local function call(kind, name, ...)
  local lv = N.read_level
  if lv and lv > 1 then
    if (lv == 3 or lv == 4) and (name == 'GameSession.game_object_field' or name == 'GameSession.game_object_field_batched') then return nil, OFF end
    if lv == 4 and (name == 'GameSession.game_object_exists' or name == 'GameSession.game_object_is_type' or name == 'GameSession.objects_owned_by') then return nil, OFF end
    if lv == 5 and string.sub(name, 1, 5) == 'Unit.' then return nil, OFF end
  end
  return chef.call_kind(name, kind, ...)
end
-- a field or type id as lower-case hex without leading zeros (Network.object_info's ids come without them)
local function norm_id(id)
  if type(id) == 'number' then id = string.format('%x', id) end
  if type(id) ~= 'string' then id = id ~= nil and tostring(id) or nil end
  return id and (string.gsub(string.lower(id), '^0+', '')) or nil
end
local function live_fields(name)
  local ok, info = pcall(call, 'objinfo', 'Network.object_info', name)
  if not ok or type(info) ~= 'table' or type(info.fields) ~= 'table' then return nil end
  local set = {}
  for _, f in ipairs(info.fields) do
    local id = type(f) == 'table' and norm_id(f.id)
    if id then set[id] = true end
  end
  return set
end
-- Chef 1.1 refuses the calls NarrowHUD reads your weapons with: said on screen for the first 25 s of a mission
local blocked = { n = 0, said = false, since = nil }
-- An object can go between two reads (an expendable weapon is dropped and destroyed the moment it's used, and its id
-- can come back as another type); reading a gone object's field can end the game. So before an object's fields are
-- read, once a frame: it still exists and is still that type. A gone one is forgotten until the next scan.
N.frame, N.checked = 0, {}
N.forget = nil                                   -- set below (the objects list)
-- (3.0.13, Rosensterner's notes on his own crashes: "do not call Unit.* on freshly spawned stratagem units; wait
-- about 3 s") A unit's first 3 s: no engine call on a unit — a Helldiver's, a weapon's model, a vehicle, anything
-- the walk lists — until its handle has been known here for FRESH seconds. A handle is first known the moment a
-- list hands it over (Chef's watch, World.units), so a unit is at least that old when it is first asked anything.
-- Kept by unit, and started over at a new world (a new world's unit can come up under an old one's handle).
-- Not the things you throw (12_throw: the grenade, the stratagem ball and the C4 in your hand are read the frame
-- they appear — that read is the throw line — and have been since 1.5), nor the decal units this mod spawns itself.
-- (3.0.14) The world's id, asked of the game once a frame: 14 places asked it, several every frame. A precaution
-- from HUDdle 0.8.0 (a player's game hung inside this very call, asked dozens of times a frame there), and a saving.
N.wid, N.wid_frame = nil, -1
function N.world_id()
  if N.wid_frame ~= N.frame then
    N.wid_frame = N.frame
    N.wid = chef.world_id and chef.world_id() or nil
  end
  return N.wid
end
local FRESH = 3
N.unit_seen = setmetatable({}, { __mode = 'k' })
function N.unit_ready(u)
  if u == nil then return false end
  local now = chef.time()
  local t = N.unit_seen[u]
  if t == nil then N.unit_seen[u] = now return FRESH <= 0 end
  return now - t >= FRESH
end
function N.units_forget() N.unit_seen = setmetatable({}, { __mode = 'k' }) end
function N.fresh_s() return FRESH end
function M.debug_fresh(s) FRESH = s end           -- (tests: most run with no wait; the rule's own tests with 3 s)
local function alive(s, goid, t)
  local c = N.checked[goid]
  if c and c.frame == N.frame and c.t == t then return c.ok end
  local ok = call('exists', 'GameSession.game_object_exists', s, goid) == true
  if ok and t then ok = call(t.id, 'GameSession.game_object_is_type', s, goid, t.name) == true end
  if c then c.frame, c.t, c.ok = N.frame, t, ok else N.checked[goid] = { frame = N.frame, t = t, ok = ok } end   -- (3.0.12: the entry kept, not a new table a read)
  if not ok and N.forget then N.forget(goid) end
  return ok
end
local function field(s, goid, t, role)
  if not (t and t.has[role]) then return nil end
  -- (Testing: reads 6: the two object-reference fields 1.5.18 began reading every tenth of a second, floor and
  -- underbarrel, left unread: the one read-side difference between 1.5.13 and 1.5.26)
  if N.read_level == 6 and (role == 'floor' or role == 'underbarrel') then return nil end
  if not alive(s, goid, t) then return nil end
  return call(t.id .. '.' .. role, 'GameSession.game_object_field', s, goid, ROLE[role].name)
end

------------------------------------------------------------------------------------------------ the game's version
-- NarrowHUD's data (types and fields, by hash) is taken from one game build's network config. A patch can rename or
-- move fields, and reading a field a type doesn't declare can end the game, so on a game version NarrowHUD wasn't
-- made for it stays off (with a message) unless the player turns on "Run on a game version it wasn't made for".
-- Application.build_identifier per Steam build (the engine's own string):
local BUILDS = {
  ['stingray:46659 e176252a3ac4eb5436b25e7cef665a8c71afa243'] = '26088801',   -- 2026-10-22 (7.2.1)
  ['stingray:46805 437a3d445f9df7662b60086ac8ae3c65b5c95da6'] = '26251122',   -- 2026-10-29 (7.2.2: one new type, no field moved)
  -- 2026-12-08: 71 new types (24 of them weapons), 5 gone, no field NarrowHUD reads moved; the Helldiver's flags did (12_vitals)
  ['stingray:47447 91554db30f4e24af73aa9b286d220c27960fd8f9'] = '26926980',
}
local game_build = { id = nil, known = nil }
do
  local id = chef.call and chef.call('Application.build_identifier')
  game_build.id = type(id) == 'string' and id or nil
  if game_build.id == nil then
    game_build.known = nil
    log('game version: unknown (no build identifier): running')
  elseif BUILDS[game_build.id] == DATA.build then
    game_build.known = true
    log('game version: %s (Steam build %s, as NarrowHUD\'s data)', game_build.id, DATA.build)
  else
    game_build.known = false
    log('game version: %s, not the one NarrowHUD\'s data is from (Steam build %s): off unless "Run on a game version it wasn\'t made for" is on', game_build.id, DATA.build)
  end
end


-- the three numbers of an engine vector (Vector3.to_elements; from its text when that call isn't given)
function N.xyz(v)
  if v == nil then return nil end
  local x, y, z = call('xyz', 'Vector3.to_elements', v)
  if type(x) == 'number' and type(y) == 'number' and type(z) == 'number' then return x, y, z end
  local a, b, c = string.match(tostring(v), '%(%s*([-%d%.e]+)%s*,%s*([-%d%.e]+)%s*,%s*([-%d%.e]+)')
  return tonumber(a), tonumber(b), tonumber(c)
end
N.ROLE, N.TYPES, N.HANDHELD, N.AVATAR_RESOURCE, N.GRIP_VARIABLE, N.NO_OBJECT = ROLE, TYPES, HANDHELD, AVATAR_RESOURCE, GRIP_VARIABLE, NO_OBJECT
N.NOHAND = NOHAND
-- Chef 1.4.0 or newer (its players event is the mark): chef.bitmap no longer strobes beside other mods' bitmaps and
-- chef.line's lines go by themselves, so the two workarounds for 1.3 (the uv call for textures, a line of nothing
-- after the last drop line) aren't needed; and the players event is there for the disconnect logs
N.CHEF14 = chef.has ~= nil and chef.has('players_event') == true
-- (1.5.36) the two object-reference reads 1.5.18 began making every tenth of a second (floor, underbarrel: the one
-- read-side difference between 1.5.13 and 1.5.26, docs/DEVLOG.md) can be built out: tools/build.py --no-ref-reads
-- sets M.ref_reads = false, and then floor is never read and underbarrel only while the fire mode selects it, as
-- 1.5.13 read them. An interim public build while the disconnect reports are open; nothing else changes.
N.REF_READS = M.ref_reads ~= false
if not N.REF_READS then log('reads: floor never, underbarrel only while selected (as 1.5.13; this build, for the disconnect reports)') end
N.THROWABLE, N.call, N.norm_id, N.live_fields, N.blocked, N.alive = THROWABLE, call, norm_id, live_fields, blocked, alive
N.field, N.game_build = field, game_build
