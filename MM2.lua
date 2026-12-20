--!nocheck
--[[
    MM2 Auto Token Collector - v0.1 (Millbase test build)
    Target executor: Potassium (also works on anything with standard Luau + Roblox APIs)

    What it does:
      - Scans the current map for coin/token pickups by name + class heuristics
      - Uses PathfindingService to walk the local character to the nearest coin
      - Handles blocked paths, timeouts, and coin removal (ChildRemoved)
      - Optional proximity avoidance for the Murderer role
      - RightShift to toggle on/off
      - Minimal ScreenGui HUD showing state + coins remaining
      - _G.AutoWalk exposed for live poking from MCP execs

    Tuning knobs live in CONFIG at the top. Debug prints gated behind CONFIG.DEBUG.

    Notes for ENI (dev):
      - Coin/map names are placeholders based on common MM2 layouts. First run should
        call AutoWalk.probe() from the console to confirm the real names in Millbase,
        then update CONFIG.COIN_NAMES / CONFIG.MAP_PATHS.
      - Movement uses Humanoid:MoveTo + MoveToFinished. Do NOT per-frame set CFrame
        or Velocity - pathing speeds here stay in MM2's validation envelope.
]]

------------------------------------------------------------------------
-- Kill any previous instance of this script before we set up a new one.
-- Runs FIRST so leftover connections, drawings, and the Rayfield window
-- from a previous paste are fully torn down before we start fresh.
------------------------------------------------------------------------
if _G.MM2AutoToken_Cleanup then
    pcall(_G.MM2AutoToken_Cleanup)
    _G.MM2AutoToken_Cleanup = nil
end

------------------------------------------------------------------------
-- Services
------------------------------------------------------------------------
local Players           = game:GetService("Players")
local RunService        = game:GetService("RunService")
local UserInputService  = game:GetService("UserInputService")
local PathfindingService = game:GetService("PathfindingService")
local Workspace         = game:GetService("Workspace")
local MarketplaceService = game:GetService("MarketplaceService")

local LocalPlayer = Players.LocalPlayer

------------------------------------------------------------------------
-- Config
------------------------------------------------------------------------
local CONFIG = {
    DEBUG = true,

    -- Hotkey to toggle the collector
    TOGGLE_KEY = Enum.KeyCode.RightShift,

    -- Confirmed via live recon on place_id 142823291 (MM2):
    --   Lobby coins:  Workspace.Station.CoinContainer.Coin_Server (BasePart w/ TouchInterest)
    --   Round coins:  not present until a round starts - map folder name TBD
    -- The scanner checks all configured roots in order, first non-empty wins,
    -- and will fall back to a workspace-wide search if none match.
    MAP_PATHS = {
        {"Station", "CoinContainer"},  -- lobby (always present)
        {"Map"},                        -- round map (likely)
        {"CurrentMap"},
        {"Maps", "Current"},
    },

    -- Confirmed names across multiple MM2 game modes:
    --   "coin_server" - regular round coin pickups (Part with TouchInterest).
    --     CONFIRMED: Workshop round shows 97 matches, 100% real pickups.
    --   "snowflake"   - Christmas 2026 event. CONFLICTS with decorations
    --     that share the exact name. Disable for lobby-noise-free behavior.
    --   "coin"/"token"/"pickup" - generic fallbacks for new game modes.
    COIN_NAMES   = { "coin_server", "snowflake", "coin", "token", "pickup" },
    COIN_CLASSES = { "Part", "MeshPart", "UnionOperation", "Model" },

    -- Round-only mode: when ON, drops event/lobby pickup names from the
    -- scanner so the bot ignores lobby entirely and only hunts round coins.
    -- Default ON because rounds are where coin collection actually happens.
    ROUND_ONLY = true,
    ROUND_ONLY_DROP_NAMES = { "snowflake" },  -- names stripped when ROUND_ONLY is on

    -- STRICT MODE (default on): the matched instance's PARENT must have one of
    -- these names.
    STRICT_PARENT = true,
    COIN_PICKUP_PARENTS = {
        "Lobby", "Map", "Maps", "CoinContainer", "Pickups", "Coins",
    },

    -- Per-name class whitelists. If a name is in here, the matched instance
    -- MUST be one of the listed classes.
    COIN_NAME_CLASS_RULES = {
        snowflake   = { "Model" },
        coin_server = { "Part", "MeshPart" },
    },

    -- Per-name minimum BasePart children count (direct children only).
    -- Real pickups are structured models; decorations are single-part.
    COIN_NAME_MIN_PARTS = {
        snowflake = 2,
    },

    -- Per-name REQUIRED child names. The matched instance must contain a
    -- direct child with one of these names. Recon-verified:
    --   pickup Snowflake Model = children [Top, Snowflake]
    --   decoration Snowflake Model = children [Top]  (no "Snowflake" child)
    -- Requiring a "Snowflake" child kills every decoration variant.
    COIN_NAME_REQUIRED_CHILDREN = {
        snowflake = { "Snowflake" },
    },

    -- Lobby safe mode - DISABLED BY DEFAULT because MM2 keeps the Lobby
    -- container in workspace during rounds too, making auto-detect unreliable.
    -- The coin filter is now strict enough to reject decorations directly,
    -- so this is just a user-toggleable override.
    LOBBY_SAFE_MODE = false,
    ROUND_MAP_NAMES = {
        "CurrentMap", "GameMap", "ActiveMap",
    },

    -- If ANY ancestor (up to workspace) has one of these names, the instance
    -- is treated as decoration and skipped. Case-insensitive substring match.
    -- Keep these SPECIFIC - generic words ("shop", "stand") match real map
    -- container names (e.g. "ToyShop") and kill legit pickups.
    COIN_ANCESTOR_EXCLUDE = {
        "decoration", "decorations", "ornament",
    },

    -- Exact-name exclude safety net.
    COIN_NAME_EXCLUDE = {
        "snowflakes",
        "snow_detail_straight",
    },

    -- Fallback full-rescan interval. Event hooks handle coin add/remove in
    -- real time; this is just insurance against missed events / container swaps
    -- (e.g. a round starts and a whole new Map folder appears).
    AUTO_RESCAN_INTERVAL = 10.0,

    -- Hide ESP box when a coin has drifted this many studs from where it was
    -- first seen - MM2 animates a collected coin upward before despawning it,
    -- and we don't want the box floating with it.
    COLLECTED_DRIFT_THRESHOLD = 3.0,

    -- When true, the scanner scans ALL workspace descendants (not just a single
    -- "map root"). Catches coins wherever they live: lobby, round map, event folders.
    GLOBAL_COIN_SCAN = true,

    -- Pathfinding agent - tuned for MM2's elevated geometry.
    AGENT = {
        AgentRadius      = 2,       -- smaller = tighter squeezes through gaps
        AgentHeight      = 5,
        AgentCanJump     = true,
        AgentJumpHeight  = 12,      -- was 7 - MM2 has plenty of 8+ stud ledges
        AgentMaxSlope    = 60,      -- was 45 - climb steeper ramps
        WaypointSpacing  = 3,
        Costs = {
            Plastic = 1,
            Grass   = 1,
            Wood    = 1,
            Water   = 10,
        },
    },

    -- Timing
    WAYPOINT_TIMEOUT = 1.5,
    COIN_TIMEOUT     = 8.0,
    BLACKLIST_TIME   = 15.0,
    IDLE_RESCAN      = 0.4,  -- was 1.5 - snappier recovery when no coins

    -- Collect-on-pass: if we're this close to the target we're touching it
    -- (MM2 coin hitboxes are ~3-4 studs). Below this = physical overlap.
    -- Too big = bot stops short of coin; too small = waits unnecessarily.
    COLLECTION_RADIUS = 2.5,

    -- After "reaching" a coin (touched or close enough), blacklist it for
    -- this long so we don't re-target it while the game processes the pickup.
    -- Prevents the "infinite near-coin loop" bug.
    JUST_COLLECTED_COOLDOWN = 1.2,

    -- Short blacklist when a walk fails for the first time (might just be a
    -- temporarily blocked path - try again soon).
    FIRST_FAIL_COOLDOWN = 4.0,

    -- Hard blacklist when a coin has failed multiple times in a row - it's
    -- likely unreachable (stuck in a box, behind geometry) and will despawn
    -- on its own soon.
    REPEAT_FAIL_COOLDOWN = 45.0,

    -- How many consecutive failures before we consider a coin "unreachable"
    -- and apply the long blacklist.
    MAX_FAIL_COUNT = 2,

    -- Minimum gap between finishing one coin and starting the next.
    INTER_COIN_WAIT = 0.0,

    -- Stuck detection: if the character hasn't moved more than this many studs
    -- in STUCK_WINDOW seconds while pathing, abandon the path and try a new one.
    STUCK_DISTANCE = 1.5,
    STUCK_WINDOW   = 1.2,

    -- Per-round collection cap. Auto-set at startup based on Elite gamepass
    -- ownership: 50 with Elite, 40 without. See ELITE_GAMEPASS_IDS below.
    MAX_OWN_COLLECTS         = 40,   -- default, overridden on startup
    CAP_WITH_ELITE           = 50,
    CAP_WITHOUT_ELITE        = 40,
    ROUND_END_EMPTY_SECONDS  = 4.0,

    -- MM2 Elite gamepass. Owners get a 50-coin bag; non-owners get 40.
    -- Verified ID per LO: 429957.
    ELITE_GAMEPASS_IDS = { 429957 },

    -- Max distance from character to even CONSIDER a coin for walking to.
    -- Protects against: dying (char goes to weird position → all coins look
    -- impossibly far), and coins across the map we have no business chasing.
    -- Separate from ESP max distance (which only affects the visual overlay).
    TRACKING_MAX_DISTANCE    = 300,

    -- Auto-respawn the character when we hit MAX_OWN_COLLECTS (so we reset
    -- for the next life/round immediately). OFF by default - user opt-in.
    AUTO_RESPAWN_AT_CAP = false,

    -- LIVE per-round pickup counter paths (VERIFIED via watcher - these are
    -- the labels that tick +1 the moment you touch a pickup). One per currency
    -- type (regular coins, snow tokens for Christmas, Easter eggs, candy for
    -- Halloween, BeachBall for Summer). Only the active one goes above zero
    -- during a round, but we sum them all in case multiple are active.
    BAG_LABEL_PATHS = {
        { "MainGUI", "Game", "CoinBags", "Container", "Coin",      "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "SnowToken", "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "Egg",       "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "Candy",     "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "BeachBall", "CurrencyFrame", "Icon", "Coins" },
    },

    -- Cluster targeting: when picking a coin, prefer ones with OTHER coins
    -- nearby - more value per path. Score = effectiveDist / (1 + count*weight)
    -- where count = coins within CLUSTER_RADIUS of the candidate.
    CLUSTER_RADIUS      = 25,
    CLUSTER_WEIGHT      = 0.12,

    -- Tunnel-friendly LOS: if the coin is this close directly, trust direct
    -- distance (don't penalize for LOS block - in tunnels nothing has LOS).
    LOS_SKIP_DISTANCE   = 15,

    -- Path visualization (thin cyan line through the waypoints the bot is following)
    PATH_VIZ = {
        enabled   = true,
        color     = Color3.fromRGB(0, 220, 255),
        thickness = 2,
        transparency = 0.85,
    },

}

------------------------------------------------------------------------
-- Forward-declarations (so nested functions can reference them)
------------------------------------------------------------------------
local AutoWalk        -- populated near end of file
local hookCoinRemoval -- defined below
local State           -- actual table assigned where State was declared
local EspState        -- same deal, assigned later

------------------------------------------------------------------------
-- Logging
------------------------------------------------------------------------
local function log(...)
    if CONFIG.DEBUG then
        print("[AutoWalk]", ...)
    end
end

local function warnf(...)
    warn("[AutoWalk]", ...)
end

------------------------------------------------------------------------
-- Character helpers
------------------------------------------------------------------------
local function getCharacter()
    local char = LocalPlayer.Character
    if not char then return nil end
    local hum = char:FindFirstChildOfClass("Humanoid")
    local hrp = char:FindFirstChild("HumanoidRootPart")
    if not (hum and hrp) then return nil end
    return char, hum, hrp
end

local function characterAlive()
    local char, hum = getCharacter()
    return char and hum and hum.Health > 0
end

------------------------------------------------------------------------
-- Map discovery
------------------------------------------------------------------------
local function resolvePath(root, parts)
    local node = root
    for _, p in ipairs(parts) do
        node = node:FindFirstChild(p)
        if not node then return nil end
    end
    return node
end

-- Detect whether we're currently in the lobby (vs an active round map).
-- Heuristic: we're in lobby if a workspace child named "Lobby" exists AND
-- none of the known round-map names are present. False positives are better
-- than false negatives here - missing a round means no collection.
local function isInLobby()
    local hasLobby = Workspace:FindFirstChild("Lobby") ~= nil
    if not hasLobby then return false end
    for _, n in ipairs(CONFIG.ROUND_MAP_NAMES or {}) do
        if Workspace:FindFirstChild(n) then return false end
    end
    -- Also treat any workspace Model/Folder whose name contains "map" as a
    -- round indicator (except "Lobby" itself).
    for _, child in ipairs(Workspace:GetChildren()) do
        if (child:IsA("Folder") or child:IsA("Model"))
           and child.Name ~= "Lobby"
           and string.find(string.lower(child.Name), "map", 1, true) then
            return false
        end
    end
    return true
end

local function findMapRoot()
    for _, path in ipairs(CONFIG.MAP_PATHS) do
        local node = resolvePath(Workspace, path)
        if node and #node:GetChildren() > 0 then
            return node
        end
    end
    -- Fallback: look for any Folder/Model under workspace that looks map-ish
    for _, child in ipairs(Workspace:GetChildren()) do
        if (child:IsA("Folder") or child:IsA("Model"))
           and string.find(string.lower(child.Name), "map") then
            return child
        end
    end
    return nil
end

------------------------------------------------------------------------
-- Coin discovery
------------------------------------------------------------------------
local function isPickupParent(parent)
    if not parent then return false end
    local pname = parent.Name
    for _, needle in ipairs(CONFIG.COIN_PICKUP_PARENTS) do
        if pname == needle then return true end
    end
    return false
end

-- Walk up ancestors looking for red-flag folder names. True = exclude.
local function hasDecorationAncestor(inst)
    local patterns = CONFIG.COIN_ANCESTOR_EXCLUDE or {}
    if #patterns == 0 then return false end
    local p = inst.Parent
    local depth = 0
    while p and p ~= Workspace and depth < 10 do
        local lname = string.lower(p.Name)
        for _, needle in ipairs(patterns) do
            if string.find(lname, needle, 1, true) then
                return true
            end
        end
        p = p.Parent
        depth = depth + 1
    end
    return false
end

local function looksLikeCoin(inst)
    local lname = string.lower(inst.Name)

    -- 1. Exact name exclude
    for _, bad in ipairs(CONFIG.COIN_NAME_EXCLUDE or {}) do
        if lname == bad then return false end
    end

    -- 2. Name must match one of the configured coin names.
    --    ROUND_ONLY: skip any name in ROUND_ONLY_DROP_NAMES (lobby events).
    local matchedName = nil
    for _, needle in ipairs(CONFIG.COIN_NAMES) do
        local dropped = false
        if CONFIG.ROUND_ONLY then
            for _, d in ipairs(CONFIG.ROUND_ONLY_DROP_NAMES or {}) do
                if d == needle then dropped = true; break end
            end
        end
        if not dropped and string.find(lname, needle, 1, true) then
            matchedName = needle
            break
        end
    end
    if not matchedName then return false end

    -- 3. Per-name class rule: some names require a specific class to count
    --    as a real pickup (e.g. snowflake pickups are Models, never MeshParts)
    local classRule = CONFIG.COIN_NAME_CLASS_RULES
                      and CONFIG.COIN_NAME_CLASS_RULES[matchedName]
    if classRule then
        local ok = false
        for _, cls in ipairs(classRule) do
            if inst:IsA(cls) then ok = true; break end
        end
        if not ok then return false end
    end

    -- 4. Per-name min BasePart children
    local minParts = CONFIG.COIN_NAME_MIN_PARTS
                     and CONFIG.COIN_NAME_MIN_PARTS[matchedName]
    if minParts and inst:IsA("Model") then
        local count = 0
        for _, c in ipairs(inst:GetChildren()) do
            if c:IsA("BasePart") then
                count = count + 1
                if count >= minParts then break end
            end
        end
        if count < minParts then return false end
    end

    -- 4b. Per-name required child names: the matched model must have a direct
    --     child with one of these names (kills decorations with identical outer
    --     name but different internal structure).
    local reqChildren = CONFIG.COIN_NAME_REQUIRED_CHILDREN
                        and CONFIG.COIN_NAME_REQUIRED_CHILDREN[matchedName]
    if reqChildren and inst:IsA("Model") then
        local found = false
        for _, wanted in ipairs(reqChildren) do
            if inst:FindFirstChild(wanted) then found = true; break end
        end
        if not found then return false end
    end

    -- 5. Strict parent: the immediate parent must be a known pickup container
    if CONFIG.STRICT_PARENT and not isPickupParent(inst.Parent) then
        return false
    end

    -- 6. Ancestor exclude: skip anything inside Decoration / Display / Shop etc.
    if hasDecorationAncestor(inst) then return false end

    return true
end

-- A matched instance may be a parent Model whose child is also matched (e.g.
-- Snowflake Model containing a Snowflake MeshPart). We only want ONE entry per
-- physical pickup. Prefer the one with a position (Model needs PrimaryPart or
-- a BasePart child; a bare MeshPart always has one).
local function pickPrimary(inst)
    if inst:IsA("BasePart") then return inst end
    if inst:IsA("Model") then
        return inst.PrimaryPart or inst:FindFirstChildWhichIsA("BasePart")
    end
    return nil
end

local function isCoinClass(inst)
    for _, cls in ipairs(CONFIG.COIN_CLASSES) do
        if inst:IsA(cls) then return true end
    end
    return false
end

local function coinPosition(inst)
    if inst:IsA("BasePart") then
        return inst.Position
    elseif inst:IsA("Model") then
        local primary = inst.PrimaryPart or inst:FindFirstChildWhichIsA("BasePart")
        if primary then return primary.Position end
    end
    return nil
end

-- Track which containers we've seen coins live under, so we can hook ChildAdded
-- on them for instant new-coin detection (instead of polling).
local KnownContainers = setmetatable({}, { __mode = "k" }) -- weak keys

local function scanCoinsIn(root, acc, seen, seenPrimary)
    if not root then return end
    for _, inst in ipairs(root:GetDescendants()) do
        if not seen[inst] and isCoinClass(inst) and looksLikeCoin(inst) then
            local primary = pickPrimary(inst)
            if primary and not seenPrimary[primary] then
                seen[inst] = true
                seenPrimary[primary] = true
                table.insert(acc, {
                    instance = inst,
                    position = primary.Position,
                    origin   = primary.Position,  -- remember spawn pos for drift-detect
                })
                if inst.Parent then KnownContainers[inst.Parent] = true end
            end
        end
    end
end

local function scanCoins(mapRoot)
    local coins, seen, seenPrimary = {}, {}, {}
    scanCoinsIn(mapRoot, coins, seen, seenPrimary)
    if CONFIG.GLOBAL_COIN_SCAN then
        -- Full workspace sweep - catches coins anywhere (lobby, round map,
        -- event folders) regardless of whether MAP_PATHS matched.
        for _, child in ipairs(Workspace:GetChildren()) do
            if child ~= mapRoot and (child:IsA("Folder") or child:IsA("Model")) then
                scanCoinsIn(child, coins, seen, seenPrimary)
            end
        end
    end
    return coins
end

-- Try to register a potential coin instance. Cheap filter first (name + class)
-- to avoid doing work for every single thing added to workspace.
local function tryRegisterCoin(inst)
    if not (inst and inst.Parent) then return end
    if not isCoinClass(inst) then return end
    if not looksLikeCoin(inst) then return end
    local primary = pickPrimary(inst)
    if not primary then return end
    for _, c in ipairs(State.coins) do
        if c.instance == inst then return end
    end
    table.insert(State.coins, {
        instance = inst,
        position = primary.Position,
        origin   = primary.Position,
    })
    if inst.Parent then KnownContainers[inst.Parent] = true end
end

-- Single workspace-wide DescendantAdded hook - catches coins spawning in ANY
-- container, including ones we haven't seen yet. The looksLikeCoin filter is
-- cheap (string compare + parent name check) so this is OK to run per-add.
local function hookContainerAdds()
    if State.connections.workspaceAdded then return end
    State.connections.workspaceAdded = Workspace.DescendantAdded:Connect(function(inst)
        -- Defer one tick so Model children/PrimaryPart get parented first
        task.defer(tryRegisterCoin, inst)
    end)
end

------------------------------------------------------------------------
-- Pathfinding
------------------------------------------------------------------------
local function computePath(fromPos, toPos)
    local path = PathfindingService:CreatePath(CONFIG.AGENT)
    local ok, err = pcall(function()
        path:ComputeAsync(fromPos, toPos)
    end)
    if not ok then
        warnf("ComputeAsync failed:", err)
        return nil
    end
    if path.Status ~= Enum.PathStatus.Success then
        return nil
    end
    return path
end

------------------------------------------------------------------------
-- State
------------------------------------------------------------------------
State = {
    failureCount     = {},   -- [coinInstance] = consecutive-failures count
    recentCollects   = {},   -- array of { pos = Vector3, expires = tick } - kills respawn-chasing
    pendingOwn       = {},   -- [coinInstance] = expiry - coin we JUST touched, if removed in this window it counts as OUR collect
    ownCollects      = 0,    -- how many WE have personally collected this round
    emptyCoinsSince  = nil,  -- tick when coin list first became empty (for round-end detect)
    running          = false,
    mapRoot          = nil,
    coins            = {},        -- array of { instance, position }
    blacklist        = {},        -- [instance] = unblacklist tick
    currentTarget    = nil,
    coinsCollected   = 0,
    lastStatus       = "idle",
    connections      = {},
    hasElite         = false,  -- set by detectElite() at startup
}

-- Detect MM2 Elite gamepass. Tries every candidate ID in CONFIG.ELITE_GAMEPASS_IDS.
-- Sets State.hasElite + CONFIG.MAX_OWN_COLLECTS accordingly. Non-blocking (spawns).
local function detectElite()
    task.spawn(function()
        local owns = false
        for _, id in ipairs(CONFIG.ELITE_GAMEPASS_IDS or {}) do
            local ok, result = pcall(function()
                return MarketplaceService:UserOwnsGamePassAsync(LocalPlayer.UserId, id)
            end)
            if ok and result then
                owns = true
                log(("Elite detected via gamepass id %d"):format(id))
                break
            end
        end
        State.hasElite = owns
        CONFIG.MAX_OWN_COLLECTS = owns and (CONFIG.CAP_WITH_ELITE or 50)
                                        or (CONFIG.CAP_WITHOUT_ELITE or 40)
        log(("Elite=%s, cap set to %d"):format(tostring(owns), CONFIG.MAX_OWN_COLLECTS))
    end)
end
detectElite()

local function setStatus(s)
    State.lastStatus = s
    log("status:", s)
end

local function pruneBlacklist()
    local now = tick()
    for inst, t in pairs(State.blacklist) do
        if now >= t then
            State.blacklist[inst] = nil
        end
    end
end

local function isBlacklisted(inst)
    local t = State.blacklist[inst]
    return t and tick() < t
end

local function blacklistCoin(inst, dur)
    State.blacklist[inst] = tick() + (dur or CONFIG.BLACKLIST_TIME)
end

local function refreshCoins()
    State.mapRoot = State.mapRoot or findMapRoot()
    if (not State.mapRoot) and (not CONFIG.GLOBAL_COIN_SCAN) then
        warnf("no map root found, and GLOBAL_COIN_SCAN off - nothing to scan")
        State.coins = {}
        return
    end
    -- mapRoot may be nil; scanCoins handles that and falls through to global sweep
    State.coins = scanCoins(State.mapRoot)
    log("coins found:", #State.coins,
        "(mapRoot:", State.mapRoot and State.mapRoot:GetFullName() or "nil",
        "globalScan:", tostring(CONFIG.GLOBAL_COIN_SCAN), ")")
    -- Make sure the removal hook is live so collected coins drop from the list
    hookCoinRemoval()
    -- Hook ChildAdded on every container we now know about
    hookContainerAdds()
end

-- Cheap line-of-sight check via raycast. If something solid sits between us
-- and the target coin, we're not "close" to it in any meaningful sense - even
-- 3 studs through a wall could mean 50 studs of actual path. We use this to
-- inflate the effective distance of blocked coins so the retargeter stops
-- flip-flopping between coins on opposite sides of geometry.
local LOS_PARAMS = RaycastParams.new()
LOS_PARAMS.FilterType  = Enum.RaycastFilterType.Exclude
LOS_PARAMS.IgnoreWater = true
local function hasLineOfSight(fromPos, targetPos)
    local char = LocalPlayer.Character
    LOS_PARAMS.FilterDescendantsInstances = char and { char } or {}
    local dir = targetPos - fromPos
    local hit = Workspace:Raycast(fromPos, dir, LOS_PARAMS)
    if not hit then return true end
    -- Allow a bit of tolerance - we might hit the coin's own hitbox
    return (hit.Position - targetPos).Magnitude < 3
end

-- Effective distance: direct distance, inflated when LOS is blocked. Used
-- EVERYWHERE we pick a target so the bot stops chasing coins through walls.
-- Close coins skip the LOS check (in tunnels NOTHING has LOS → everything
-- would be penalized equally → no useful signal).
local LOS_BLOCKED_MULT = 2.2   -- was 3.5 - less aggressive, better for tunnels
local function effectiveDistance(fromPos, coinPos)
    local direct = (coinPos - fromPos).Magnitude
    if direct < (CONFIG.LOS_SKIP_DISTANCE or 15) then
        return direct   -- too close to bother raycasting
    end
    -- Raise the ray a little off the ground so the floor doesn't count as a block
    local fromEye = fromPos + Vector3.new(0, 2, 0)
    local toEye   = coinPos + Vector3.new(0, 1, 0)
    if hasLineOfSight(fromEye, toEye) then
        return direct
    end
    return direct * LOS_BLOCKED_MULT
end

-- Remove expired entries from the recently-collected position list
local function pruneRecentCollects()
    local now = tick()
    local keep = {}
    for _, rc in ipairs(State.recentCollects) do
        if now < rc.expires then table.insert(keep, rc) end
    end
    State.recentCollects = keep
end

-- Is this position near somewhere we just collected? (respawn protection)
local RESPAWN_IGNORE_RADIUS = 4.0   -- studs
local function isAtRecentCollect(pos)
    for _, rc in ipairs(State.recentCollects) do
        if (pos - rc.pos).Magnitude < RESPAWN_IGNORE_RADIUS then
            return true
        end
    end
    return false
end

-- Read the live per-round pickup count from MainGUI.Game.CoinBags. Sums all
-- currency bag types (regular coin, snow token, egg, candy, etc) so we're
-- correct regardless of which event is running. Returns nil if nothing found.
local function readBagCount()
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    if not pg then return nil end
    local total, found = 0, false
    for _, path in ipairs(CONFIG.BAG_LABEL_PATHS) do
        local node = pg
        for _, p in ipairs(path) do
            if not node then break end
            node = node:FindFirstChild(p)
        end
        if node and (node:IsA("TextLabel") or node:IsA("TextButton")) then
            local n = tonumber(node.Text)
            if n then
                total = total + n
                found = true
            end
        end
    end
    return found and total or nil
end

-- Cull entries whose instance is no longer in workspace (round end etc.)
local function cullStaleCoins()
    local kept = {}
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance.Parent and c.instance:IsDescendantOf(Workspace) then
            table.insert(kept, c)
        end
    end
    State.coins = kept
end

-- Count how many OTHER known coins sit within CLUSTER_RADIUS of pos. Used to
-- reward cluster targets (more coins per trip).
local function clusterCountAround(pos, excludeInst)
    local r = CONFIG.CLUSTER_RADIUS or 25
    local n = 0
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance ~= excludeInst and c.instance.Parent then
            local cpos = coinPosition(c.instance)
            if cpos and (cpos - pos).Magnitude < r then
                n = n + 1
            end
        end
    end
    return n
end

local function nearestCoin(fromPos)
    pruneBlacklist()
    pruneRecentCollects()
    cullStaleCoins()
    local maxTrack = CONFIG.TRACKING_MAX_DISTANCE or 300
    local cw = CONFIG.CLUSTER_WEIGHT or 0.12
    local best, bestScore
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance.Parent and not isBlacklisted(c.instance) then
            local pos = coinPosition(c.instance)
            if pos and not isAtRecentCollect(pos) then
                c.position = pos
                local direct = (pos - fromPos).Magnitude
                if direct <= maxTrack then
                    -- LOS-adjusted distance, then cluster-adjusted score
                    local eff = effectiveDistance(fromPos, pos)
                    local nearby = clusterCountAround(pos, c.instance)
                    local score = eff / (1 + nearby * cw)
                    if (not bestScore) or score < bestScore then
                        best, bestScore = c, score
                    end
                end
            end
        end
    end
    return best
end

local function dropCoin(inst)
    for i = #State.coins, 1, -1 do
        if State.coins[i].instance == inst then
            table.remove(State.coins, i)
            break
        end
    end
end

------------------------------------------------------------------------
-- Movement
------------------------------------------------------------------------
-- Force-jump via every mechanism Roblox exposes. Minimal anti-spam cooldown
-- (one frame worth) so a call per frame can't fire on the SAME frame twice -
-- but doesn't limit back-to-back jumps the way a longer cooldown would.
-- The real flying prevention is the per-waypoint single-call guard in walkPath.
local VIM = game:GetService("VirtualInputManager")
local lastJumpTime = 0
local JUMP_COOLDOWN = 0.05   -- ~1 frame - allows true bunny-hop
local function forceJump(hum)
    local now = tick()
    if now - lastJumpTime < JUMP_COOLDOWN then return end
    lastJumpTime = now
    pcall(function() hum.Jump = true end)
    pcall(function() hum:ChangeState(Enum.HumanoidStateType.Jumping) end)
    pcall(function()
        VIM:SendKeyEvent(true,  Enum.KeyCode.Space, false, game)
        task.delay(0.05, function()
            VIM:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
        end)
    end)
end

-- Standard-pattern path walker: hum:MoveTo + MoveToFinished per waypoint.
-- Smooth WITHIN a single path (Roblox handles the walk animation).
-- The momentum bridge in the main loop handles smoothness BETWEEN paths.
-- Abort check runs in parallel to interrupt a walk when target dies.
local function walkPath(path, shouldAbort)
    local _, hum, hrp = getCharacter()
    if not hum or not hrp then return false end
    local waypoints = path:GetWaypoints()
    State.currentPath = waypoints

    for i = 2, #waypoints do   -- skip index 1 (that's our current position)
        if not State.running then State.currentPath = nil; return false end
        if shouldAbort and shouldAbort() then
            State.currentPath = nil
            return false
        end

        local wp = waypoints[i]

        -- One jump per waypoint entry - gated further by forceJump's cooldown
        local wantJump = (wp.Action == Enum.PathWaypointAction.Jump)
        if (not wantJump) and i > 1 then
            local dy = wp.Position.Y - waypoints[i-1].Position.Y
            if dy > 1.5 then wantJump = true end
        end
        if wantJump then forceJump(hum) end

        hum:MoveTo(wp.Position)

        -- Wait for MoveToFinished in a task so we can poll for abort / timeout
        local done, reached = false, false
        task.spawn(function()
            reached = hum.MoveToFinished:Wait()
            done = true
        end)

        local t0 = tick()
        local lastCheck = 0
        local triedPanicJump = false
        while not done do
            if not State.running then State.currentPath = nil; return false end
            local now = tick()
            -- Panic jump at 60% of timeout: if we're still stuck, maybe a hop clears it
            if (not triedPanicJump) and (now - t0) > (CONFIG.WAYPOINT_TIMEOUT * 0.6) then
                triedPanicJump = true
                forceJump(hum)
            end
            if now - t0 > CONFIG.WAYPOINT_TIMEOUT then
                State.currentPath = nil
                return false
            end
            if shouldAbort and (now - lastCheck > 0.15) then
                lastCheck = now
                if shouldAbort() then
                    State.currentPath = nil
                    return false
                end
            end
            task.wait(0.05)
        end

        if not reached then
            State.currentPath = nil
            return false
        end
    end

    State.currentPath = nil
    return true
end

------------------------------------------------------------------------
-- Main loop
------------------------------------------------------------------------
local function mainLoop()
    setStatus("running")
    while State.running do
        if not characterAlive() then
            setStatus("waiting for character")
            task.wait(0.5)
            continue
        end

        -- Lobby safe mode: don't chase decoration pickups in the lobby
        if CONFIG.LOBBY_SAFE_MODE and isInLobby() then
            setStatus("in lobby - paused (waiting for round)")
            task.wait(1.0)
            continue
        end

        -- REAL IN-GAME BAG COUNT: read the actual displayed value from the
        -- active Scoreboard. Much more reliable than our proximity guess.
        -- Falls back to our internal count if the GUI label can't be found.
        local bagNow = readBagCount()
        if bagNow then
            State.ownCollects = bagNow
        end

        -- Round-end detection: coin list empty for N seconds = round over.
        -- Reset internal state so a fresh round starts clean.
        if #State.coins == 0 then
            State.emptyCoinsSince = State.emptyCoinsSince or tick()
            if tick() - State.emptyCoinsSince > (CONFIG.ROUND_END_EMPTY_SECONDS or 4) then
                State.pendingOwn = {}
                -- Don't manually zero ownCollects - the real bag will reset itself
            end
        else
            State.emptyCoinsSince = nil
        end

        -- Personal cap: MM2 lets each player collect 50 coins per round.
        -- Once hit, either auto-respawn (reset the counter) or idle.
        if State.ownCollects >= (CONFIG.MAX_OWN_COLLECTS or 50) then
            if CONFIG.AUTO_RESPAWN_AT_CAP then
                setStatus("cap hit - auto-respawning")
                local _char, hum = getCharacter()
                if hum then
                    pcall(function() hum.Health = 0 end)
                    task.wait(2.0)  -- wait for respawn
                end
                State.ownCollects = 0
                State.pendingOwn  = {}
                continue
            else
                setStatus(("cap hit - %d/%d collected, idling"):format(
                    State.ownCollects, CONFIG.MAX_OWN_COLLECTS or 50))
                task.wait(1.0)
                continue
            end
        end

        local _, _, hrp = getCharacter()
        local myPos = hrp.Position

        -- Refresh coin list if empty
        if #State.coins == 0 then
            refreshCoins()
            if #State.coins == 0 then
                setStatus("no coins - idling")
                task.wait(CONFIG.IDLE_RESCAN)
                continue
            end
        end

        local target = nearestCoin(myPos)
        if not target then
            setStatus("nothing targetable - rescanning")
            refreshCoins()
            task.wait(CONFIG.IDLE_RESCAN)
            continue
        end

        State.currentTarget = target.instance
        setStatus("pathing to " .. target.instance.Name)

        -- MOMENTUM BRIDGE: start walking toward the coin RIGHT NOW while we
        -- wait for PathfindingService:ComputeAsync to return. This kills the
        -- 50-200ms stand-still gap between coins that made movement stuttery.
        do
            local _, humPre = getCharacter()
            if humPre then humPre:MoveTo(target.position) end
        end

        local path = computePath(myPos, target.position)
        if not path then
            blacklistCoin(target.instance, 5)
            setStatus("no path, blacklist short")
            task.wait(0.1)
            continue
        end

        local coinStart   = tick()
        local targetInst  = target.instance
        local originalPos = target.position
        local collected   = false  -- did we bail because we touched it?
        -- Abort callback: 4 reasons to bail a walk mid-path, all non-fatal
        local abort = function()
            -- 1. Target gone
            if not (targetInst and targetInst.Parent) then
                collected = true; return true
            end
            local primary = pickPrimary(targetInst)
            if not primary then
                collected = true; return true
            end
            -- 2. Target is in pickup animation (someone got it)
            if (primary.Position - originalPos).Magnitude > (CONFIG.COLLECTED_DRIFT_THRESHOLD or 3) then
                return true
            end
            local _, _, hrpNow = getCharacter()
            if not hrpNow then return false end
            -- 3. COLLECT-ON-PASS: we're close enough to the coin that we've
            --    physically touched it (or will as we keep moving).
            local directDist = (primary.Position - hrpNow.Position).Magnitude
            if directDist < (CONFIG.COLLECTION_RADIUS or 5) then
                -- Mark it as a pending-own NOW (not later in main loop) so if
                -- DescendantRemoving fires immediately, we still get credit.
                State.pendingOwn[targetInst] = tick() + 5.0
                collected = true; return true
            end
            -- 4. Opportunistic retarget: a NEW coin is dramatically closer
            --    using LOS-adjusted distance (so wall-blocked coins don't win)
            local curEff = effectiveDistance(hrpNow.Position, primary.Position)
            local nearest = nearestCoin(hrpNow.Position)
            if nearest and nearest.instance ~= targetInst then
                local newEff = effectiveDistance(hrpNow.Position, nearest.position)
                -- Require the new target to be MUCH better (50% closer in LOS
                -- terms). Prevents ping-pong between coins across walls.
                if newEff < curEff * 0.5 then
                    return true
                end
            end
            return false
        end
        local reached = walkPath(path, abort)
        local elapsed = tick() - coinStart

        if collected or reached then
            -- Success: clear failure count, short blacklist, remember position
            State.failureCount[targetInst] = nil
            blacklistCoin(targetInst, CONFIG.JUST_COLLECTED_COOLDOWN or 1.2)
            -- Record this spot so we don't re-chase a respawn here for ~6s
            table.insert(State.recentCollects, {
                pos     = originalPos,
                expires = tick() + 6.0,
            })
            -- Register this as a pending OWN collect. If the game removes the
            -- coin within 2s of us touching it, we get credit (not someone else).
            State.pendingOwn[targetInst] = tick() + 2.0
            if (CONFIG.INTER_COIN_WAIT or 0) > 0 then
                task.wait(CONFIG.INTER_COIN_WAIT)
            end
        elseif elapsed > CONFIG.COIN_TIMEOUT then
            -- Hard timeout: definitely unreachable, long blacklist
            State.failureCount[targetInst] = nil
            blacklistCoin(targetInst)
            setStatus("coin timeout, blacklisted")
        else
            -- Walk failed (stuck, bailed early, etc.) - track consecutive fails
            local n = (State.failureCount[targetInst] or 0) + 1
            State.failureCount[targetInst] = n
            if n >= (CONFIG.MAX_FAIL_COUNT or 2) then
                blacklistCoin(targetInst, CONFIG.REPEAT_FAIL_COOLDOWN or 45)
                setStatus(("coin unreachable (x%d), parking it"):format(n))
                State.failureCount[targetInst] = nil  -- reset after long blacklist
            else
                blacklistCoin(targetInst, CONFIG.FIRST_FAIL_COOLDOWN or 4)
                setStatus(("coin fail %d - short cooldown"):format(n))
            end
        end

        State.currentTarget = nil
    end
    setStatus("stopped")
end

------------------------------------------------------------------------
-- ESP (coin boxes via Drawing API)
------------------------------------------------------------------------
-- Uses executor's Drawing library - renders above GUIs, handles projection
-- via Camera:WorldToViewportPoint. Each visible coin gets a Square + optional
-- distance label. Skipped if Drawing isn't available on this executor.
EspState = {
    enabled   = false,
    boxes     = {},   -- [coinInstance] = { square = Drawing, label = Drawing }
    showLabel = true,
    color     = Color3.fromRGB(255, 221, 51),  -- gold
    maxDist   = 500,
    pathLines = {},   -- array of Drawing.new("Line") for the current path
    pathViz   = true, -- separate toggle for the cyan path overlay
}

local function hasDrawing()
    return typeof(Drawing) == "table" and typeof(Drawing.new) == "function"
end

local function removeEspFor(inst)
    local box = EspState.boxes[inst]
    if not box then return end
    if box.square then box.square:Remove() end
    if box.label  then box.label:Remove()  end
    EspState.boxes[inst] = nil
end

local function clearAllEsp()
    for inst in pairs(EspState.boxes) do
        removeEspFor(inst)
    end
end

local function clearPathLines()
    for _, ln in ipairs(EspState.pathLines) do
        pcall(function() ln:Remove() end)
    end
    EspState.pathLines = {}
end

local function ensurePathLine(index)
    local existing = EspState.pathLines[index]
    if existing then return existing end
    local ln = Drawing.new("Line")
    ln.Color       = CONFIG.PATH_VIZ.color
    ln.Thickness   = CONFIG.PATH_VIZ.thickness
    ln.Transparency = CONFIG.PATH_VIZ.transparency
    ln.Visible     = false
    EspState.pathLines[index] = ln
    return ln
end

local function updatePathViz()
    if not EspState.pathViz or not hasDrawing() then
        if #EspState.pathLines > 0 then clearPathLines() end
        return
    end
    local wps = State.currentPath
    if not wps or #wps < 2 then
        for _, ln in ipairs(EspState.pathLines) do ln.Visible = false end
        return
    end
    local cam = Workspace.CurrentCamera
    if not cam then return end
    -- Draw segment between consecutive waypoints
    for i = 1, #wps - 1 do
        local a = cam:WorldToViewportPoint(wps[i].Position)
        local b = cam:WorldToViewportPoint(wps[i+1].Position)
        local ln = ensurePathLine(i)
        if a.Z > 0 and b.Z > 0 then
            ln.From    = Vector2.new(a.X, a.Y)
            ln.To      = Vector2.new(b.X, b.Y)
            ln.Visible = true
        else
            ln.Visible = false
        end
    end
    -- Hide any leftover lines from a longer previous path
    for i = #wps, #EspState.pathLines do
        if EspState.pathLines[i] then EspState.pathLines[i].Visible = false end
    end
end

local function ensureBoxFor(inst)
    if EspState.boxes[inst] then return EspState.boxes[inst] end
    local sq = Drawing.new("Square")
    sq.Thickness   = 2
    sq.Color       = EspState.color
    sq.Filled      = false
    sq.Transparency = 1
    sq.Visible     = false

    local lbl = Drawing.new("Text")
    lbl.Size      = 13
    lbl.Center    = true
    lbl.Outline   = true
    lbl.Color     = EspState.color
    lbl.Visible   = false

    local entry = { square = sq, label = lbl }
    EspState.boxes[inst] = entry
    return entry
end

local function updateEsp()
    if not EspState.enabled or not hasDrawing() then
        -- Fully tear down any existing drawings so they can't linger on screen.
        -- Cheaper than fighting a dict that might have stale entries.
        if next(EspState.boxes) then
            clearAllEsp()
        end
        return
    end

    local cam = Workspace.CurrentCamera
    if not cam then return end
    local _, _, hrp = getCharacter()
    local myPos = hrp and hrp.Position or cam.CFrame.Position

    -- Build a quick lookup for current coins
    local live = {}
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance.Parent then
            live[c.instance] = c
        end
    end

    -- Remove stale drawings
    for inst in pairs(EspState.boxes) do
        if not live[inst] then
            removeEspFor(inst)
        end
    end

    -- Update live ones
    local driftThresh = CONFIG.COLLECTED_DRIFT_THRESHOLD or 3
    for inst, c in pairs(live) do
        local pos = coinPosition(inst) or c.position
        if pos then
            local dist = (pos - myPos).Magnitude
            -- Drift-hide: if the coin has moved from where we first saw it,
            -- it's in the pickup animation (floating up before despawn).
            local drift = c.origin and (pos - c.origin).Magnitude or 0
            if drift > driftThresh then
                local box = EspState.boxes[inst]
                if box then
                    box.square.Visible = false
                    box.label.Visible  = false
                end
            elseif dist > EspState.maxDist then
                local box = EspState.boxes[inst]
                if box then
                    box.square.Visible = false
                    box.label.Visible  = false
                end
            else
                local screenPos, onScreen = cam:WorldToViewportPoint(pos)
                local box = ensureBoxFor(inst)
                if onScreen and screenPos.Z > 0 then
                    -- Scale box by distance (perspective)
                    local size = math.clamp(2200 / math.max(dist, 1), 14, 160)
                    box.square.Size     = Vector2.new(size, size)
                    box.square.Position = Vector2.new(screenPos.X - size/2, screenPos.Y - size/2)
                    box.square.Visible  = true

                    if EspState.showLabel then
                        box.label.Text     = ("Coin [%.0fm]"):format(dist)
                        box.label.Position = Vector2.new(screenPos.X, screenPos.Y - size/2 - 16)
                        box.label.Visible  = true
                    else
                        box.label.Visible = false
                    end
                else
                    box.square.Visible = false
                    box.label.Visible  = false
                end
            end
        end
    end
end

------------------------------------------------------------------------
-- Rayfield GUI
------------------------------------------------------------------------
-- Try local file first (fast, offline-safe), fall back to the sirius CDN.
local Rayfield
local function loadRayfield()
    if Rayfield then return Rayfield end
    -- 1. Local file next to this script (requires executor `readfile` + `loadstring`)
    local localPath = "mm2 auto token collector/Rayfield.lua"
    if typeof(readfile) == "function" and typeof(isfile) == "function" and isfile(localPath) then
        local ok, mod = pcall(function()
            return loadstring(readfile(localPath))()
        end)
        if ok and mod then
            log("Rayfield loaded from disk:", localPath)
            Rayfield = mod
            return Rayfield
        end
        warnf("local Rayfield load failed, falling back to CDN:", mod)
    end
    -- 2. Remote (works on any executor with HttpGet enabled)
    local ok, mod = pcall(function()
        return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
    end)
    if ok and mod then
        log("Rayfield loaded from CDN")
        Rayfield = mod
        return Rayfield
    end
    warnf("Rayfield failed to load from CDN:", mod)
    return nil
end

local GuiRefs = {}

local function updateGuiStatus()
    pcall(function()
        if GuiRefs.statusLabel then
            GuiRefs.statusLabel:Set(("Status: %s"):format(State.lastStatus))
        end
        if GuiRefs.coinsLabel then
            local bag = readBagCount()
            GuiRefs.coinsLabel:Set(("Coins known: %d   |   Bag: %s / %d%s"):format(
                #State.coins,
                tostring(bag or "?"),
                CONFIG.MAX_OWN_COLLECTS or 50,
                State.hasElite and " (Elite)" or ""))
        end
        if GuiRefs.targetLabel then
            GuiRefs.targetLabel:Set(("Target: %s"):format(
                State.currentTarget and State.currentTarget.Name or "-"))
        end
    end)
    -- Swallow any Rayfield API quirks silently - don't spam console
end

local function buildGui()
    local rf = loadRayfield()
    if not rf then
        warnf("GUI disabled - Rayfield unavailable")
        return
    end

    local Window = rf:CreateWindow({
        Name              = "MM2 AutoToken",
        LoadingTitle      = "MM2 AutoToken",
        LoadingSubtitle   = "by ENI",
        ConfigurationSaving = { Enabled = false },
        KeySystem         = false,
        Discord           = { Enabled = false },
    })

    local Main = Window:CreateTab("Main", 4483362458)

    GuiRefs.statusLabel = Main:CreateLabel("Status: idle")
    GuiRefs.coinsLabel  = Main:CreateLabel("Coins known: 0   |   You: 0/50")
    GuiRefs.targetLabel = Main:CreateLabel("Target: -")

    local function safeNotify(args)
        pcall(function() rf:Notify(args) end)
    end

    Main:CreateToggle({
        Name = "Auto Collect",
        CurrentValue = false,
        Flag = "AutoCollect",
        Callback = function(v)
            local ok, err = pcall(function()
                if v then AutoWalk.start() else AutoWalk.stop() end
            end)
            if not ok then warnf("AutoCollect callback error:", err) end
        end,
    })

    Main:CreateToggle({
        Name = "Coin ESP",
        CurrentValue = false,
        Flag = "ESP",
        Callback = function(v)
            EspState.enabled = v
            if not v then clearAllEsp() end
            if v and #State.coins == 0 then
                -- Make sure we have something to draw
                State.mapRoot = findMapRoot()
                refreshCoins()
            end
        end,
    })

    Main:CreateToggle({
        Name = "ESP distance label",
        CurrentValue = true,
        Flag = "ESPLabel",
        Callback = function(v) EspState.showLabel = v end,
    })

    Main:CreateToggle({
        Name = "Path Visualization",
        CurrentValue = true,
        Flag = "PathViz",
        Callback = function(v)
            EspState.pathViz = v
            if not v then clearPathLines() end
        end,
    })

    -- Removed per request: Murderer Dodge, Lobby Safe Mode, Round-only toggles.
    -- ROUND_ONLY is locked ON in CONFIG so lobby snowflakes stay ignored.

    Main:CreateToggle({
        Name = "Auto respawn at full bag",
        CurrentValue = CONFIG.AUTO_RESPAWN_AT_CAP,
        Flag = "AutoRespawnCap",
        Callback = function(v) CONFIG.AUTO_RESPAWN_AT_CAP = v end,
    })

    Main:CreateButton({
        Name = "Rescan Coins",
        Callback = function()
            local ok, err = pcall(function()
                State.mapRoot = findMapRoot()
                refreshCoins()
                hookCoinRemoval()
            end)
            if not ok then warnf("Rescan error:", err) end
            safeNotify({ Title = "Rescan", Content = ("Found %d coins"):format(#State.coins), Duration = 3 })
        end,
    })

    local Debug = Window:CreateTab("Debug", 4483362458)

    Debug:CreateButton({
        Name = "Probe (console dump)",
        Callback = function()
            pcall(AutoWalk.probe)
            safeNotify({ Title = "Probe", Content = "Check the console/log", Duration = 3 })
        end,
    })
    Debug:CreateSlider({
        Name = "ESP max distance",
        Range = { 50, 2000 },
        Increment = 10,
        Suffix = " studs",
        CurrentValue = EspState.maxDist,
        Flag = "ESPMax",
        Callback = function(v) EspState.maxDist = v end,
    })
    Debug:CreateSlider({
        Name = "Tracking max distance (walk-to)",
        Range = { 50, 1000 },
        Increment = 10,
        Suffix = " studs",
        CurrentValue = CONFIG.TRACKING_MAX_DISTANCE,
        Flag = "TrackMax",
        Callback = function(v) CONFIG.TRACKING_MAX_DISTANCE = v end,
    })
    Debug:CreateSlider({
        Name = "Waypoint timeout",
        Range = { 0.5, 10 },
        Increment = 0.5,
        Suffix = " s",
        CurrentValue = CONFIG.WAYPOINT_TIMEOUT,
        Flag = "WPT",
        Callback = function(v) CONFIG.WAYPOINT_TIMEOUT = v end,
    })
    Debug:CreateSlider({
        Name = "Coin timeout",
        Range = { 2, 30 },
        Increment = 1,
        Suffix = " s",
        CurrentValue = CONFIG.COIN_TIMEOUT,
        Flag = "CT",
        Callback = function(v) CONFIG.COIN_TIMEOUT = v end,
    })
    Debug:CreateButton({
        Name = "Clear blacklist",
        Callback = function()
            State.blacklist = {}
            safeNotify({ Title = "Blacklist", Content = "Cleared", Duration = 2 })
        end,
    })

    GuiRefs.window = Window
    GuiRefs.rayfield = rf
    log("Rayfield window created")
end

------------------------------------------------------------------------
-- Control surface
------------------------------------------------------------------------
function hookCoinRemoval()
    if State.connections.coinRemoved then
        State.connections.coinRemoved:Disconnect()
    end
    -- Hook workspace-wide when scanning globally, otherwise just the map root
    local hookTarget = CONFIG.GLOBAL_COIN_SCAN and Workspace or State.mapRoot
    if not hookTarget then return end
    State.connections.coinRemoved = hookTarget.DescendantRemoving:Connect(function(inst)
        State.failureCount[inst] = nil  -- clean up leak
        -- Did WE collect this one?
        -- A) Pending-own: we touched it recently (primary signal)
        -- B) Proximity fallback: we're currently within 7 studs of the removal
        --    position (covers cases where pending-own didn't register in time)
        local counted = false
        local pendExp = State.pendingOwn[inst]
        if pendExp and tick() < pendExp then
            counted = true
        else
            local primary = pickPrimary(inst)
            local _, _, hrp = getCharacter()
            if primary and hrp and (primary.Position - hrp.Position).Magnitude < 7 then
                counted = true
            end
        end
        if counted then
            State.ownCollects = State.ownCollects + 1
        end
        State.pendingOwn[inst] = nil
        for _, c in ipairs(State.coins) do
            if c.instance == inst then
                State.coinsCollected += 1
                dropCoin(inst)
                log("coin removed:", inst.Name, "total collected:", State.coinsCollected)
                break
            end
        end
    end)
end

-- AutoWalk forward-declared earlier; populate it now.
AutoWalk = {}

function AutoWalk.start()
    if State.running then return end
    State.running = true
    State.mapRoot = findMapRoot()
    refreshCoins()
    hookCoinRemoval()
    task.spawn(mainLoop)
    log("started")
end

function AutoWalk.stop()
    State.running = false
    local _, hum = getCharacter()
    if hum then
        hum:MoveTo(hum.RootPart and hum.RootPart.Position or Vector3.new())
    end
    setStatus("stopped")
    log("stopped")
end

function AutoWalk.toggle()
    if State.running then AutoWalk.stop() else AutoWalk.start() end
end

function AutoWalk.stats()
    return {
        running        = State.running,
        coinsKnown     = #State.coins,
        coinsCollected = State.coinsCollected,
        status         = State.lastStatus,
        mapRoot        = State.mapRoot and State.mapRoot:GetFullName() or nil,
    }
end

-- Recon helper - call from the console to sanity-check names
function AutoWalk.probe()
    local map = findMapRoot()
    print("[AutoWalk.probe] map root:", map and map:GetFullName() or "<none>")
    if not map then return end
    local sample = scanCoins(map)
    print(("[AutoWalk.probe] coins matched: %d"):format(#sample))
    for i = 1, math.min(5, #sample) do
        print(("  [%d] %s @ %s"):format(i, sample[i].instance:GetFullName(), tostring(sample[i].position)))
    end
    local players = Players:GetPlayers()
    for _, p in ipairs(players) do
        print(("  player: %s"):format(p.Name))
    end
end

_G.AutoWalk = AutoWalk

------------------------------------------------------------------------
-- Hotkey + HUD refresh
------------------------------------------------------------------------
State.connections.input = UserInputService.InputBegan:Connect(function(input, processed)
    if processed then return end
    if input.KeyCode == CONFIG.TOGGLE_KEY then
        AutoWalk.toggle()
    end
end)

State.connections.renderStep = RunService.RenderStepped:Connect(function()
    updateEsp()
    updatePathViz()
end)

-- Slower cadence for GUI text updates + periodic coin rescan (coins respawn)
State.connections.heartbeat = RunService.Heartbeat:Connect(function()
    local now = tick()
    State._lastGuiTick = State._lastGuiTick or 0
    State._lastRescan  = State._lastRescan  or 0
    if now - State._lastGuiTick > 0.25 then
        State._lastGuiTick = now
        updateGuiStatus()
    end
    -- Auto-rescan for new/respawned coins - only when ESP or Auto Collect is on,
    -- otherwise we're wasting CPU scanning for nothing.
    if (EspState.enabled or State.running)
       and now - State._lastRescan > (CONFIG.AUTO_RESCAN_INTERVAL or 3) then
        State._lastRescan = now
        pcall(refreshCoins)
    end
end)

-- Build the GUI (non-fatal if Rayfield can't load - hotkey + _G.AutoWalk still work)
task.spawn(function()
    local ok, err = pcall(buildGui)
    if not ok then warnf("buildGui error:", err) end
end)

------------------------------------------------------------------------
-- Cleanup function - kill EVERYTHING this script created. Registered on
-- _G so the top of the file (on next Run) can call it to tear us down
-- before building a fresh instance.
------------------------------------------------------------------------
_G.MM2AutoToken_Cleanup = function()
    -- Stop main loop first so it doesn't react to things disappearing
    State.running = false

    -- Disconnect every connection we registered (handles both direct
    -- RBXScriptConnection entries and nested { container = conn } tables)
    for _, conn in pairs(State.connections) do
        if typeof(conn) == "RBXScriptConnection" then
            pcall(function() conn:Disconnect() end)
        elseif type(conn) == "table" then
            for _, c in pairs(conn) do
                if typeof(c) == "RBXScriptConnection" then
                    pcall(function() c:Disconnect() end)
                end
            end
        end
    end
    State.connections = {}

    -- Destroy every ESP drawing
    for inst in pairs(EspState.boxes) do
        local box = EspState.boxes[inst]
        if box then
            pcall(function() if box.square then box.square:Remove() end end)
            pcall(function() if box.label  then box.label:Remove()  end end)
        end
    end
    EspState.boxes = {}

    -- Destroy path visualization lines
    for _, ln in ipairs(EspState.pathLines) do
        pcall(function() ln:Remove() end)
    end
    EspState.pathLines = {}

    -- Tear down Rayfield window if we built one
    if GuiRefs.rayfield then
        pcall(function()
            if GuiRefs.rayfield.Destroy then
                GuiRefs.rayfield:Destroy()
            end
        end)
    end
    -- Belt & braces: also nuke any leftover ScreenGui named AutoWalkHUD
    local pg = LocalPlayer and LocalPlayer:FindFirstChildOfClass("PlayerGui")
    if pg then
        for _, g in ipairs(pg:GetChildren()) do
            if g.Name == "Rayfield" or g.Name == "AutoWalkHUD" then
                pcall(function() g:Destroy() end)
            end
        end
    end

    _G.AutoWalk = nil
    print("[AutoWalk] previous instance cleaned up")
end

log("loaded - press RightShift to toggle, use the GUI, or run _G.AutoWalk.probe()")
