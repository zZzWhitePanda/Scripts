--!nocheck
-- MM2 Legit Auto Farm

-- Bump on every push. Minor (0.01) = small tweak/fix. Major (1.00) =
-- big feature or overhaul.
local SCRIPT_VERSION = "1.39"

------------------------------------------------------------------------
-- Wait for game to finish loading (auto-exec can fire pre-load)
------------------------------------------------------------------------
if not game:IsLoaded() then
    game.Loaded:Wait()
end

------------------------------------------------------------------------
-- Previous-instance cleanup
------------------------------------------------------------------------
if _G.MM2AutoToken_Cleanup then
    pcall(_G.MM2AutoToken_Cleanup)
    _G.MM2AutoToken_Cleanup = nil
end

-- Instance token: every background loop checks this against the global.
-- When a newer script loads, the global is overwritten, so older loops
-- see a mismatch and terminate themselves (survives cleanup races).
local MY_INSTANCE = tick() .. "-" .. math.random(1, 1e9)
_G.MM2AutoToken_Instance = MY_INSTANCE
local function isCurrentInstance()
    return _G.MM2AutoToken_Instance == MY_INSTANCE
end

-- Hard GUI wipe at startup: cleanup function may not be registered yet
-- when a second copy injects (race condition on server-hop + auto-exec),
-- so we can't rely on it. Kill any Rayfield directly.
local function killStrayGuis()
    -- Hunt for any ScreenGui that looks like one of ours - name match OR
    -- a child TextLabel whose text starts with "MM2 Legit Auto Farm"
    -- (catches Rayfield windows that got renamed at runtime).
    local function wipe(parent)
        if not parent then return end
        for _, g in ipairs(parent:GetChildren()) do
            local kill = false
            if g.Name == "Rayfield" or g.Name == "AutoWalkHUD" then
                kill = true
            elseif g:IsA("ScreenGui") then
                for _, d in ipairs(g:GetDescendants()) do
                    if d:IsA("TextLabel") and d.Text
                       and d.Text:find("MM2 Legit Auto Farm", 1, true) then
                        kill = true; break
                    end
                end
            end
            if kill then pcall(function() g:Destroy() end) end
        end
    end
    pcall(function() wipe(game:GetService("CoreGui")) end)
    local plr = game:GetService("Players").LocalPlayer
    if plr then pcall(function() wipe(plr:FindFirstChildOfClass("PlayerGui")) end) end
end
killStrayGuis()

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
if not LocalPlayer then
    Players:GetPropertyChangedSignal("LocalPlayer"):Wait()
    LocalPlayer = Players.LocalPlayer
end
if not LocalPlayer then
    repeat task.wait() until Players.LocalPlayer
    LocalPlayer = Players.LocalPlayer
end

------------------------------------------------------------------------
-- Config
------------------------------------------------------------------------
local CONFIG = {
    DEBUG      = true,
    TOGGLE_KEY = Enum.KeyCode.RightShift,

    -- Scanner targets
    MAP_PATHS = {
        {"Station", "CoinContainer"},
        {"Map"},
        {"CurrentMap"},
        {"Maps", "Current"},
    },
    COIN_NAMES   = { "coin_server", "snowflake", "coin", "token", "pickup" },
    COIN_CLASSES = { "Part", "MeshPart", "UnionOperation", "Model" },

    -- Filtering
    ROUND_ONLY = true,
    ROUND_ONLY_DROP_NAMES = { "snowflake" },

    STRICT_PARENT = true,
    COIN_PICKUP_PARENTS = {
        "Lobby", "Map", "Maps", "CoinContainer", "Pickups", "Coins",
    },

    COIN_NAME_CLASS_RULES = {
        snowflake   = { "Model" },
        coin_server = { "Part", "MeshPart" },
    },
    COIN_NAME_MIN_PARTS         = { snowflake = 2 },
    COIN_NAME_REQUIRED_CHILDREN = { snowflake = { "Snowflake" } },

    LOBBY_SAFE_MODE = false,
    ROUND_MAP_NAMES = { "CurrentMap", "GameMap", "ActiveMap" },

    COIN_ANCESTOR_EXCLUDE = { "decoration", "decorations", "ornament" },
    COIN_NAME_EXCLUDE     = { "snowflakes", "snow_detail_straight" },

    -- Scan / ESP
    AUTO_RESCAN_INTERVAL      = 10.0,
    COLLECTED_DRIFT_THRESHOLD = 3.0,
    GLOBAL_COIN_SCAN          = true,

    -- Pathfinding
    AGENT = {
        AgentRadius      = 2,
        AgentHeight      = 5,
        AgentCanJump     = true,
        AgentJumpHeight  = 12,
        AgentMaxSlope    = 60,
        WaypointSpacing  = 3,
        Costs = { Plastic = 1, Grass = 1, Wood = 1, Water = 10 },
    },
    AGENT_RETRY = {
        AgentRadius      = 1.2,
        AgentHeight      = 5,
        AgentCanJump     = true,
        AgentJumpHeight  = 12,
        AgentMaxSlope    = 60,
        WaypointSpacing  = 3,
        Costs = { Plastic = 1, Grass = 1, Wood = 1, Water = 10 },
    },

    -- Timing
    WAYPOINT_TIMEOUT = 1.5,
    COIN_TIMEOUT     = 8.0,
    BLACKLIST_TIME   = 15.0,
    IDLE_RESCAN      = 0.4,

    -- Collect behaviour
    COLLECTION_RADIUS       = 2.5,
    JUST_COLLECTED_COOLDOWN = 1.2,
    FIRST_FAIL_COOLDOWN     = 4.0,
    REPEAT_FAIL_COOLDOWN    = 45.0,
    MAX_FAIL_COUNT          = 2,
    INTER_COIN_WAIT         = 0.0,

    -- Stuck detection
    STUCK_DISTANCE = 1.5,
    STUCK_WINDOW   = 1.2,

    -- Waypoint lookahead: start moving to the next waypoint once we're
    -- within this many studs of the current one, instead of waiting for
    -- MoveToFinished to fully arrive. Keeps the humanoid in continuous
    -- motion so it doesn't look like it's tapping direction keys.
    -- Only applied to intermediate waypoints; the final waypoint still
    -- requires full arrival so coin-collection radius triggers correctly.
    WAYPOINT_LOOKAHEAD = 4.0,

    -- Cap (set at startup based on Elite gamepass ownership)
    MAX_OWN_COLLECTS        = 40,
    CAP_WITH_ELITE          = 50,
    CAP_WITHOUT_ELITE       = 40,
    ROUND_END_EMPTY_SECONDS = 4.0,
    ELITE_GAMEPASS_IDS      = { 429957 },

    TRACKING_MAX_DISTANCE = 300,
    AUTO_RESPAWN_AT_CAP   = false,

    -- Auto-reset if map name contains any of these (case-insensitive)
    SKIP_GAMEMODE_ENABLED = false,
    SKIP_GAMEMODE_PATTERNS = { "6v6" },

    -- In-game bag counter paths (per currency type)
    BAG_LABEL_PATHS = {
        { "MainGUI", "Game", "CoinBags", "Container", "Coin",      "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "SnowToken", "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "Egg",       "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "Candy",     "CurrencyFrame", "Icon", "Coins" },
        { "MainGUI", "Game", "CoinBags", "Container", "BeachBall", "CurrencyFrame", "Icon", "Coins" },
    },

    -- Targeting
    CLUSTER_RADIUS    = 25,
    CLUSTER_WEIGHT    = 0.12,
    LOS_SKIP_DISTANCE = 15,

    -- Path visualization
    PATH_VIZ = {
        enabled      = true,
        color        = Color3.fromRGB(0, 220, 255),
        thickness    = 2,
        transparency = 0.85,
    },
}

------------------------------------------------------------------------
-- Forward declarations
------------------------------------------------------------------------
local AutoWalk
local hookCoinRemoval
local State
local EspState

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

local function isInLobby()
    local hasLobby = Workspace:FindFirstChild("Lobby") ~= nil
    if not hasLobby then return false end
    for _, n in ipairs(CONFIG.ROUND_MAP_NAMES or {}) do
        if Workspace:FindFirstChild(n) then return false end
    end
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

-- Multi-layer coin filter: name exclude -> name match -> class rule -> min parts
-- -> required children -> strict parent -> ancestor exclude
local function looksLikeCoin(inst)
    local lname = string.lower(inst.Name)

    for _, bad in ipairs(CONFIG.COIN_NAME_EXCLUDE or {}) do
        if lname == bad then return false end
    end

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

    local classRule = CONFIG.COIN_NAME_CLASS_RULES
                      and CONFIG.COIN_NAME_CLASS_RULES[matchedName]
    if classRule then
        local ok = false
        for _, cls in ipairs(classRule) do
            if inst:IsA(cls) then ok = true; break end
        end
        if not ok then return false end
    end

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

    local reqChildren = CONFIG.COIN_NAME_REQUIRED_CHILDREN
                        and CONFIG.COIN_NAME_REQUIRED_CHILDREN[matchedName]
    if reqChildren and inst:IsA("Model") then
        local found = false
        for _, wanted in ipairs(reqChildren) do
            if inst:FindFirstChild(wanted) then found = true; break end
        end
        if not found then return false end
    end

    if CONFIG.STRICT_PARENT and not isPickupParent(inst.Parent) then
        return false
    end

    if hasDecorationAncestor(inst) then return false end

    return true
end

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

-- Containers where coins have been seen (for ChildAdded hooks)
local KnownContainers = setmetatable({}, { __mode = "k" })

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
                    origin   = primary.Position,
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
        for _, child in ipairs(Workspace:GetChildren()) do
            if child ~= mapRoot and (child:IsA("Folder") or child:IsA("Model")) then
                scanCoinsIn(child, coins, seen, seenPrimary)
            end
        end
    end
    return coins
end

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

local function hookContainerAdds()
    if State.connections.workspaceAdded then return end
    State.connections.workspaceAdded = Workspace.DescendantAdded:Connect(function(inst)
        task.defer(tryRegisterCoin, inst)
    end)
end

------------------------------------------------------------------------
-- Pathfinding
------------------------------------------------------------------------
local function tryCompute(agent, fromPos, toPos)
    local path = PathfindingService:CreatePath(agent)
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

local function computePath(fromPos, toPos)
    -- Primary
    local path = tryCompute(CONFIG.AGENT, fromPos, toPos)
    if path then return path end
    -- Retry with a skinnier agent for tight gaps
    path = tryCompute(CONFIG.AGENT_RETRY, fromPos, toPos)
    if path then return path end
    -- Last resort: path to a point slightly above the coin (in case endpoint is in a wall)
    local lifted = toPos + Vector3.new(0, 3, 0)
    path = tryCompute(CONFIG.AGENT_RETRY, fromPos, lifted)
    return path
end

------------------------------------------------------------------------
-- State
------------------------------------------------------------------------
State = {
    failureCount    = {},
    recentCollects  = {},
    pendingOwn      = {},
    ownCollects     = 0,
    emptyCoinsSince = nil,
    running         = false,
    mapRoot         = nil,
    coins           = {},
    blacklist       = {},
    attemptedCoins  = {},
    currentTarget   = nil,
    coinsCollected  = 0,
    lastStatus      = "idle",
    connections     = {},
    hasElite        = false,

    -- Stats
    scriptStartedAt = tick(),
    totalRunTime    = 0,
    runStartedAt    = nil,
    totalCoins      = 0,
    roundsPlayed    = 0,
    inRound         = false,
    sessionStart    = tick(),
}

local function getTotalRunTime()
    local base = State.totalRunTime or 0
    if State.runStartedAt then
        base = base + (tick() - State.runStartedAt)
    end
    return base
end

local function formatDuration(sec)
    sec = math.max(0, math.floor(sec or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
        return ("%d:%02d:%02d"):format(h, m, s)
    end
    return ("%02d:%02d"):format(m, s)
end

-- pollRoundAndCoins is defined later (after readBagCount) and called from updateGuiStatus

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

-- Status flap suppression: if we alternate between the same two
-- statuses (e.g. "going to next token" <-> "looking for next token")
-- faster than this window, only log the first flip. The actual status
-- still updates internally - this just quiets the console.
local STATUS_FLAP_WINDOW = 3.0

local function setStatus(s)
    if State.lastStatus == s then
        return
    end
    local now = tick()
    local isFlap = (
        State.lastStatus ~= nil
        and State.statusBeforeLast == s
        and State.lastStatusLoggedAt
        and (now - State.lastStatusLoggedAt) < STATUS_FLAP_WINDOW
    )
    State.statusBeforeLast = State.lastStatus
    State.lastStatus = s
    if not isFlap then
        State.lastStatusLoggedAt = now
        log("status:", s)
    end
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
    if State.attemptedCoins and State.attemptedCoins[inst] then
        return true
    end
    local t = State.blacklist[inst]
    return t and tick() < t
end

local function blacklistCoin(inst, dur)
    State.blacklist[inst] = tick() + (dur or CONFIG.BLACKLIST_TIME)
end

local function markAttempted(inst)
    if not inst then return end
    State.attemptedCoins = State.attemptedCoins or {}
    State.attemptedCoins[inst] = true
end

local function refreshCoins()
    State.mapRoot = State.mapRoot or findMapRoot()
    if (not State.mapRoot) and (not CONFIG.GLOBAL_COIN_SCAN) then
        warnf("no map root found, and GLOBAL_COIN_SCAN off - nothing to scan")
        State.coins = {}
        return
    end
    State.coins = scanCoins(State.mapRoot)
    hookCoinRemoval()
    hookContainerAdds()
end

------------------------------------------------------------------------
-- Line of sight / effective distance
------------------------------------------------------------------------
local LOS_PARAMS = RaycastParams.new()
LOS_PARAMS.FilterType  = Enum.RaycastFilterType.Exclude
LOS_PARAMS.IgnoreWater = true

local function buildLosFilter()
    local filter = {}
    for _, p in ipairs(Players:GetPlayers()) do
        if p.Character then table.insert(filter, p.Character) end
    end
    for _, c in ipairs(State.coins or {}) do
        if c.instance then table.insert(filter, c.instance) end
    end
    return filter
end

local function hasLineOfSight(fromPos, targetPos)
    local dir = targetPos - fromPos
    local filter = buildLosFilter()
    -- Walk through non-collidable hits so trigger volumes / decorations
    -- don't fake-block the sightline.
    for _ = 1, 4 do
        LOS_PARAMS.FilterDescendantsInstances = filter
        local hit = Workspace:Raycast(fromPos, dir, LOS_PARAMS)
        if not hit then return true end
        if (hit.Position - targetPos).Magnitude < 3 then return true end
        if hit.Instance and not hit.Instance.CanCollide then
            table.insert(filter, hit.Instance)
        else
            return false
        end
    end
    return false
end

local LOS_BLOCKED_MULT = 2.2
local Y_FLOOR_THRESHOLD = 6    -- studs of Y diff that count as "different floor"
local Y_FLOOR_PENALTY   = 4.0  -- added effective studs per Y stud of difference

local function effectiveDistance(fromPos, coinPos)
    local direct = (coinPos - fromPos).Magnitude

    -- Vertical penalty: coins on a higher/lower floor need stairs/ramps,
    -- so the real walk distance is MUCH longer than straight-line.
    local yDelta = math.abs(coinPos.Y - fromPos.Y)
    local yPenalty = 0
    if yDelta > Y_FLOOR_THRESHOLD then
        yPenalty = (yDelta - Y_FLOOR_THRESHOLD) * Y_FLOOR_PENALTY
    end

    if direct < (CONFIG.LOS_SKIP_DISTANCE or 15) and yDelta <= Y_FLOOR_THRESHOLD then
        return direct
    end

    local fromEye = fromPos + Vector3.new(0, 2, 0)
    local toEye   = coinPos + Vector3.new(0, 1, 0)
    if hasLineOfSight(fromEye, toEye) then
        return direct + yPenalty
    end
    return direct * LOS_BLOCKED_MULT + yPenalty
end

------------------------------------------------------------------------
-- Respawn protection
------------------------------------------------------------------------
local function pruneRecentCollects()
    local now = tick()
    local keep = {}
    for _, rc in ipairs(State.recentCollects) do
        if now < rc.expires then table.insert(keep, rc) end
    end
    State.recentCollects = keep
end

local RESPAWN_IGNORE_RADIUS = 4.0
local function isAtRecentCollect(pos)
    for _, rc in ipairs(State.recentCollects) do
        if (pos - rc.pos).Magnitude < RESPAWN_IGNORE_RADIUS then
            return true
        end
    end
    return false
end

------------------------------------------------------------------------
-- Bag counter (reads live in-game HUD value)
------------------------------------------------------------------------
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

-- End-of-round victory banner detection. In MM2 the server deletes coin
-- instances a few seconds before the bag UI tears down, so relying on
-- bag==nil alone leaves the bot chasing ghost coin references. The
-- victory frames (InnocentVictory / MurdererVictory / RunnerVictory /
-- VillagerVictory) go Visible the moment the round is called.
local VICTORY_FRAME_NAMES = {
    InnocentVictory = true,
    MurdererVictory = true,
    RunnerVictory   = true,
    VillagerVictory = true,
}
local function isVictoryScreenUp()
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    if not pg then return false end
    for _, inst in ipairs(pg:GetDescendants()) do
        if VICTORY_FRAME_NAMES[inst.Name] and inst:IsA("GuiObject") and inst.Visible then
            local node = inst.Parent
            local allVis = true
            while node and node ~= pg do
                if node:IsA("GuiObject") and not node.Visible then
                    allVis = false; break
                end
                if node:IsA("ScreenGui") and not node.Enabled then
                    allVis = false; break
                end
                node = node.Parent
            end
            if allVis then return true end
        end
    end
    return false
end

local function cullStaleCoins()
    local kept = {}
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance.Parent and c.instance:IsDescendantOf(Workspace) then
            table.insert(kept, c)
        end
    end
    State.coins = kept
end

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

local PROXIMITY_WIN_RADIUS = 10

local function nearestCoin(fromPos)
    pruneBlacklist()
    pruneRecentCollects()
    cullStaleCoins()
    local maxTrack = CONFIG.TRACKING_MAX_DISTANCE or 300
    local cw = CONFIG.CLUSTER_WEIGHT or 0.12
    local best, bestScore
    local proxBest, proxDist
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance.Parent and not isBlacklisted(c.instance) then
            local pos = coinPosition(c.instance)
            if pos and not isAtRecentCollect(pos) then
                c.position = pos
                local direct = (pos - fromPos).Magnitude
                if direct <= maxTrack then
                    local yDelta = math.abs(pos.Y - fromPos.Y)
                    if direct < PROXIMITY_WIN_RADIUS and yDelta <= 6 then
                        if (not proxDist) or direct < proxDist then
                            proxBest, proxDist = c, direct
                        end
                    end
                    local eff    = effectiveDistance(fromPos, pos)
                    local nearby = clusterCountAround(pos, c.instance)
                    local score  = eff / (1 + nearby * cw)
                    if (not bestScore) or score < bestScore then
                        best, bestScore = c, score
                    end
                end
            end
        end
    end
    -- Any coin within 10 studs wins no matter what cluster scoring says
    if proxBest then return proxBest end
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
local lastJumpTime = 0
local JUMP_COOLDOWN = 0.8

local function forceJump(hum)
    if not hum then return end
    local now = tick()
    if now - lastJumpTime < JUMP_COOLDOWN then return end
    local state = hum:GetState()
    if state == Enum.HumanoidStateType.Freefall
       or state == Enum.HumanoidStateType.Jumping
       or state == Enum.HumanoidStateType.FallingDown then
        return
    end
    lastJumpTime = now
    pcall(function() hum.Jump = true end)
    pcall(function() hum:ChangeState(Enum.HumanoidStateType.Jumping) end)
end

local function walkPath(path, shouldAbort)
    local _, hum, hrp = getCharacter()
    if not hum or not hrp then return false end
    local waypoints = path:GetWaypoints()
    State.currentPath = waypoints

    for i = 2, #waypoints do
        if not State.running then State.currentPath = nil; return false end
        if shouldAbort and shouldAbort() then
            State.currentPath = nil
            return false
        end

        local wp = waypoints[i]
        local isFinal = (i == #waypoints)

        local wantJump = (wp.Action == Enum.PathWaypointAction.Jump)
        if (not wantJump) and i > 1 then
            local dy = wp.Position.Y - waypoints[i-1].Position.Y
            if dy > 1.5 then wantJump = true end
        end
        if wantJump then forceJump(hum) end

        hum:MoveTo(wp.Position)

        -- MoveToFinished watcher (final-arrival signal). For intermediate
        -- waypoints we don't block on this - we hand off to the next
        -- waypoint early via lookahead so the humanoid keeps moving.
        local done, reached = false, false
        task.spawn(function()
            reached = hum.MoveToFinished:Wait()
            done = true
        end)

        local lookahead = CONFIG.WAYPOINT_LOOKAHEAD or 4.0

        local t0 = tick()
        local lastCheck = 0
        local triedPanicJump = false
        local stuckRef = hrp.Position
        local stuckSince = t0
        local stuckJumped = false
        local handedOff = false
        while not done do
            if not State.running then State.currentPath = nil; return false end
            local now = tick()

            -- Lookahead handoff for intermediate waypoints: once we're
            -- close enough, break out early and let the outer loop fire
            -- MoveTo on the next waypoint. This keeps the humanoid in
            -- continuous motion instead of micro-stopping between
            -- waypoints (which looks like key-tapping jitter).
            if not isFinal then
                local d = (hrp.Position - wp.Position).Magnitude
                if d < lookahead then
                    handedOff = true
                    break
                end
            end

            if (not triedPanicJump) and (now - t0) > (CONFIG.WAYPOINT_TIMEOUT * 0.6) then
                triedPanicJump = true
                forceJump(hum)
            end
            if now - t0 > CONFIG.WAYPOINT_TIMEOUT then
                State.currentPath = nil
                return false
            end

            -- Stuck detection: if HRP hasn't moved > STUCK_DISTANCE within STUCK_WINDOW,
            -- try a jump; if still stuck, back up a few studs then abort so
            -- a fresh path can be computed from somewhere the pathfinder
            -- isn't jammed into a corner at.
            local curPos = hrp.Position
            if (curPos - stuckRef).Magnitude > (CONFIG.STUCK_DISTANCE or 1.5) then
                stuckRef    = curPos
                stuckSince  = now
                stuckJumped = false
            else
                local stuckDur = now - stuckSince
                if (not stuckJumped) and stuckDur > (CONFIG.STUCK_WINDOW or 1.2) then
                    stuckJumped = true
                    forceJump(hum)
                elseif stuckDur > ((CONFIG.STUCK_WINDOW or 1.2) + 0.5) then
                    -- Retreat: back up ~6 studs (and lean sideways randomly
                    -- so corner-geometry doesn't re-trap the same direction).
                    local look = hrp.CFrame.LookVector
                    local right = hrp.CFrame.RightVector
                    local sideways = (math.random() < 0.5 and 1 or -1) * 3
                    local retreatTo = hrp.Position
                                    - look * 6
                                    + right * sideways
                    pcall(function() hum:MoveTo(retreatTo) end)
                    task.wait(0.6)
                    State.currentPath = nil
                    return false
                end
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

        -- Final waypoint still requires an actual arrival so the
        -- collection-radius check can trigger. Intermediate waypoints
        -- handed off via lookahead don't need to "reach".
        if isFinal and not handedOff and not reached then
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
    setStatus("farming")
    while State.running do
        if not isCurrentInstance() then State.running = false; return end
        if not characterAlive() then
            setStatus("waiting to spawn")
            task.wait(0.5)
            continue
        end

        if CONFIG.LOBBY_SAFE_MODE and isInLobby() then
            setStatus("in lobby - waiting for round")
            task.wait(1.0)
            continue
        end

        -- Sync local counter to real in-game bag value
        local bagNow = readBagCount()
        if bagNow then
            State.ownCollects = bagNow
        end

        -- No round active? (bag UI only exists in-round) -> idle, don't scan
        if bagNow == nil then
            setStatus("waiting for round")
            State.coins = {}
            State.attemptedCoins = {}
            State._pathFails = 0
            State._pathFailsSince = nil
            State._consecPathFails = 0
            task.wait(1.0)
            continue
        end

        -- Victory banner up? Coins already despawned server-side; stop
        -- chasing them even though the bag UI is still up for a few more
        -- seconds. Treat the rest of this window as between-rounds.
        if isVictoryScreenUp() then
            setStatus("round over - waiting for next")
            State.coins = {}
            State.attemptedCoins = {}
            State.currentTarget = nil
            task.wait(0.5)
            continue
        end

        -- Just-entered-round grace: don't trigger path-fail respawn for 3s
        State._roundEnteredAt = State._roundEnteredAt or tick()
        if bagNow ~= nil and not State._wasInRound then
            State._roundEnteredAt = tick()
            State._skippedThisRound = false
        end
        State._wasInRound = (bagNow ~= nil)

        -- Auto-skip unwanted gamemodes (scan workspace child names)
        if CONFIG.SKIP_GAMEMODE_ENABLED and not State._skippedThisRound then
            local matched
            for _, child in ipairs(Workspace:GetChildren()) do
                local n = string.lower(child.Name)
                for _, pat in ipairs(CONFIG.SKIP_GAMEMODE_PATTERNS or {}) do
                    if pat ~= "" and string.find(n, string.lower(pat), 1, true) then
                        matched = child.Name; break
                    end
                end
                if matched then break end
            end
            if matched then
                setStatus("skipping gamemode: " .. matched)
                State._skippedThisRound = true
                local _c, humSkip = getCharacter()
                if humSkip then
                    pcall(function() humSkip.Health = 0 end)
                end
                task.wait(2.0)
                continue
            end
        end

        -- Round-end detection (coin list empty for N seconds)
        if #State.coins == 0 then
            State.emptyCoinsSince = State.emptyCoinsSince or tick()
            if tick() - State.emptyCoinsSince > (CONFIG.ROUND_END_EMPTY_SECONDS or 4) then
                State.pendingOwn = {}
            end
        else
            State.emptyCoinsSince = nil
        end

        -- Full bag: idle or auto-respawn
        if State.ownCollects >= (CONFIG.MAX_OWN_COLLECTS or 50) then
            if CONFIG.AUTO_RESPAWN_AT_CAP then
                setStatus("bag full - respawning")
                local _char, hum = getCharacter()
                if hum then
                    pcall(function() hum.Health = 0 end)
                    task.wait(2.0)
                end
                State.ownCollects = 0
                State.pendingOwn  = {}
                continue
            else
                setStatus(("bag full - %d/%d, idling"):format(
                    State.ownCollects, CONFIG.MAX_OWN_COLLECTS or 50))
                task.wait(1.0)
                continue
            end
        end

        local _, _, hrp = getCharacter()
        local myPos = hrp.Position

        if #State.coins == 0 then
            refreshCoins()
            if #State.coins == 0 then
                setStatus("no tokens found - idling")
                task.wait(CONFIG.IDLE_RESCAN)
                continue
            end
        end

        local target = nearestCoin(myPos)
        if not target then
            setStatus("looking for next token")
            refreshCoins()
            task.wait(CONFIG.IDLE_RESCAN)
            continue
        end

        State.currentTarget = target.instance
        -- Deliberately NOT calling markAttempted() here. The timed
        -- blacklist (set on failure/success below) is enough to stop us
        -- retrying a bad coin immediately. Marking every targeted coin
        -- as "attempted" used to cascade into permanent exclusion of
        -- every nearby coin whenever we got stuck in a bad position,
        -- causing the bot to walk past dozens of valid coins to reach
        -- a far-away unmarked one. markAttempted now only fires on
        -- confirmed collection (coin despawn).

        -- Direct-walk shortcut for very close targets: skip pathfinding entirely
        -- (pathfinder often detours around low furniture it could just walk/jump over).
        local directDist = (target.position - myPos).Magnitude
        if directDist < 12 then
            setStatus("going to next token")
            local _, humDirect, hrpDirect = getCharacter()
            if humDirect and hrpDirect then
                humDirect:MoveTo(target.position)
                local t0 = tick()
                local stuckRef = hrpDirect.Position
                local stuckSince = t0
                local reached = false
                while tick() - t0 < 2.5 do
                    if not State.running then break end
                    if not (target.instance and target.instance.Parent) then
                        dropCoin(target.instance)
                        reached = true; break
                    end
                    local cur = hrpDirect.Position
                    local closeEnough = (cur - target.position).Magnitude < (CONFIG.COLLECTION_RADIUS or 2.5)
                    -- Require line-of-sight so we don't "reach" a coin through a wall
                    local canSee = closeEnough and hasLineOfSight(
                        cur + Vector3.new(0, 2, 0),
                        target.position + Vector3.new(0, 1, 0))
                    if closeEnough and canSee then
                        State.pendingOwn[target.instance] = tick() + 5.0
                        -- Optimistic removal so we don't re-target the same coin
                        -- while the server's DescendantRemoving signal catches up.
                        dropCoin(target.instance)
                        blacklistCoin(target.instance, 2)
                        reached = true; break
                    end
                    if (cur - stuckRef).Magnitude > 1.0 then
                        stuckRef = cur; stuckSince = tick()
                    elseif tick() - stuckSince > 0.8 then
                        forceJump(humDirect)
                        stuckSince = tick() + 0.4
                    end
                    task.wait(0.05)
                end
                if reached then
                    State._consecPathFails = 0
                    task.wait(0.1)
                    continue
                end
            end
            -- Direct walk failed, fall through to pathfinding
        end

        setStatus("going to next token")

        local path = computePath(myPos, target.position)
        if not path then
            -- Track consecutive pathfind-failures across different
            -- targets. If a bunch fail in a row, the problem is almost
            -- certainly OUR position (stuck in geometry), not the
            -- coins. Stop cascade-blacklisting valid coins - just
            -- short-blacklist so we don't repick the same one, and
            -- after a few in a row, actively nudge the bot out of
            -- whatever geometry it's trapped in.
            State._consecPathFails = (State._consecPathFails or 0) + 1

            if State._consecPathFails >= 5 then
                -- Hard unstick: pathfinding has failed 5 times from
                -- here, so we're pinned against something. Jump and
                -- MoveTo a random point 10 studs away in a random
                -- direction. Changes our start position so the next
                -- computePath has a chance from somewhere different.
                setStatus("unsticking")
                local _, humStuck, hrpStuck = getCharacter()
                if humStuck and hrpStuck then
                    pcall(function() forceJump(humStuck) end)
                    local angle = math.random() * math.pi * 2
                    local dir = Vector3.new(math.cos(angle), 0, math.sin(angle))
                    local nudgeTo = hrpStuck.Position + dir * 10
                    pcall(function() humStuck:MoveTo(nudgeTo) end)
                    task.wait(1.2)
                end
                -- Clear nearby coin blacklists so the post-unstick
                -- retargeting isn't biased by the bogus blacklists we
                -- just set from a bad position.
                State.blacklist = {}
                State._consecPathFails = 0
            elseif State._consecPathFails >= 3 then
                -- Short blacklist (so this coin isn't the first thing
                -- we pick again on the very next tick) and a slightly
                -- longer settle wait. Don't 45s-blacklist a coin that
                -- might be perfectly reachable from a different spot.
                blacklistCoin(target.instance, 1.5)
                setStatus("looking for next token")
                task.wait(0.75)
            else
                blacklistCoin(target.instance, 5)
                setStatus("skipping unreachable token")
                task.wait(0.25)
            end
            continue
        else
            State._consecPathFails = 0
        end

        local coinStart   = tick()
        local targetInst  = target.instance
        local originalPos = target.position
        local collected   = false
        -- Abort callback: bail mid-walk on target-gone, drift, touch, or much-closer coin
        local abort = function()
            if not (targetInst and targetInst.Parent) then
                collected = true; return true
            end
            local primary = pickPrimary(targetInst)
            if not primary then
                collected = true; return true
            end
            if (primary.Position - originalPos).Magnitude > (CONFIG.COLLECTED_DRIFT_THRESHOLD or 3) then
                return true
            end
            local _, _, hrpNow = getCharacter()
            if not hrpNow then return false end
            local directDist = (primary.Position - hrpNow.Position).Magnitude
            if directDist < (CONFIG.COLLECTION_RADIUS or 5) then
                -- LOS check: a wall-separated coin is not actually reachable
                local canSee = hasLineOfSight(
                    hrpNow.Position + Vector3.new(0, 2, 0),
                    primary.Position + Vector3.new(0, 1, 0))
                if canSee then
                    State.pendingOwn[targetInst] = tick() + 5.0
                    collected = true; return true
                end
            end
            local curEff = effectiveDistance(hrpNow.Position, primary.Position)
            local nearest = nearestCoin(hrpNow.Position)
            if nearest and nearest.instance ~= targetInst then
                local newEff = effectiveDistance(hrpNow.Position, nearest.position)
                if newEff < curEff * 0.5 then
                    return true
                end
            end
            return false
        end
        local reached = walkPath(path, abort)
        local elapsed = tick() - coinStart

        if collected or reached then
            State.failureCount[targetInst] = nil
            State._consecPathFails = 0
            blacklistCoin(targetInst, CONFIG.JUST_COLLECTED_COOLDOWN or 1.2)
            table.insert(State.recentCollects, {
                pos     = originalPos,
                expires = tick() + 6.0,
            })
            State.pendingOwn[targetInst] = tick() + 2.0
            if (CONFIG.INTER_COIN_WAIT or 0) > 0 then
                task.wait(CONFIG.INTER_COIN_WAIT)
            end
        elseif elapsed > CONFIG.COIN_TIMEOUT then
            State.failureCount[targetInst] = nil
            blacklistCoin(targetInst)
            setStatus("token timed out, skipping")
        else
            local n = (State.failureCount[targetInst] or 0) + 1
            State.failureCount[targetInst] = n
            if n >= (CONFIG.MAX_FAIL_COUNT or 2) then
                blacklistCoin(targetInst, CONFIG.REPEAT_FAIL_COOLDOWN or 45)
                setStatus("skipping unreachable token")
                State.failureCount[targetInst] = nil
            else
                blacklistCoin(targetInst, CONFIG.FIRST_FAIL_COOLDOWN or 4)
                setStatus("looking for next token")
            end
        end

        State.currentTarget = nil
    end
    setStatus("stopped")
end

------------------------------------------------------------------------
-- ESP (coin boxes + path visualization via Drawing API)
------------------------------------------------------------------------
EspState = {
    enabled   = false,
    boxes     = {},
    showLabel = true,
    color     = Color3.fromRGB(255, 221, 51),
    maxDist   = 500,
    pathLines = {},
    pathViz   = true,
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
        if next(EspState.boxes) then
            clearAllEsp()
        end
        return
    end

    local cam = Workspace.CurrentCamera
    if not cam then return end
    local _, _, hrp = getCharacter()
    local myPos = hrp and hrp.Position or cam.CFrame.Position

    local live = {}
    for _, c in ipairs(State.coins) do
        if c.instance and c.instance.Parent then
            live[c.instance] = c
        end
    end

    for inst in pairs(EspState.boxes) do
        if not live[inst] then
            removeEspFor(inst)
        end
    end

    local driftThresh = CONFIG.COLLECTED_DRIFT_THRESHOLD or 3
    for inst, c in pairs(live) do
        local pos = coinPosition(inst) or c.position
        if pos then
            local dist  = (pos - myPos).Magnitude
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
                    local size = math.clamp(2200 / math.max(dist, 1), 14, 160)
                    box.square.Size     = Vector2.new(size, size)
                    box.square.Position = Vector2.new(screenPos.X - size/2, screenPos.Y - size/2)
                    box.square.Visible  = true

                    box.label.Text     = ("Token [%.0fm]"):format(dist)
                    box.label.Position = Vector2.new(screenPos.X, screenPos.Y - size/2 - 16)
                    box.label.Visible  = true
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
local Rayfield
local function loadRayfield()
    if Rayfield then return Rayfield end

    -- Tiny local fetch - httpFetch isn't defined yet at this file
    -- position and we only need two tries.
    local function tryGet(url)
        local ok, body = pcall(function() return game:HttpGet(url) end)
        if ok and type(body) == "string" and #body > 0 then return body end
        return nil
    end

    -- Defensive prep: every known Rayfield build (ours AND sirius.menu's)
    -- errors on Potassium with "RobloxGui is not a valid member of
    -- CoreGui". The failing access isn't in the visible Lua source -
    -- it's inside a LocalScript embedded in the rbxassetid asset
    -- Rayfield loads via game:GetObjects. We can't patch that from
    -- here, so we make the access succeed instead: create a dummy
    -- Folder named "RobloxGui" parented to CoreGui before loading.
    -- Then any CoreGui.RobloxGui direct access resolves to our stub.
    local function ensureFakeRobloxGui()
        local ok, CoreGui = pcall(function()
            return game:GetService("CoreGui")
        end)
        if not ok or not CoreGui then return end
        local existing = CoreGui:FindFirstChild("RobloxGui")
        if existing then return end
        pcall(function()
            local stub = Instance.new("Folder")
            stub.Name = "RobloxGui"
            stub.Parent = CoreGui
        end)
    end

    -- Also force the gethui branch in Rayfield: define a global
    -- gethui if the executor didn't. Rayfield prefers gethui over
    -- any CoreGui path, so this sidesteps the broken branches entirely.
    local function ensureGethui()
        if type(_G.gethui) == "function" then return end
        if type(rawget(getfenv(0), "gethui")) == "function" then return end
        local fakeGethui = function()
            local ok, cg = pcall(function()
                return game:GetService("CoreGui")
            end)
            if ok then return cg end
            return game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
        end
        pcall(function() getfenv(0).gethui = fakeGethui end)
        pcall(function() _G.gethui = fakeGethui end)
    end

    ensureFakeRobloxGui()
    ensureGethui()

    -- Secondary belt-and-braces patch on the Lua body: neutralize
    -- the fallback FindFirstChild branches so Rayfield can't take
    -- them even if gethui injection fails.
    local function patchBody(body)
        if type(body) ~= "string" then return body end
        body = body:gsub(
            'CoreGui:FindFirstChild%("RobloxGui"%)',
            "nil"
        )
        return body
    end

    -- Cache-buster for the HTTP sources. Without it Potassium's HTTP
    -- cache can serve a stale Rayfield from a previous session.
    local cb = "?t=" .. tostring(tick())

    -- Source order:
    -- 1. On-disk cache if the executor exposes readfile/isfile
    -- 2. Our own hosted copy (known-good FindFirstChild version)
    -- 3. roproxy mirror of same
    -- 4. sirius.menu CDN (last-resort)
    local sources = {
        { kind = "disk",  path = "mm2 auto token collector/Rayfield.lua" },
        { kind = "http",  url  = "https://raw.githubusercontent.com/zZzWhitePanda/Scripts/main/Rayfield.lua" .. cb },
        { kind = "http",  url  = "https://raw.githubusercontent.com.roproxy.com/zZzWhitePanda/Scripts/main/Rayfield.lua" .. cb },
        { kind = "http",  url  = "https://sirius.menu/rayfield" },
    }

    for _, src in ipairs(sources) do
        local body
        if src.kind == "disk" then
            if typeof(readfile) == "function" and typeof(isfile) == "function"
               and isfile(src.path) then
                local ok, data = pcall(function() return readfile(src.path) end)
                if ok then body = data end
            end
        else
            body = tryGet(src.url)
        end
        if body and #body > 100 then
            body = patchBody(body)
            local ok, mod = pcall(function() return loadstring(body)() end)
            if ok and mod then
                log("Rayfield loaded from " ..
                    (src.kind == "disk" and src.path or src.url:sub(1, 60)))
                Rayfield = mod
                return Rayfield
            end
            warnf("Rayfield load failed from "
                .. (src.kind == "disk" and src.path or src.url)
                .. ": " .. tostring(mod):sub(1, 120))
        end
    end
    warnf("Rayfield failed to load from all sources")
    return nil
end

local GuiRefs = {}

------------------------------------------------------------------------
-- Player ESP (murderer / sheriff / all)
------------------------------------------------------------------------
local PlayerEsp = {
    mode     = "off",   -- "off" | "ms" | "all"
    useNames = true,
}

local function clearPlayerEsp()
    local gui = LocalPlayer:FindFirstChild("PlayerGui")
    if not gui then return end
    for _, v in ipairs(gui:GetChildren()) do
        if v.Name == "mm2_tracker" and v:IsA("BillboardGui") then
            v:Destroy()
        end
    end
end

local function makeTracker(head, label, r, g, b)
    if not head or not head.Parent then return end
    local gui = LocalPlayer:FindFirstChild("PlayerGui")
    if not gui then return end
    local bb = Instance.new("BillboardGui")
    bb.Name = "mm2_tracker"
    bb.Adornee = head
    bb.AlwaysOnTop = true
    bb.Size = UDim2.new(0, 5, 0, 5)
    bb.StudsOffset = Vector3.new(0, 1, 0)
    bb.ExtentsOffset = Vector3.new(0, 1, 0)
    local frame = Instance.new("Frame", bb)
    frame.BackgroundColor3 = Color3.new(r, g, b)
    frame.BackgroundTransparency = 0.3
    frame.Size = UDim2.new(1, 0, 1, 0)
    frame.BorderSizePixel = 0
    local txt = Instance.new("TextLabel", bb)
    txt.BackgroundTransparency = 1
    txt.Position = UDim2.new(0, 0, 0, -35)
    txt.Size = UDim2.new(1, 0, 10, 0)
    txt.Text = label or "?"
    txt.Font = Enum.Font.ArialBold
    txt.TextSize = 14
    txt.TextColor3 = Color3.new(r, g, b)
    txt.TextStrokeTransparency = 0.5
    bb.Parent = gui
end

local function roleOf(plr)
    local char = plr.Character
    local bp   = plr:FindFirstChildOfClass("Backpack")
    local function has(name, holder)
        if not holder then return false end
        for _, c in ipairs(holder:GetChildren()) do
            if c.Name == name then return true end
        end
        return false
    end
    if has("Knife", char) or has("Knife", bp) then return "murderer" end
    if has("Gun", char) or has("Gun", bp) or has("Revolver", char) or has("Revolver", bp) then
        return "sheriff"
    end
    return "innocent"
end

local function refreshPlayerEsp()
    clearPlayerEsp()
    if PlayerEsp.mode == "off" then return end
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= LocalPlayer and p.Character then
            local head = p.Character:FindFirstChild("Head")
            if head then
                local role = roleOf(p)
                local label = PlayerEsp.useNames and p.Name or
                    (role == "murderer" and "Murderer"
                     or role == "sheriff" and "Sheriff"
                     or "Innocent")
                if PlayerEsp.mode == "ms" then
                    if role == "murderer" then
                        makeTracker(head, label, 1, 0, 0)
                    elseif role == "sheriff" then
                        makeTracker(head, label, 0, 0.4, 1)
                    end
                elseif PlayerEsp.mode == "all" then
                    if role == "murderer" then
                        makeTracker(head, label, 1, 0, 0)
                    elseif role == "sheriff" then
                        makeTracker(head, label, 0, 0.4, 1)
                    else
                        makeTracker(head, label, 0, 1, 0)
                    end
                end
            end
        end
    end
end

------------------------------------------------------------------------
-- Noclip
------------------------------------------------------------------------
local NoclipState = { enabled = false }

task.spawn(function()
    while true do
        if not isCurrentInstance() then return end
        if NoclipState.enabled then
            local char = LocalPlayer.Character
            if char then
                for _, part in ipairs(char:GetDescendants()) do
                    if part:IsA("BasePart") and part.CanCollide then
                        pcall(function() part.CanCollide = false end)
                    end
                end
            end
        end
        RunService.Stepped:Wait()
    end
end)

------------------------------------------------------------------------
-- Walkspeed / JumpPower
------------------------------------------------------------------------
local Movement = { walkSpeed = 16, jumpPower = 50 }

local function applyMovement()
    local char = LocalPlayer.Character
    if not char then return end
    local hum = char:FindFirstChildOfClass("Humanoid")
    if not hum then return end
    pcall(function() hum.WalkSpeed  = Movement.walkSpeed end)
    pcall(function() hum.JumpPower  = Movement.jumpPower end)
    -- Climbing stays enabled - some maps (e.g. sewer exits) have real
    -- ladders that must be climbed. The watchdog below handles the
    -- truss-cling case by checking vertical movement, not by banning
    -- climbing outright.
end

LocalPlayer.CharacterAdded:Connect(function()
    task.wait(0.5)
    applyMovement()
    State._pathFails = 0
    State._pathFailsSince = nil
    State._roundEnteredAt = tick()
end)

-- Apply to current character immediately too (script just loaded)
task.spawn(function()
    task.wait(0.3)
    applyMovement()
end)

-- Climbing-stuck watchdog: real ladders are fine (vertical position
-- keeps changing). Truss-cling cases sit in Climbing state without
-- actually moving up or down - only those get kicked off.
task.spawn(function()
    local climbStartY, climbStartT = nil, nil
    while true do
        task.wait(0.4)
        if not isCurrentInstance() then return end
        local char = LocalPlayer.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        local hrp = char and char:FindFirstChild("HumanoidRootPart")
        if hum and hrp then
            if hum:GetState() == Enum.HumanoidStateType.Climbing then
                if not climbStartT then
                    climbStartT = tick()
                    climbStartY = hrp.Position.Y
                else
                    local elapsed = tick() - climbStartT
                    local dy = math.abs(hrp.Position.Y - climbStartY)
                    -- If we've been in climb state 2s+ but moved < 2 studs
                    -- vertically, we're clinging to a truss, not climbing.
                    if elapsed > 2 and dy < 2 then
                        pcall(function()
                            hum:ChangeState(Enum.HumanoidStateType.GettingUp)
                            hum.Jump = true
                        end)
                        climbStartT, climbStartY = nil, nil
                    elseif dy >= 2 then
                        -- Real climb in progress, reset the window
                        climbStartT = tick()
                        climbStartY = hrp.Position.Y
                    end
                end
            else
                climbStartT, climbStartY = nil, nil
            end
        end
    end
end)

------------------------------------------------------------------------
-- Anti-AFK
------------------------------------------------------------------------
local AntiAfk = { enabled = false }
local VirtualUser = game:GetService("VirtualUser")

State.connections.idled = LocalPlayer.Idled:Connect(function()
    if not AntiAfk.enabled then return end
    pcall(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new(0, 0))
    end)
end)

task.spawn(function()
    while true do
        task.wait(15)
        if not isCurrentInstance() then return end
        if AntiAfk.enabled then
            pcall(function()
                VirtualUser:CaptureController()
                VirtualUser:MouseMove(Vector2.new(math.random(-10, 10), math.random(-10, 10)))
            end)
        end
    end
end)

------------------------------------------------------------------------
-- Server hopping
------------------------------------------------------------------------
local TeleportService = game:GetService("TeleportService")
local HttpService     = game:GetService("HttpService")

local ServerHop = {
    autoEnabled  = false,
    threshold    = 8,
    hopAlone     = false,
    hopping      = false,
}

local LOADSTRING_SRC = [[loadstring(game:HttpGet("https://raw.githubusercontent.com/zZzWhitePanda/Scripts/main/MM2.lua?t="..tick()))()]]

local function queueReinject()
    local qot = (syn and syn.queue_on_teleport)
             or queue_on_teleport
             or (fluxus and fluxus.queue_on_teleport)
             or queueonteleport
    if qot then
        pcall(function() qot(LOADSTRING_SRC) end)
    end
end

-- HTTP fetch. Stages ordered by what actually survives rate-limits and
-- WAFs: game:HttpGet on roproxy wins almost always (no custom headers
-- means no 403 from the proxy, and roproxy has no per-user rate limit).
local function httpFetch(url)
    local proxyUrl = url:gsub("games%.roblox%.com", "games.roproxy.com")
    local errs = {}

    -- Stage 1: game:HttpGet on roproxy (primary - vanilla headers, no RL).
    local ok1, body1 = pcall(function() return game:HttpGet(proxyUrl) end)
    if ok1 and type(body1) == "string" and #body1 > 0 then return body1 end
    errs[#errs+1] = ("proxy-get: %s"):format(tostring(body1):sub(1, 60))

    local nativeReq = (syn and syn.request)
                   or (http and http.request)
                   or (fluxus and fluxus.request)
                   or http_request
                   or request

    -- Stage 2: game:HttpGet on original Roblox endpoint.
    local ok2, body2 = pcall(function() return game:HttpGet(url) end)
    if ok2 and type(body2) == "string" and #body2 > 0 then return body2 end
    errs[#errs+1] = ("rblx-get: %s"):format(tostring(body2):sub(1, 60))

    -- Stage 3: native request on original endpoint (sees 429 body too).
    if nativeReq then
        local ok3, res3 = pcall(function()
            return nativeReq({ Url = url, Method = "GET" })
        end)
        if ok3 and res3 and res3.StatusCode == 200 and res3.Body then
            return res3.Body
        end
        if ok3 and res3 then
            errs[#errs+1] = ("rblx-native %s"):format(tostring(res3.StatusCode))
        end
    end

    return nil, table.concat(errs, " | ")
end

-- Server picker: fetch pages ordered ascending by player count and
-- return the first server with ANY open seat. Exactly the model LO
-- prefers - no min slider, no ceilings, no tier logic.
local function findEmptiestServer()
    local baseUrl = "https://games.roblox.com/v1/games/"
        .. game.PlaceId .. "/servers/Public?sortOrder=Asc&limit=100"

    local cursor
    for page = 1, 10 do
        local full = baseUrl .. (cursor and ("&cursor=" .. cursor) or "")
        local body, ferr = httpFetch(full)
        if not body then
            log(("Server hop: fetch failed p%d: %s"):format(
                page, tostring(ferr):sub(1, 160)))
            return nil
        end
        local ok, decoded = pcall(function()
            return HttpService:JSONDecode(body)
        end)
        if not ok or not decoded or not decoded.data then
            log(("Server hop: bad JSON p%d: %s"):format(page, body:sub(1, 120)))
            return nil
        end
        for _, s in ipairs(decoded.data) do
            if s.id ~= game.JobId and s.playing and s.maxPlayers
               and s.playing < s.maxPlayers then
                log(("Server hop: picked %s (%d/%d players)"):format(
                    s.id, s.playing, s.maxPlayers))
                return s
            end
        end
        cursor = decoded.nextPageCursor
        if not cursor then break end
        task.wait(0.1)
    end
    log("Server hop: no server with room found; staying put")
    return nil
end

local function hopServer()
    if ServerHop.hopping then return end
    ServerHop.hopping = true
    log("Server hop: finding emptiest server...")
    local target = findEmptiestServer()
    if not target then
        log("Server hop: no server found")
        ServerHop.hopping = false
        return
    end
    log(("Server hop: teleporting to %s (%d/%d players)"):format(
        target.id, target.playing, target.maxPlayers))
    queueReinject()
    pcall(function()
        TeleportService:TeleportToPlaceInstance(game.PlaceId, target.id, LocalPlayer)
    end)
end

-- Auto-hop watcher: check player count every 5s
task.spawn(function()
    while true do
        task.wait(5)
        if not isCurrentInstance() then return end
        if ServerHop.hopping then continue end
        local n = #Players:GetPlayers()
        -- Alone-in-server hop (no game to play with 1 player)
        if ServerHop.hopAlone and n <= 1 then
            log("Auto-hop triggered: alone in server")
            hopServer()
        -- Threshold hop (too many players)
        elseif ServerHop.autoEnabled and n >= ServerHop.threshold then
            log(("Auto-hop triggered: %d players >= %d threshold"):format(n, ServerHop.threshold))
            hopServer()
        end
    end
end)

local function pollRoundAndCoins()
    local bag
    pcall(function() bag = readBagCount() end)

    -- Round signal: bag labels only exist while a round is active
    local nowInRound = (bag ~= nil)
    if nowInRound and not State.inRound then
        State.inRound = true
        State.roundsPlayed = (State.roundsPlayed or 0) + 1
        State.lastBagCount = bag
    elseif (not nowInRound) and State.inRound then
        State.inRound = false
        State.lastBagCount = nil
    end

    -- Live total-coins via bag delta (never decrements)
    if bag then
        local last = State.lastBagCount
        if last and bag > last then
            State.totalCoins = (State.totalCoins or 0) + (bag - last)
        end
        State.lastBagCount = bag
    end
end

local function updateGuiStatus()
    pcall(function()
        local bag = readBagCount()

        if GuiRefs.statusLabel then
            GuiRefs.statusLabel:Set(("Status: %s"):format(State.lastStatus))
        end
        if GuiRefs.coinsLabel then
            GuiRefs.coinsLabel:Set(("Coins known: %d"):format(#State.coins))
        end

        if GuiRefs.statRuntime then
            local run = getTotalRunTime()
            local coins  = State.totalCoins or 0
            local rate   = run > 0 and (coins / (run / 60)) or 0

            GuiRefs.statRuntime:Set(("Auto-Collect uptime: %s%s"):format(
                formatDuration(run),
                State.runStartedAt and "" or "  (paused)"))
            GuiRefs.statCoins:Set(("Total coins: %d"):format(coins))
            GuiRefs.statRounds:Set(("Rounds played: %d"):format(State.roundsPlayed or 0))
            GuiRefs.statRate:Set(("Coins/min: %.1f"):format(rate))
            GuiRefs.statBag:Set(("Bag this round: %s / %d%s"):format(
                tostring(bag or "?"),
                CONFIG.MAX_OWN_COLLECTS or 50,
                State.hasElite and " (Elite)" or ""))
            GuiRefs.statElite:Set(("Elite: %s"):format(State.hasElite and "yes" or "no"))
            GuiRefs.statRoundState:Set(("In round: %s"):format(State.inRound and "yes" or "no"))
        end
    end)
end

local function buildGui()
    local rf = loadRayfield()
    if not rf then
        warnf("GUI disabled - Rayfield unavailable")
        return
    end

    local Window = rf:CreateWindow({
        Name              = "MM2 Legit Auto Farm",
        LoadingTitle      = "MM2 Legit Auto Farm",
        LoadingSubtitle   = "by zZzPanda",
        ConfigurationSaving = {
            Enabled      = true,
            FolderName   = "MM2LegitAutoFarm",
            FileName     = "Config",
        },
        KeySystem         = false,
        Discord           = { Enabled = false },
    })

    local Main = Window:CreateTab("Farm", 4483362458)

    local function safeNotify(args)
        pcall(function() rf:Notify(args) end)
    end

    GuiRefs.statusLabel = Main:CreateLabel("Status: idle")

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
        Name = "Token ESP",
        CurrentValue = false,
        Flag = "ESP",
        Callback = function(v)
            EspState.enabled = v
            if not v then clearAllEsp() end
            if v and #State.coins == 0 then
                State.mapRoot = findMapRoot()
                refreshCoins()
            end
        end,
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

    Main:CreateToggle({
        Name = "Auto respawn at full bag",
        CurrentValue = CONFIG.AUTO_RESPAWN_AT_CAP,
        Flag = "AutoRespawnCap",
        Callback = function(v) CONFIG.AUTO_RESPAWN_AT_CAP = v end,
    })

    Main:CreateToggle({
        Name = "Auto skip 6v6 gamemode",
        CurrentValue = CONFIG.SKIP_GAMEMODE_ENABLED,
        Flag = "SkipGamemode",
        Callback = function(v) CONFIG.SKIP_GAMEMODE_ENABLED = v end,
    })

    local Stats = Window:CreateTab("Stats", 4483362458)

    GuiRefs.statRuntime     = Stats:CreateLabel("Auto-Collect uptime: 00:00  (paused)")
    GuiRefs.statCoins       = Stats:CreateLabel("Total coins: 0")
    GuiRefs.statRounds      = Stats:CreateLabel("Rounds played: 0")
    GuiRefs.statRate        = Stats:CreateLabel("Coins/min: 0.0")
    GuiRefs.statBag         = Stats:CreateLabel("Bag this round: ? / 50")
    GuiRefs.statElite       = Stats:CreateLabel("Elite: unknown")
    GuiRefs.statRoundState  = Stats:CreateLabel("In round: no")

    Stats:CreateButton({
        Name = "Reset stats",
        Callback = function()
            State.totalRunTime = 0
            State.runStartedAt = State.running and tick() or nil
            State.totalCoins   = 0
            State.roundsPlayed = 0
            State.sessionStart = tick()
            safeNotify({ Title = "Stats", Content = "Reset", Duration = 2 })
        end,
    })

    local Players_ = Window:CreateTab("Players", 4483362458)

    Players_:CreateToggle({
        Name = "Murderer / Sheriff ESP",
        CurrentValue = false,
        Flag = "MSEsp",
        Callback = function(v)
            if v then
                PlayerEsp.mode = "ms"
                refreshPlayerEsp()
            elseif PlayerEsp.mode == "ms" then
                PlayerEsp.mode = "off"
                clearPlayerEsp()
            end
        end,
    })
    Players_:CreateToggle({
        Name = "All Players ESP",
        CurrentValue = false,
        Flag = "AllEsp",
        Callback = function(v)
            if v then
                PlayerEsp.mode = "all"
                refreshPlayerEsp()
            elseif PlayerEsp.mode == "all" then
                PlayerEsp.mode = "off"
                clearPlayerEsp()
            end
        end,
    })
    Players_:CreateToggle({
        Name = "Show real usernames",
        CurrentValue = true,
        Flag = "EspNames",
        Callback = function(v)
            PlayerEsp.useNames = v
            if PlayerEsp.mode ~= "off" then refreshPlayerEsp() end
        end,
    })
    Players_:CreateButton({
        Name = "Refresh player ESP",
        Callback = function()
            pcall(refreshPlayerEsp)
            safeNotify({ Title = "ESP", Content = "Refreshed", Duration = 2 })
        end,
    })

    local Move = Window:CreateTab("Movement", 4483362458)

    Move:CreateToggle({
        Name = "Noclip (walk through walls)",
        CurrentValue = false,
        Flag = "Noclip",
        Callback = function(v) NoclipState.enabled = v end,
    })
    Move:CreateToggle({
        Name = "Anti-AFK (stay in server)",
        CurrentValue = false,
        Flag = "AntiAfk",
        Callback = function(v) AntiAfk.enabled = v end,
    })
    Move:CreateSlider({
        Name = "Walk speed",
        Range = { 16, 150 },
        Increment = 1,
        Suffix = "",
        CurrentValue = Movement.walkSpeed,
        Flag = "WalkSpeed",
        Callback = function(v)
            Movement.walkSpeed = v
            applyMovement()
        end,
    })
    Move:CreateSlider({
        Name = "Jump power",
        Range = { 50, 300 },
        Increment = 5,
        Suffix = "",
        CurrentValue = Movement.jumpPower,
        Flag = "JumpPower",
        Callback = function(v)
            Movement.jumpPower = v
            applyMovement()
        end,
    })
    Move:CreateButton({
        Name = "Reset to default (16 / 50)",
        Callback = function()
            Movement.walkSpeed = 16
            Movement.jumpPower = 50
            applyMovement()
            safeNotify({ Title = "Movement", Content = "Reset", Duration = 2 })
        end,
    })

    local Server = Window:CreateTab("Server", 4483362458)

    Server:CreateButton({
        Name = "Hop to emptiest server now",
        Callback = function()
            safeNotify({ Title = "Server Hop", Content = "Finding server...", Duration = 2 })
            task.spawn(hopServer)
        end,
    })
    Server:CreateToggle({
        Name = "Auto-hop at player threshold",
        CurrentValue = false,
        Flag = "AutoHop",
        Callback = function(v)
            ServerHop.autoEnabled = v
            ServerHop.hopAlone = v
        end,
    })
    Server:CreateSlider({
        Name = "Hop when players >=",
        Range = { 2, 12 },
        Increment = 1,
        Suffix = " players",
        CurrentValue = ServerHop.threshold,
        Flag = "HopThreshold",
        Callback = function(v) ServerHop.threshold = v end,
    })
    local Debug = Window:CreateTab("Debug", 4483362458)

    Debug:CreateLabel("Script version: " .. SCRIPT_VERSION)
    GuiRefs.coinsLabel  = Debug:CreateLabel("Coins known: 0")

    Debug:CreateButton({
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
        Name = "Waypoint lookahead (smoothness)",
        Range = { 0, 10 },
        Increment = 0.5,
        Suffix = " studs",
        CurrentValue = CONFIG.WAYPOINT_LOOKAHEAD,
        Flag = "WPLook",
        Callback = function(v) CONFIG.WAYPOINT_LOOKAHEAD = v end,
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
    Debug:CreateButton({
        Name = "Eject script (full uninstall)",
        Callback = function()
            safeNotify({ Title = "Eject", Content = "Shutting down...", Duration = 2 })
            task.spawn(function()
                task.wait(0.2)
                if _G.MM2AutoToken_Cleanup then
                    pcall(_G.MM2AutoToken_Cleanup)
                end
                -- Belt-and-braces: nuke stale Rayfield windows and null
                -- the instance token in case cleanup missed something.
                pcall(killStrayGuis)
                _G.MM2AutoToken_Instance = nil
                _G.MM2AutoToken_Cleanup = nil
                _G.AutoWalk = nil
            end)
        end,
    })

    GuiRefs.window = Window
    GuiRefs.rayfield = rf
    log("Rayfield window created")

    -- Load saved config (toggles, sliders restore automatically via Flag names).
    -- Delay longer than 0.2s so Rayfield finishes laying tabs out first;
    -- firing callbacks mid-build left the Farm tab blank until manually clicked.
    task.wait(1.0)
    pcall(function()
        if rf.LoadConfiguration then rf:LoadConfiguration() end
    end)
    -- Rayfield fires each Flag's Callback via task.spawn inside Set during
    -- LoadConfiguration, which is async. Wait for those to settle, then
    -- hydrate one more time with the now-updated CurrentValue so any
    -- internal state (Movement.walkSpeed, CONFIG sliders, etc.) that
    -- missed the async callback lands on the saved value.
    task.wait(0.6)
    pcall(function()
        if not rf.Flags then return end
        for _, flag in pairs(rf.Flags) do
            if type(flag) == "table" and type(flag.Callback) == "function"
               and flag.CurrentValue ~= nil then
                pcall(flag.Callback, flag.CurrentValue)
            end
        end
    end)
end

------------------------------------------------------------------------
-- Control surface
------------------------------------------------------------------------
function hookCoinRemoval()
    if State.connections.coinRemoved then
        State.connections.coinRemoved:Disconnect()
    end
    local hookTarget = CONFIG.GLOBAL_COIN_SCAN and Workspace or State.mapRoot
    if not hookTarget then return end
    State.connections.coinRemoved = hookTarget.DescendantRemoving:Connect(function(inst)
        State.failureCount[inst] = nil
        if State.attemptedCoins then State.attemptedCoins[inst] = nil end
        -- Ownership detect: pending-own (primary) or 7-stud proximity (fallback)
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
    State.runStartedAt = tick()
    State.mapRoot = findMapRoot()
    refreshCoins()
    hookCoinRemoval()
    task.spawn(mainLoop)
    log("started")
end

function AutoWalk.stop()
    State.running = false
    if State.runStartedAt then
        State.totalRunTime = (State.totalRunTime or 0) + (tick() - State.runStartedAt)
        State.runStartedAt = nil
    end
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
    if not isCurrentInstance() then return end
    updateEsp()
    updatePathViz()
end)

State.connections.heartbeat = RunService.Heartbeat:Connect(function()
    if not isCurrentInstance() then return end
    local now = tick()
    State._lastGuiTick = State._lastGuiTick or 0
    State._lastRescan  = State._lastRescan  or 0
    State._lastRoundPoll = State._lastRoundPoll or 0
    if now - State._lastRoundPoll > 0.5 then
        State._lastRoundPoll = now
        pcall(pollRoundAndCoins)
    end
    if now - State._lastGuiTick > 0.25 then
        State._lastGuiTick = now
        updateGuiStatus()
    end
    if (EspState.enabled or State.running)
       and now - State._lastRescan > (CONFIG.AUTO_RESCAN_INTERVAL or 3) then
        State._lastRescan = now
        pcall(refreshCoins)
    end
    State._lastPlayerEsp = State._lastPlayerEsp or 0
    if PlayerEsp.mode ~= "off" and now - State._lastPlayerEsp > 1.0 then
        State._lastPlayerEsp = now
        pcall(refreshPlayerEsp)
    end
end)

task.spawn(function()
    -- Double-inject race window: two inject sources (auto-exec on
    -- game-load + queue_on_teleport from server-hop) can fire in
    -- parallel. Both scripts set their own token at the top of the
    -- file within microseconds of each other. Without a settle wait
    -- here, both scripts can pass the isCurrentInstance() check below
    -- before either has had a chance to overwrite the other's token,
    -- and both end up building GUIs. The wait gives whichever script
    -- sets its token last a chance to actually win.
    task.wait(0.4)
    if not isCurrentInstance() then
        log("double-inject detected, this copy aborting build")
        return
    end
    -- Late sweep: kill any stray Rayfield that appeared between startup
    -- and now (e.g. a slower parallel inject's CDN load finally landed).
    killStrayGuis()
    if not isCurrentInstance() then return end
    local ok, err = pcall(buildGui)
    if not ok then warnf("buildGui error:", err) end
end)

------------------------------------------------------------------------
-- Cleanup (registered on _G so re-run can tear the old instance down)
------------------------------------------------------------------------
-- Only register cleanup / expose the API if we're actually the current
-- instance by now. In a double-inject race the losing copy would
-- otherwise overwrite the winner's _G entries here (last write wins in
-- a sync-code race), which caused Eject on the winner's GUI to run
-- the loser's cleanup - effectively doing nothing useful while leaving
-- the winner's connections alive.
if not isCurrentInstance() then
    log("double-inject detected, this copy not registering cleanup")
    return
end

_G.MM2AutoToken_Cleanup = function()
    State.running = false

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

    for inst in pairs(EspState.boxes) do
        local box = EspState.boxes[inst]
        if box then
            pcall(function() if box.square then box.square:Remove() end end)
            pcall(function() if box.label  then box.label:Remove()  end end)
        end
    end
    EspState.boxes = {}

    for _, ln in ipairs(EspState.pathLines) do
        pcall(function() ln:Remove() end)
    end
    EspState.pathLines = {}

    pcall(clearPlayerEsp)
    NoclipState.enabled = false

    if GuiRefs.rayfield then
        pcall(function()
            if GuiRefs.rayfield.Destroy then
                GuiRefs.rayfield:Destroy()
            end
        end)
    end
    -- Use the same aggressive stray-wipe we run at startup so any
    -- duplicate Rayfield window (race from double-inject) actually dies.
    pcall(killStrayGuis)

    _G.AutoWalk = nil
    _G.MM2AutoToken_Instance = nil  -- any surviving loops will self-exit
    print("[AutoWalk] previous instance cleaned up")
end

log("loaded - press RightShift to toggle, use the GUI, or run _G.AutoWalk.probe()")
