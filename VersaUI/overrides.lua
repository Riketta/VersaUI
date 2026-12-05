-- Override engine: applies VersaUI's own layout/scale/cosmetic overrides on
-- top of the default UI using legal surfaces only:
--   * read-only frame APIs and Edit Mode data,
--   * post-hooks on frame instances (never mixin tables) for Blizzard-managed
--     anchors, with idempotent capture-based applies as the fallback path,
--   * guarded SetPoint/SetScale out of combat (deferred on PLAYER_REGEN_ENABLED).
-- Nothing here writes to Blizzard state that Edit Mode persists; all values
-- live in VersaUI's own SavedVariables.

local VersaUI = VersaUI or {}
local Overrides = {}
VersaUI.overrides = Overrides

Overrides.FEATURES = { "tot", "focusTot", "targetCastBar", "focusCastBar", "targetLevel", "focusLevel", "petCastBar" }

--- One captured Blizzard anchor/scale pair, used as the base for deltas and
--- scale multipliers.
---@class VersaUICapturedAnchor
---@field point string
---@field relativeTo any|nil
---@field relativePoint string
---@field x number
---@field y number
---@field scale number|nil

--- The three regions making up a unit frame's level display: the background
--- circle, the level number and the high-level icon shown instead of it.
--- Blizzard renders them as one visual unit, so VersaUI treats them as a pair.
---@class VersaUILevelPair
---@field circle any|nil
---@field text any|nil
---@field highLevelTexture any|nil

--- The pre-VersaUI camera speeds, captured on first apply so disabling can
--- restore exactly what the user had.
---@class VersaUIMouseSpeedCapture
---@field yaw number
---@field pitch number

--- One captured pre-VersaUI bar appearance (fill element + atlas + tint), so
--- disabling the bar-texture override restores exactly what Blizzard had.
---@class VersaUICapturedBarTexture
---@field fill any|nil the original fill texture element; reset re-assigns it, keeping its OnLoad mask
---@field atlas string|nil
---@field r number|nil
---@field g number|nil
---@field b number|nil

local db = nil ---@type VersaUIOverridesConfig|nil
local guard = nil ---@type VersaUIGuard|nil
local capturedAnchors = {} ---@type table<string, VersaUICapturedAnchor>
--- Set while we ask Blizzard to anchor an unanchored spell bar purely to
--- capture its base; the SetPoint hook must not re-apply on that call.
local forcedBaseCapture = {} ---@type table<string, boolean>
--- Set while we ourselves re-point a spell bar; our own SetPoint would
--- otherwise re-trigger the SetPoint post-hook. Plain set/clear is enough:
--- the guarded region is two engine calls with clean, cached arguments.
local suppressSetPointHook = false ---@type boolean

-- === Pure helpers (spec-covered) ===

--- Anchor point for a re-applied action bar grid, mirroring Blizzard's rule
--- (ActionBar.lua:UpdateGridLayout).
---@param state {addButtonsToLeft: boolean|nil, addButtonsToTop: boolean|nil, addButtonsToRight: boolean|nil}
---@return string
function Overrides.ResolvePaddingAnchor(state)
    if state.addButtonsToLeft then
        return "LEFT"
    elseif state.addButtonsToTop then
        if state.addButtonsToRight then
            return "BOTTOMLEFT"
        end
        return "BOTTOMRIGHT"
    end
    if state.addButtonsToRight then
        return "TOPLEFT"
    end
    return "TOPRIGHT"
end

-- === Frame resolution ===

--- Frames the game creates by name at runtime (unit frames, spell bars) are
--- not declared globals; this keeps the strict type gate clean.
---@param name string
---@return any
local function GlobalFrame(name)
    return _G[name]
end

---@param id string
---@return any frame, any ownerFrame
local function ResolveFrame(id)
    if id == "tot" then
        return GlobalFrame("TargetFrameToT"), TargetFrame
    elseif id == "focusTot" then
        return GlobalFrame("FocusFrameToT"), FocusFrame
    elseif id == "targetCastBar" then
        return GlobalFrame("TargetFrameSpellBar"), TargetFrame
    elseif id == "focusCastBar" then
        return GlobalFrame("FocusFrameSpellBar"), FocusFrame
    elseif id == "petCastBar" then
        return GlobalFrame("PetCastingBarFrame"), UIParent
    end
    return nil, nil
end

---@param id string
---@return VersaUIFrameOverrideSettings|nil
local function GetFrameSettings(id)
    if db == nil then
        return nil
    end
    if id == "tot" then
        return db.tot
    elseif id == "focusTot" then
        return db.focusTot
    elseif id == "targetCastBar" then
        return db.targetCastBar
    elseif id == "focusCastBar" then
        return db.focusCastBar
    elseif id == "targetLevel" then
        return db.targetLevel
    elseif id == "focusLevel" then
        return db.focusLevel
    elseif id == "petCastBar" then
        return db.petCastBar
    end
    return nil
end

-- === Apply helpers ===

--- True when the engine handed us a secret placeholder instead of a real
--- value. Secure-managed layout state (e.g. a spell bar currently anchored to
--- its aura container) is returned as secret values to tainted code, and even
--- comparing one errors - so every layout read must be screened before use.
---@param value any
---@return boolean
local function IsSecret(value)
    return issecretvalue ~= nil and issecretvalue(value) == true
end

--- Remembers the Blizzard-set anchor of a frame before we touch it. Anchors
--- reset at every login/load, so the capture is always the game's own value.
--- Secret-safe: when the engine hides the layout (see IsSecret), nothing is
--- stored and a later call retries - only plain, usable numbers ever enter
--- the cache, so our own SetPoint arguments can never be secret.
---@param id string
---@param frame any
---@return VersaUICapturedAnchor|nil
local function CaptureAnchor(id, frame)
    if capturedAnchors[id] ~= nil then
        return capturedAnchors[id]
    end
    if frame == nil then
        return nil
    end
    local numPoints = frame:GetNumPoints()
    if IsSecret(numPoints) then
        -- Secure-managed layout (aura container anchoring): the engine hides
        -- the real base from tainted readers. Relative mode must still apply,
        -- so fall back to Blizzard's own spell bar base from the reference
        -- source (TargetFrame.lua:AdjustPosition, plain-anchor constants).
        -- Deliberately seeded once: a later readable state does not re-capture,
        -- and disabling self-heals because Blizzard re-asserts its real anchor
        -- on the next AdjustPosition.
        if id == "targetCastBar" or id == "focusCastBar" then
            local parent = frame:GetParent()
            if parent ~= nil and not IsSecret(parent) then
                local anchor = {
                    point = "TOPLEFT",
                    relativeTo = parent,
                    relativePoint = "BOTTOMLEFT",
                    x = 43,
                    y = -5,
                    scale = 1,
                } ---@type VersaUICapturedAnchor
                capturedAnchors[id] = anchor
                return anchor
            end
        end
        return nil
    end
    if numPoints == 0 then
        return nil
    end
    local point, relativeTo, relativePoint, x, y = frame:GetPoint(1)
    local scale = frame:GetScale()
    if
        IsSecret(point)
        or IsSecret(relativePoint)
        or IsSecret(x)
        or IsSecret(y)
        or IsSecret(scale)
        or IsSecret(relativeTo)
    then
        return nil
    end
    local anchor = {
        point = point,
        relativeTo = relativeTo,
        relativePoint = relativePoint,
        x = x,
        y = y,
        scale = scale,
    } ---@type VersaUICapturedAnchor
    capturedAnchors[id] = anchor
    return anchor
end

--- Re-anchors one element: relative mode keeps it attached to its Blizzard
--- base anchor (offsets are deltas, so it follows the parent frame), absolute
--- mode pins it to the screen center coordinates. Scale is a multiplier of the
--- captured Blizzard scale (focus ToT has a non-unit default scale).
--- Idempotent: always derives from the captured base. Absolute mode needs no
--- base at all, so it also works while the layout is secret-managed.
---@param captureId string unique key for the captured base anchor
---@param frame any
---@param settings VersaUIFrameOverrideSettings
---@param offsetX number
---@param offsetY number
local function ApplyElementOverride(captureId, frame, settings, offsetX, offsetY)
    if not settings.relativeToParent then
        frame:SetPoint("CENTER", UIParent, "CENTER", offsetX, offsetY)
        frame:SetScale(settings.scale)
        return
    end
    local base = CaptureAnchor(captureId, frame)
    if base == nil then
        return
    end
    local relativeTo = base.relativeTo or frame:GetParent()
    frame:SetPoint(base.point, relativeTo, base.relativePoint, base.x + offsetX, base.y + offsetY)
    frame:SetScale((base.scale or 1) * settings.scale)
end

---@param id string
---@param frame any
---@param settings VersaUIFrameOverrideSettings
local function ApplyAbsoluteOverride(id, frame, settings)
    ApplyElementOverride(id, frame, settings, settings.offsetX, settings.offsetY)
end

--- Restores a frame to its captured Blizzard anchor and scale. Reads no live
--- layout values, so it is safe on secure-managed frames.
---@param id string
---@param frame any
local function ResetToCaptured(id, frame)
    local base = capturedAnchors[id]
    frame:SetScale(base and base.scale or 1)
    if base == nil then
        return
    end
    local relativeTo = base.relativeTo or frame:GetParent()
    frame:ClearAllPoints()
    frame:SetPoint(base.point, relativeTo, base.relativePoint, base.x, base.y)
end

--- Resolves the level display pair of a unit frame: background circle, level
--- number and high-level icon. The circle and text live under
--- TargetFrameContentMain, the icon under TargetFrameContentContextual;
--- missing elements are simply nil so the apply helpers can skip them.
---@param id string "targetLevel" or "focusLevel"
---@return VersaUILevelPair|nil
local function ResolveLevelPair(id)
    local frame = nil ---@type any|nil
    if id == "targetLevel" then
        frame = TargetFrame
    elseif id == "focusLevel" then
        frame = FocusFrame
    end
    if frame == nil then
        return nil
    end
    local content = frame.TargetFrameContent
    local contentMain = content and content.TargetFrameContentMain
    if contentMain == nil then
        return nil
    end
    local contentContextual = content and content.TargetFrameContentContextual
    return {
        circle = contentMain.LevelBackgroundCircle,
        text = contentMain.LevelText,
        highLevelTexture = contentContextual and contentContextual.HighLevelTexture or nil,
    }
end

--- Pure: whether a pair element is anchored to another member of its own pair
--- and therefore already tracks that member's position. Exactly one member
--- anchors outside the pair and carries our offset; on camelot that is the
--- circle (TargetFrameMixin:OnLoad centers text and icon on it), on retail the
--- text anchors beside the name bar and the icon hangs off the text.
---@param base VersaUICapturedAnchor|nil
---@param pair VersaUILevelPair
---@return boolean
function Overrides.LevelElementFollowsPair(base, pair)
    if base == nil then
        return false
    end
    return base.relativeTo == pair.circle or base.relativeTo == pair.text or base.relativeTo == pair.highLevelTexture
end

--- Applies the override to one level pair. The single carrier (see
--- LevelElementFollowsPair) receives anchor and scale; the followers are
--- never re-pointed - they ride along with the carrier in both relative and
--- absolute mode - and only get the scale multiplier.
---@param id string
---@param pair VersaUILevelPair
---@param settings VersaUIFrameOverrideSettings
local function ApplyLevelPair(id, pair, settings)
    local suffixes = { "circle", "text", "highLevelTexture" }
    for _, suffix in ipairs(suffixes) do
        local element = pair[suffix]
        if element ~= nil then
            local captureId = id .. "." .. suffix
            local base = CaptureAnchor(captureId, element)
            if Overrides.LevelElementFollowsPair(base, pair) then
                element:SetScale((base and base.scale or 1) * settings.scale)
            else
                ApplyElementOverride(captureId, element, settings, settings.offsetX, settings.offsetY)
            end
        end
    end
end

--- Restores a level pair to its captured Blizzard anchors and scales.
---@param id string
---@param pair VersaUILevelPair
local function ResetLevelPair(id, pair)
    for _, suffix in ipairs({ "circle", "text", "highLevelTexture" }) do
        local element = pair[suffix]
        if element ~= nil then
            ResetToCaptured(id .. "." .. suffix, element)
        end
    end
end

--- Applies a spell bar override from its captured Blizzard base. Idempotent
--- (always derived from the captured base, never from live layout reads), so
--- it is safe to call from the enable path, the SetPoint post-hook and event
--- maintenance without ever double-applying a delta or touching secret
--- layout values. Our own SetPoint is shielded from the post-hook.
---@param id string
---@param frame any
---@param settings VersaUIFrameOverrideSettings
local function ApplySpellBarOverride(id, frame, settings)
    if frame == nil then
        return
    end
    local numPoints = frame:GetNumPoints()
    if not IsSecret(numPoints) and numPoints == 0 then
        -- The bar only receives its Blizzard anchor from AdjustPosition; ask
        -- for a fresh one and suppress the hook for this single call so the
        -- capture stays the clean base. Runs inside pcall: we call a Blizzard
        -- method from tainted execution, and its internals may legitimately
        -- refuse that on some builds. Without an anchor we simply retry later
        -- (the hook captures on the first real anchor). A secret point count
        -- means the layout is managed - never force, never branch on it.
        forcedBaseCapture[id] = true
        if frame.AdjustPosition ~= nil then
            pcall(frame.AdjustPosition, frame)
        end
        forcedBaseCapture[id] = nil
    end
    suppressSetPointHook = true
    ApplyAbsoluteOverride(id, frame, settings)
    suppressSetPointHook = false
end

--- Runs `fn` immediately when `frame` accepts layout writes in the current
--- context, otherwise defers it through the combat guard. Protected frames
--- (secure unit buttons and their children) refuse tainted writes during
--- combat, but a frame that reports unprotected can be re-pointed live -
--- which removes the visible base-position flash entirely. The protection
--- status is checked per call, so no flavor assumptions are baked in.
---@param frame any
---@param fn fun()
local function RunFrameWrite(frame, fn)
    if guard == nil then
        return
    end
    if frame ~= nil and frame.IsProtected ~= nil and not frame:IsProtected() then
        fn()
        return
    end
    guard:Run(fn)
end

--- Re-applies both spell bars one tick later. Blizzard can re-anchor them on
--- many paths (target changes, aura container updates, casts); the tick makes
--- sure we run after Blizzard's own handler in the same event burst. Each bar
--- decides independently whether it can be written right now (see
--- RunFrameWrite) or has to wait for combat to end.
local function ReapplySpellBarsNextTick()
    if guard == nil then
        return
    end
    C_Timer.After(0, function()
        for _, id in ipairs({ "targetCastBar", "focusCastBar" }) do
            local settings = GetFrameSettings(id)
            if settings ~= nil and settings.enabled then
                local frame = ResolveFrame(id)
                RunFrameWrite(frame, function()
                    ApplySpellBarOverride(id, frame, settings)
                end)
            end
        end
    end)
end

local function ApplyPetAuras(enabled)
    if PetFrame == nil or PetFrame.AuraFrameContainer == nil then
        return
    end
    if enabled then
        PetFrame.AuraFrameContainer:SetPoint("BOTTOMLEFT", PetFrame, "TOPLEFT", 48, 4)
    else
        PetFrame.AuraFrameContainer:SetPoint("TOPLEFT", PetFrame, "TOPLEFT", 48, -42)
    end
end

--- Frames that own a ReputationColor element: the TargetFrameTemplate family
--- (target, focus, boss frames). Safe on flavors without the element - the
--- apply helper nil-guards it.
---@return any[]
local function GetFactionColorFrames()
    local frames = {}
    if TargetFrame ~= nil then
        frames[#frames + 1] = TargetFrame
    end
    if FocusFrame ~= nil then
        frames[#frames + 1] = FocusFrame
    end
    local bossContainer = GlobalFrame("BossTargetFrameContainer")
    if bossContainer ~= nil and bossContainer.BossTargetFrames ~= nil then
        for _, bossFrame in ipairs(bossContainer.BossTargetFrames) do
            frames[#frames + 1] = bossFrame
        end
    end
    return frames
end

--- Purely cosmetic (SetVertexColor/SetAlpha), so this is safe during combat.
--- Disabled hides the texture entirely: the game only ever writes the vertex
--- color, never the alpha, so SetAlpha(0) survives every recolor path. This
--- matters because not all flavors drive the color through CheckFaction -
--- the camelot classic client has no CheckFaction at all.
---@param frame any
---@param disabled boolean
local function ApplyFactionColor(frame, disabled)
    local content = frame and frame.TargetFrameContent
    local contentMain = content and content.TargetFrameContentMain
    if contentMain == nil or contentMain.ReputationColor == nil then
        return
    end
    local color = contentMain.ReputationColor
    if disabled then
        color:SetVertexColor(1, 1, 1, 1)
        color:SetAlpha(0)
    else
        color:SetAlpha(1)
        if frame.CheckFaction ~= nil then
            -- Restore Blizzard's exact semantics (faction color, tap-denied grey).
            frame:CheckFaction()
        end
    end
end

---@param disabled boolean
local function ApplyFactionColorToAll(disabled)
    for _, frame in ipairs(GetFactionColorFrames()) do
        ApplyFactionColor(frame, disabled)
    end
end

--- Regions rendering the PvP badge: the contextual PvpBackgroundIcon on the
--- TargetFrameTemplate family (the visible badge on camelot, an empty
--- background plate on retail, where the sibling PvpIcon carries the badge),
--- the player frame's main content on camelot, and the player's PvP-flag
--- countdown text next to the badge. Nil-guarded per element; the timer
--- additionally falls back to its global name, since some builds drift the
--- parentKey while keeping the global (PlayerPVPTimerText) stable.
---@return any[]
local function GetPvpIconRegions()
    local regions = {}
    for _, frame in ipairs({ TargetFrame, FocusFrame }) do
        local content = frame and frame.TargetFrameContent
        local contextual = content and content.TargetFrameContentContextual
        if contextual ~= nil then
            if contextual.PvpBackgroundIcon ~= nil then
                regions[#regions + 1] = contextual.PvpBackgroundIcon
            end
            if contextual.PvpIcon ~= nil then
                regions[#regions + 1] = contextual.PvpIcon
            end
        end
    end
    local playerContent = PlayerFrame and PlayerFrame.PlayerFrameContent
    local playerMain = playerContent and playerContent.PlayerFrameContentMain
    if playerMain ~= nil and playerMain.PvpBackgroundIcon ~= nil then
        regions[#regions + 1] = playerMain.PvpBackgroundIcon
    end
    local timerText = (playerContent ~= nil and playerContent.PvpTimerText or nil) or GlobalFrame("PlayerPVPTimerText")
    if timerText ~= nil then
        regions[#regions + 1] = timerText
    end
    return regions
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. Blizzard drives
--- these textures/text through SetShown/SetTextureOrAtlas (the badge via
--- UnitFrameUtil.UpdateUnitPvPIndicator, the countdown via plain Show() in
--- PlayerFrame's update paths) and never writes their alpha, so SetAlpha(0)
--- survives every update - including the countdown's Show() - while keeping
--- IsShown() true for Blizzard's own checks (combo point layout, PvP update
--- sound).
---@param hidden boolean
local function ApplyPvpIconToAll(hidden)
    local alpha = hidden and 0 or 1
    for _, region in ipairs(GetPvpIconRegions()) do
        region:SetAlpha(alpha)
    end
end

--- The focus frame's entire aura display: one secure AuraContainer
--- (TargetFrameContentContextual.Auras, same slot as the target frame's) that
--- pools the buff and debuff group buttons, so alpha on the container covers
--- buffs, debuffs and the aura-count text in a single write. Nil-guarded for
--- flavors without the container.
---@return any|nil
local function GetFocusAuraContainer()
    local content = FocusFrame and FocusFrame.TargetFrameContent
    local contextual = content and content.TargetFrameContentContextual
    return contextual and contextual.Auras or nil
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. Blizzard drives
--- the container's own visibility (ConfigureAuraContainer calls Show/Hide on
--- target changes) and the pooled aura buttons via Show/Hide, but never
--- writes the container's alpha - so SetAlpha(0) hides every aura without
--- fighting those update paths (Hide() would be re-shown by
--- ConfigureAuraContainer on the next UpdateAuras).
---@param hidden boolean
local function ApplyFocusAurasToAll(hidden)
    local container = GetFocusAuraContainer()
    if container ~= nil then
        container:SetAlpha(hidden and 0 or 1)
    end
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. Blizzard's
--- combat-feedback system drives the HitText FontString INSIDE the player's
--- indicator frame (CombatFeedback_OnCombatEvent Show()s and re-alpha-fades
--- it on every UNIT_COMBAT event), but it never writes the frame's own alpha
--- - so a frame-level SetAlpha(0) hides the numbers without fighting the
--- feedback animation, and the FontString's IsVisible-driven OnUpdate stays
--- harmless. The pet portrait has no such wrapper on this client:
--- PetHitIndicator IS the feedback FontString (Mainline PetFrame.xml nests it
--- in anonymous containers next to PetName, so alpha on a parent would hide
--- the name too). Blizzard rewrites its alpha every CombatFeedback_OnUpdate
--- tick, which the SetAlpha post-hook in HookBlizzardFrames chases back to 0;
--- this direct write covers the idle state and the disable path.
---@param hidden boolean
local function ApplyHitIndicator(hidden)
    local content = PlayerFrame and PlayerFrame.PlayerFrameContent
    local main = content and content.PlayerFrameContentMain
    local indicator = main and main.HitIndicator or nil
    if indicator ~= nil and indicator.SetAlpha ~= nil then
        indicator:SetAlpha(hidden and 0 or 1)
    end
    local petIndicator = GlobalFrame("PetHitIndicator")
    if petIndicator ~= nil and petIndicator.SetAlpha ~= nil then
        petIndicator:SetAlpha(hidden and 0 or 1)
    end
end

--- Resolves a named child of PlayerFrameContentContextual. The group
--- indicator, resting loop and role icon all live in that slot container
--- (Mainline PlayerFrame.xml); nil-guarded for flavors without it.
---@param key string
---@return any|nil
local function GetPlayerContextualElement(key)
    local content = PlayerFrame and PlayerFrame.PlayerFrameContent
    local contextual = content and content.PlayerFrameContentContextual
    return contextual and contextual[key] or nil
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. Blizzard's
--- group-indicator update path writes the text, the frame width and
--- Show/Hide - never alpha (the .7 on the inner FontString comes from the
--- XML attribute) - so SetAlpha(0) survives every group change. The frame
--- has no global name on this client (parentKey only; only the inner text
--- is named), so it is resolved through the contextual container.
---@param hidden boolean
local function ApplyGroupIndicator(hidden)
    local indicator = GetPlayerContextualElement("GroupIndicator")
    if indicator ~= nil and indicator.SetAlpha ~= nil then
        indicator:SetAlpha(hidden and 0 or 1)
    end
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. Blizzard's
--- PlayerFrame_UpdatePlayerRestLoop only drives Show/Hide and plays/stops
--- the animation - a FlipBook over the RestTexture atlas frames carrying no
--- Alpha animator - so the frame's own alpha is never written and SetAlpha(0)
--- hides the resting loop while keeping the IsShown() semantics Blizzard's
--- update paths expect.
---@param hidden boolean
local function ApplyRestLoop(hidden)
    local restLoop = GetPlayerContextualElement("PlayerRestLoop")
    if restLoop ~= nil and restLoop.SetAlpha ~= nil then
        restLoop:SetAlpha(hidden and 0 or 1)
    end
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. Blizzard's
--- UnitFrameUtil.UpdateUnitFrameRoleIcon only writes the texture's atlas,
--- shown state and size (never its alpha), and the camelot flavor gates the
--- icon off in instances anyway (PlayerFrame_ShowRoleIconInsideInstances
--- returns false), so SetAlpha(0) sticks across every role update.
---@param hidden boolean
local function ApplyRoleIcon(hidden)
    local roleIcon = GetPlayerContextualElement("RoleIcon")
    if roleIcon ~= nil and roleIcon.SetAlpha ~= nil then
        roleIcon:SetAlpha(hidden and 0 or 1)
    end
end

-- === Nameplate level block ===

--- Regions rendering a nameplate's level block: the indicator backdrop, the
--- level number and the high-level skull, all children of PlayerLevelDiffFrame
--- (Camelot/Blizzard_NamePlateLevelFrame.xml; the frame sits right of the
--- health bar). The target/focus selection border (selectedBorder) lives in
--- the same frame and is deliberately NOT part of this list, so hiding the
--- level keeps the targeting highlight. Nil-guarded per element for flavors
--- whose template differs.
---@param levelFrame any|nil
---@return any[]
function Overrides.GetNameplateLevelRegions(levelFrame)
    if levelFrame == nil then
        return {}
    end
    local regions = {} ---@type any[]
    local keys = { "playerLevelDiffIcon", "playerLevelDiffText", "highLevelTexture" }
    for _, key in ipairs(keys) do
        local region = levelFrame[key]
        if region ~= nil then
            regions[#regions + 1] = region
        end
    end
    return regions
end

--- Cosmetic-only (SetAlpha), so this is safe during combat. The level block's
--- driver (CompactUnitFrame_UpdatePlayerLevelDiff in
--- Blizzard_UnitFrame/Shared/CompactUnitFrame.lua) writes the text, the
--- skull/text shown state and the frame's own Show/Hide - never region alpha
--- - so SetAlpha(0) survives every update (Hide() would be re-shown by the
--- next one). NamePlateUnitFrameMixin:UpdateAnchors also reads the frame's
--- GetPoint/GetWidth to reserve layout space next to the health bar, so the
--- frame itself must stay shown; only its level-carrying regions go
--- transparent. Forbidden plates (friendly players on this client render
--- through Blizzard's secure ForbiddenNamePlate* variant) are skipped:
--- every method except IsForbidden() errors on them from tainted code, so
--- their level block is legally untouchable and only the built-in
--- nameplateShowOnlyNameForFriendlyPlayerUnits CVar can suppress it.
---@param unitFrame any|nil
---@param hidden boolean
local function ApplyNameplateLevelUnitFrame(unitFrame, hidden)
    if unitFrame == nil then
        return
    end
    if unitFrame.IsForbidden ~= nil and unitFrame:IsForbidden() then
        return
    end
    local alpha = hidden and 0 or 1
    for _, region in ipairs(Overrides.GetNameplateLevelRegions(unitFrame.PlayerLevelDiffFrame)) do
        if region.SetAlpha ~= nil then
            region:SetAlpha(alpha)
        end
    end
    -- Non-classic nameplate styles render a second level element (LevelFrame
    -- with LevelText/HighLevelTexture, driven by CompactUnitFrame_UpdateLevel,
    -- which every shared callsite invokes before UpdatePlayerLevelDiff). No
    -- selection border lives inside it, so the whole frame can carry the alpha.
    local styleLevelFrame = unitFrame.LevelFrame
    if styleLevelFrame ~= nil and styleLevelFrame.SetAlpha ~= nil then
        styleLevelFrame:SetAlpha(alpha)
    end
end

--- Applies the level-block hide to every currently visible nameplate via
--- C_NamePlate.GetNamePlates() (each plate's UnitFrame carries the level
--- elements). Plates created or reused later are covered by the
--- UpdatePlayerLevelDiff post-hook, which fires on every Blizzard update.
---@param hidden boolean
local function ApplyNameplateLevelToAllPlates(hidden)
    if C_NamePlate == nil or C_NamePlate.GetNamePlates == nil then
        return
    end
    for _, plate in ipairs(C_NamePlate.GetNamePlates()) do
        local unitFrame = plate ~= nil and plate.UnitFrame or nil
        if unitFrame ~= nil then
            ApplyNameplateLevelUnitFrame(unitFrame, hidden)
        end
    end
end

-- === Cooldown viewer frames (Edit Mode: Tracked Bars/Buffs, Essential/Utility Cooldowns) ===

--- The four Edit Mode cooldown tracker systems (Blizzard_CooldownViewer,
--- loaded on standard and camelot alike): Essential/Utility Cooldowns and
--- Tracked Buffs render icon items, Tracked Bars renders bar items - all pooled
--- children of the viewer frame, which carries no visuals of its own. Resolved
--- by name at runtime; nil-guarded for flavors where the viewer is absent.
local COOLDOWN_VIEWER_FRAME_NAMES = {
    "EssentialCooldownViewer",
    "UtilityCooldownViewer",
    "BuffIconCooldownViewer",
    "BuffBarCooldownViewer",
}

--- A tracker goes fully transparent only while the toggle is on and Edit Mode
--- is not active, so the systems stay visible and arrangeable while editing.
---@param toggleOn boolean
---@param isEditing boolean
---@return boolean
function Overrides.ShouldHideCooldownViewerFrame(toggleOn, isEditing)
    return toggleOn and not isEditing
end

---@param viewer any
---@return boolean
local function IsCooldownViewerEditing(viewer)
    return viewer.IsEditing ~= nil and viewer:IsEditing() == true
end

--- Secret-safe alpha read; nil when unreadable.
---@param frame any
---@return number|nil
local function ReadFrameAlpha(frame)
    if frame.GetAlpha == nil then
        return nil
    end
    local ok, alpha = pcall(frame.GetAlpha, frame)
    if not ok or IsSecret(alpha) then
        return nil
    end
    return alpha
end

---@param viewer any
---@param mouseMotionEnabled boolean
local function SetCooldownViewerItemMouseMotion(viewer, mouseMotionEnabled)
    if viewer.GetItemFrames == nil then
        return
    end
    for _, item in ipairs(viewer:GetItemFrames()) do
        if item.SetMouseMotionEnabled ~= nil then
            item:SetMouseMotionEnabled(mouseMotionEnabled)
        end
    end
end

--- Cosmetic (SetAlpha) plus a mouse-motion flag on unprotected item frames, so
--- this is safe during combat. Everything a tracker draws (icons, frames,
--- swipes, pandemic markers) is a child of the viewer, so frame-level alpha
--- covers all of it at once. Item mouse motion is switched off because the
--- items would otherwise become invisible tooltip hotspots
--- (CooldownViewerItemMixin:SetTooltipsShown enables motion for tooltips).
---@param viewer any
local function HideCooldownViewerFrame(viewer)
    viewer:SetAlpha(0)
    SetCooldownViewerItemMouseMotion(viewer, false)
end

--- Hands the tracker back to Blizzard: Edit Mode's own Opacity setting when the
--- viewer exposes its updater (that SetAlpha lands while the hide is off, so
--- the SetAlpha post-hook lets it through), else full opacity. Item mouse
--- motion returns to the viewer's tooltip setting.
---@param viewer any
local function RestoreCooldownViewerFrame(viewer)
    local restored = false
    if viewer.UpdateSystemSettingOpacity ~= nil then
        restored = pcall(viewer.UpdateSystemSettingOpacity, viewer)
    end
    if not restored then
        viewer:SetAlpha(1)
    end
    SetCooldownViewerItemMouseMotion(viewer, viewer.tooltipsShown ~= false)
end

---@param viewer any|nil
local function ApplyCooldownViewerFrame(viewer)
    if viewer == nil or (viewer.IsForbidden ~= nil and viewer:IsForbidden()) then
        return
    end
    local hidden = db ~= nil
        and Overrides.ShouldHideCooldownViewerFrame(
            db.hideCooldownViewerFrames == true,
            IsCooldownViewerEditing(viewer)
        )
    if hidden then
        HideCooldownViewerFrame(viewer)
    else
        RestoreCooldownViewerFrame(viewer)
    end
end

local function ApplyCooldownViewerFramesToAll()
    for _, name in ipairs(COOLDOWN_VIEWER_FRAME_NAMES) do
        ApplyCooldownViewerFrame(GlobalFrame(name))
    end
end

-- === Unit-frame bar textures (health/mana replacement) ===

local LSM_MEDIA_TYPE = "statusbar"

--- Guaranteed built-ins; everything else comes from LibSharedMedia when
--- Details!, Plater or SharedMedia are installed (all load before VersaUI,
--- so their registered media is already in the library when we read it).
--- The Versa* entries are the textures from VersaMoveAnything, shipped in
--- VersaUI/Textures (extensionless paths: the engine resolves .tga/.blp).
local BUILTIN_BAR_TEXTURES = {
    { id = "flat", title = "Flat (solid)", path = "Interface\\Buttons\\WHITE8X8" },
    {
        id = "versaGradient",
        title = "Versa (gradient)",
        path = "Interface\\AddOns\\VersaUI\\Textures\\versatexture_gradient",
    },
    { id = "versaTexture", title = "Versa", path = "Interface\\AddOns\\VersaUI\\Textures\\versatexture" },
    {
        id = "versaUnitStatus",
        title = "Versa (unit status)",
        path = "Interface\\AddOns\\VersaUI\\Textures\\versatexture_unitstatus",
    },
    { id = "versaPlate", title = "Versa (plate)", path = "Interface\\AddOns\\VersaUI\\Textures\\platetexture" },
}

--- Nil-safe LibSharedMedia accessor. VersaUI must work with none of the
--- media-carrying addons installed.
---@return any|nil
function Overrides.GetBarTextureMedia()
    if LibStub == nil or LibStub.GetLibrary == nil then
        return nil
    end
    local ok, LSM = pcall(LibStub.GetLibrary, LibStub, "LibSharedMedia-3.0", true)
    if not ok then
        return nil
    end
    return LSM
end

local function FetchBarTexturePath(mediaType, name)
    local LSM = Overrides.GetBarTextureMedia()
    if LSM == nil or LSM.Fetch == nil then
        return nil
    end
    local ok, path = pcall(LSM.Fetch, LSM, mediaType, name)
    if not ok then
        return nil
    end
    return path
end

--- Resolves a texture id to a file path: built-ins first, then any
--- LibSharedMedia "statusbar" media name. Unknown ids fall back to the flat
--- texture, so uninstalled media degrades instead of erroring.
---@param id string
---@param fetch (fun(mediaType: string, name: string): string|nil)|nil
---@return string
function Overrides.ResolveBarTexturePath(id, fetch)
    for _, builtin in ipairs(BUILTIN_BAR_TEXTURES) do
        if builtin.id == id then
            return builtin.path
        end
    end
    local path = nil
    if fetch ~= nil then
        path = fetch(LSM_MEDIA_TYPE, id)
    end
    if type(path) == "string" and path ~= "" then
        return path
    end
    return BUILTIN_BAR_TEXTURES[1].path
end

--- Dropdown options: built-ins plus the live LibSharedMedia list, evaluated
--- lazily so late-registered media shows up without callbacks.
---@return {id: string, title: string}[]
function Overrides.GetBarTextureOptions()
    local options = {}
    for _, builtin in ipairs(BUILTIN_BAR_TEXTURES) do
        options[#options + 1] = { id = builtin.id, title = builtin.title }
    end
    local LSM = Overrides.GetBarTextureMedia()
    if LSM ~= nil and LSM.List ~= nil then
        local ok, names = pcall(LSM.List, LSM, LSM_MEDIA_TYPE)
        if ok and names ~= nil then
            for _, name in ipairs(names) do
                options[#options + 1] = { id = name, title = name }
            end
        end
    end
    return options
end

--- RAID_CLASS_COLORS lookup, restricted to player units: NPCs and other
--- units without a player flag always get the fallback chain instead, even
--- if UnitClass ever returned data for them. UnitClass returns SECRET
--- strings for identity-concealed player units (e.g. an unobserved
--- target-of-target), and indexing RAID_CLASS_COLORS with a secret key
--- errors - screen before every use and let the caller's fallback chain
--- color the bar instead.
---@param unit string
---@return {r: number, g: number, b: number}|nil
local function GetUnitClassColorTable(unit)
    if UnitIsPlayer == nil or not UnitIsPlayer(unit) then
        return nil
    end
    if UnitClass == nil or RAID_CLASS_COLORS == nil then
        return nil
    end
    local _, classFileName = UnitClass(unit)
    if type(classFileName) ~= "string" or IsSecret(classFileName) then
        return nil
    end
    local color = RAID_CLASS_COLORS[classFileName]
    if color ~= nil and color.r ~= nil then
        return color
    end
    return nil
end

--- Blizzard's own coloring semantics, replicated for the flat replacement:
--- these bars are all lockColor=true (Blizzard never tints them at runtime),
--- the gradient color is baked into the atlas, so the flat swap has to set
--- the color itself. Health, in priority order: the unit's class color when
--- the class-color mode is on (player units only - NPCs always take the
--- fallback: the user's override color when enabled, else Blizzard's legacy
--- health green), then the user's override color when enabled, then - for the
--- automatic mode - class color for the player herself
--- (UnitSelectionColor("player") comes back white-ish on this client) and
--- the reaction color for everything else. Mana: the user's custom color
--- when enabled, else the power-type color.
---@param unit string
---@param isHealth boolean
---@return number r
---@return number g
---@return number b
local function GetBarColor(unit, isHealth)
    if isHealth then
        if db ~= nil and db.barTexture.healthClassColorEnabled then
            local classColor = GetUnitClassColorTable(unit)
            if classColor ~= nil then
                return classColor.r, classColor.g, classColor.b
            end
            if db.barTexture.healthColorEnabled then
                return db.barTexture.healthColorR, db.barTexture.healthColorG, db.barTexture.healthColorB
            end
            -- Blizzard's legacy health green (UnitFrameHealthBar_Update).
            return 0, 1, 0
        end
        if db ~= nil and db.barTexture.healthColorEnabled then
            return db.barTexture.healthColorR, db.barTexture.healthColorG, db.barTexture.healthColorB
        end
        if UnitIsUnit ~= nil and UnitIsUnit(unit, "player") then
            local classColor = GetUnitClassColorTable(unit)
            if classColor ~= nil then
                return classColor.r, classColor.g, classColor.b
            end
        end
        if UnitSelectionColor ~= nil then
            -- Secret units (concealed identities) can return secret rgb,
            -- which would poison SetStatusBarColor downstream; fall through
            -- to the plain-white fallback instead.
            local r, g, b = UnitSelectionColor(unit)
            if not IsSecret(r) and not IsSecret(g) and not IsSecret(b) then
                return r, g, b
            end
        end
        return 1, 1, 1
    end
    if db ~= nil and db.barTexture.manaColorEnabled then
        return db.barTexture.manaColorR, db.barTexture.manaColorG, db.barTexture.manaColorB
    end
    local powerType, powerToken = UnitPowerType(unit)
    local color = nil
    -- A secret power token/type would hit the same secret-key indexing
    -- error as UnitClass above; skip the lookup and take the fallback.
    if PowerBarColor ~= nil and not IsSecret(powerType) and not IsSecret(powerToken) then
        color = PowerBarColor[powerToken] or PowerBarColor[powerType]
    end
    if color ~= nil and color.r ~= nil then
        return color.r, color.g, color.b
    end
    return 1, 1, 1
end

local capturedBarTextures = {} ---@type table<any, VersaUICapturedBarTexture>
--- Set while we ourselves re-texture a bar; our own writes would otherwise
--- re-trigger the per-bar SetStatusBarTexture/SetStatusBarColor post-hooks.
local suppressBarTextureHook = false

--- Our replacement fill texture per bar, created once and re-used across
--- re-asserts (SetStatusBarTexture with a path would spawn a fresh element
--- every call). The element that was in the slot before us gets parked with
--- alpha 0 so it cannot bleed through the value-unfilled part of the bar;
--- the captured original's alpha is restored on reset.

local function CaptureBarTexture(bar)
    if capturedBarTextures[bar] ~= nil then
        return
    end
    local captured = {} ---@type VersaUICapturedBarTexture
    local texture = bar.GetStatusBarTexture ~= nil and bar:GetStatusBarTexture() or nil
    if texture ~= nil and not IsSecret(texture) then
        -- Keep the element itself: re-assigning it on disable restores the
        -- fill with the mask Blizzard added at OnLoad still attached.
        captured.fill = texture
        if texture.GetAtlas ~= nil then
            local atlas = texture:GetAtlas()
            if not IsSecret(atlas) then
                captured.atlas = atlas
            end
        end
    end
    if bar.GetStatusBarColor ~= nil then
        local r, g, b = bar:GetStatusBarColor()
        if not IsSecret(r) and not IsSecret(g) and not IsSecret(b) then
            captured.r = r
            captured.g = g
            captured.b = b
        end
    end
    capturedBarTextures[bar] = captured
end

--- The unit-frame bars VersaUI re-textures, nil-guarded per element so flavor
--- drift degrades to "fewer bars" instead of erroring.
---@return {bar: any, unit: string, isHealth: boolean}[]
local function GetBarEntries()
    local entries = {}
    local function AddBars(frame, unit, contentKey, mainKey)
        local content = frame and frame[contentKey]
        local main = content and content[mainKey]
        if main == nil then
            return
        end
        if main.HealthBarsContainer ~= nil and main.HealthBarsContainer.HealthBar ~= nil then
            entries[#entries + 1] = { bar = main.HealthBarsContainer.HealthBar, unit = unit, isHealth = true }
        end
        -- The mana bar hangs off ManaBarArea only on the player frame; on the
        -- TargetFrameTemplate (target/focus) it sits directly on the content
        -- main (TargetFrame.lua:OnLoad reads targetFrameContentMain.ManaBar).
        local manaBar = main.ManaBarArea ~= nil and main.ManaBarArea.ManaBar or main.ManaBar
        if manaBar ~= nil then
            entries[#entries + 1] = { bar = manaBar, unit = unit, isHealth = false }
        end
    end
    --- ToT frames use the old-style template: bars are direct children and the
    --- unit token follows the parent ("targettarget" / "focustarget").
    ---@param frame any
    ---@param fallbackUnit string
    local function AddToTBars(frame, fallbackUnit)
        local tot = frame ~= nil and frame.totFrame or nil
        if tot == nil then
            return
        end
        local unit = tot.unit ~= nil and tot.unit or fallbackUnit
        if tot.HealthBar ~= nil then
            entries[#entries + 1] = { bar = tot.HealthBar, unit = unit, isHealth = true }
        end
        if tot.ManaBar ~= nil then
            entries[#entries + 1] = { bar = tot.ManaBar, unit = unit, isHealth = false }
        end
    end
    if PlayerFrame ~= nil then
        AddBars(PlayerFrame, "player", "PlayerFrameContent", "PlayerFrameContentMain")
    end
    if TargetFrame ~= nil then
        AddBars(TargetFrame, "target", "TargetFrameContent", "TargetFrameContentMain")
        AddToTBars(TargetFrame, "targettarget")
    end
    if FocusFrame ~= nil then
        AddBars(FocusFrame, "focus", "TargetFrameContent", "TargetFrameContentMain")
        AddToTBars(FocusFrame, "focustarget")
    end
    return entries
end

--- The MaskTexture Blizzard clips each bar's fill with. It is attached to the
--- fill at OnLoad via Texture:AddMaskTexture (PlayerFrame.lua OnLoadBase,
--- TargetFrame.lua OnLoadBase, ToT in CreateTargetofTarget), not via the XML
--- MaskedTextures lists. Blizzard swaps the fill element on its own re-texture
--- paths and only re-attaches the mask on some of them, so every apply keeps
--- it on whatever element is current - otherwise the fill renders unclipped
--- and paints over the frame art around the bar. ToT bars carry their mask as
--- a direct child; the target/player/focus bars on their container.
---@param bar any
---@param isHealth boolean
---@return any|nil
local function GetBarMaskTexture(bar, isHealth)
    if isHealth then
        if bar.HealthBarMask ~= nil then
            return bar.HealthBarMask
        end
        local container = bar.GetParent ~= nil and bar:GetParent() or nil
        return container and container.HealthBarMask or nil
    end
    return bar.ManaBarMask
end

local appliedBarFills = {} ---@type table<any, any>
--- The per-bar runtime MaskTexture carrying the captured original atlas
--- (created alongside the replacement fill; exists so /versaui debug can
--- report whether the atlas clip was actually installed).
local appliedBarAtlasMasks = {} ---@type table<any, any>

--- Re-textures one bar. Texture content and tint are cosmetic writes, but
--- RunFrameWrite still gates them per bar so a flavor where the bars report
--- protected defers them to combat end. The replacement fill carries TWO
--- masks so its visible footprint is pixel-identical to the original art:
--- the bar's own MaskTexture (re-attached - Blizzard only re-attaches it on
--- some of its swap paths) and a runtime MaskTexture carrying the captured
--- original atlas, whose alpha silhouette is exactly what Blizzard drew.
--- That second mask matters where the bar's own mask is a borrowed, oversized
--- asset that clips nothing within the bar rect (the ToT frames use the party
--- masks): an opaque replacement would otherwise show a few pixels past the
--- original art's edges. AddMaskTexture requires a real MaskTexture (plain
--- textures are rejected), and MaskTexture regions never render, so the
--- carrier cannot ghost into the value-unfilled part of the bar.
---@param entry {bar: any, unit: string, isHealth: boolean}
---@param path string
local function ApplyBarTextureToBar(entry, path)
    local bar = entry.bar
    if bar.SetStatusBarTexture == nil or bar.CreateTexture == nil then
        return
    end
    CaptureBarTexture(bar)
    RunFrameWrite(bar, function()
        suppressBarTextureHook = true
        local current = bar.GetStatusBarTexture ~= nil and bar:GetStatusBarTexture() or nil
        local captured = capturedBarTextures[bar]
        local fill = appliedBarFills[bar]
        if fill == nil then
            fill = bar:CreateTexture(nil, "BACKGROUND")
            fill:SetAllPoints(true)
            if fill.SetTexelSnappingBias ~= nil then
                fill:SetTexelSnappingBias(0)
            end
            if fill.SetSnapToPixelGrid ~= nil then
                fill:SetSnapToPixelGrid(false)
            end
            local mask = GetBarMaskTexture(bar, entry.isHealth)
            if mask ~= nil and fill.AddMaskTexture ~= nil then
                fill:AddMaskTexture(mask)
            end
            if
                captured ~= nil
                and captured.atlas ~= nil
                and bar.CreateMaskTexture ~= nil
                and fill.AddMaskTexture ~= nil
            then
                -- AddMaskTexture requires a real MaskTexture; a plain texture
                -- (like the captured fill element) is rejected at runtime.
                local atlasMask = bar:CreateMaskTexture(nil, "BACKGROUND")
                atlasMask:SetAllPoints(true)
                atlasMask:SetAtlas(captured.atlas)
                fill:AddMaskTexture(atlasMask)
                appliedBarAtlasMasks[bar] = atlasMask
            end
            appliedBarFills[bar] = fill
        end
        fill:SetTexture(path)
        -- Park elements Blizzard leaves in the slot after its own re-texture
        -- swaps (and our displaced original) so they cannot bleed into the
        -- value-unfilled part of the bar; the reset restores the captured
        -- original's alpha when it is re-assigned.
        if current ~= nil and current ~= fill and not IsSecret(current) and current.SetAlpha ~= nil then
            current:SetAlpha(0)
        end
        bar:SetStatusBarTexture(fill)
        if bar.SetStatusBarColor ~= nil then
            local r, g, b = GetBarColor(entry.unit, entry.isHealth)
            bar:SetStatusBarColor(r, g, b)
        end
        suppressBarTextureHook = false
    end)
end

--- Re-asserts the override right after Blizzard re-textures or re-tints a bar
--- we own (UnitFrameManaBar_UpdateType on power-type changes, alternate power
--- swaps, ...). Mirrors the spell bar SetPoint strategy: same-execution
--- re-apply, so no gradient frame can be painted.
local function OnStatusBarTextureChanged(hookedBar)
    if suppressBarTextureHook or db == nil or not db.barTexture.enabled then
        return
    end
    local path = Overrides.ResolveBarTexturePath(db.barTexture.texture, FetchBarTexturePath)
    for _, entry in ipairs(GetBarEntries()) do
        if entry.bar == hookedBar then
            ApplyBarTextureToBar(entry, path)
            return
        end
    end
end

--- UpdateHealthBarVisuals re-sets the health atlas straight on the texture
--- object (classification changes, minus mobs on retail), bypassing
--- SetStatusBarTexture - so the per-bar post-hook never fires and this hook
--- re-asserts one tick later instead.
---@param unit string
local function OnHealthBarVisualsChanged(unit)
    if suppressBarTextureHook or db == nil or not db.barTexture.enabled then
        return
    end
    C_Timer.After(0, function()
        if db == nil or not db.barTexture.enabled then
            return
        end
        local path = Overrides.ResolveBarTexturePath(db.barTexture.texture, FetchBarTexturePath)
        for _, entry in ipairs(GetBarEntries()) do
            if entry.unit == unit then
                ApplyBarTextureToBar(entry, path)
            end
        end
    end)
end

local function ApplyBarTextureToAll()
    if db == nil or not db.barTexture.enabled then
        return
    end
    local path = Overrides.ResolveBarTexturePath(db.barTexture.texture, FetchBarTexturePath)
    for _, entry in ipairs(GetBarEntries()) do
        ApplyBarTextureToBar(entry, path)
    end
end

local function ResetBarTextureToAll()
    for _, entry in ipairs(GetBarEntries()) do
        local bar = entry.bar
        local captured = capturedBarTextures[bar]
        if captured ~= nil and bar.SetStatusBarTexture ~= nil then
            RunFrameWrite(bar, function()
                suppressBarTextureHook = true
                if captured.fill ~= nil then
                    -- Re-assign the original fill element (Blizzard may have
                    -- swapped it in the meantime) with its content, alpha and
                    -- OnLoad mask intact, so Blizzard's exact look returns
                    -- (and direct HealthBarTexture atlas writes work again).
                    if captured.fill.SetAlpha ~= nil then
                        captured.fill:SetAlpha(1)
                    end
                    bar:SetStatusBarTexture(captured.fill)
                elseif captured.atlas ~= nil then
                    bar:SetStatusBarTexture(captured.atlas)
                end
                if captured.r ~= nil and bar.SetStatusBarColor ~= nil then
                    bar:SetStatusBarColor(captured.r, captured.g, captured.b)
                end
                suppressBarTextureHook = false
            end)
            capturedBarTextures[bar] = nil
            appliedBarFills[bar] = nil
            appliedBarAtlasMasks[bar] = nil
        end
    end
end

-- === Hook handlers ===

---@param targetFrame any
function Overrides.OnCheckFaction(targetFrame)
    if db ~= nil and db.factionColorDisabled then
        ApplyFactionColor(targetFrame, true)
    end
end

--- Called from the SetSmallSize post-hook: Blizzard just re-anchored and
--- re-scaled the focus ToT and the focus spell bar, so refresh the captured
--- bases and re-apply our deltas/multipliers on top of the fresh values.
---@param focusFrame any
function Overrides.OnFocusSizeChanged(focusFrame)
    if db == nil or guard == nil then
        return
    end
    local totSettings = GetFrameSettings("focusTot")
    if totSettings ~= nil and totSettings.enabled then
        local frame = focusFrame and focusFrame.totFrame
        if frame ~= nil then
            guard:Run(function()
                capturedAnchors.focusTot = nil
                ApplyAbsoluteOverride("focusTot", frame, totSettings)
            end)
        end
    end
    local castSettings = GetFrameSettings("focusCastBar")
    if castSettings ~= nil and castSettings.enabled then
        guard:Run(function()
            capturedAnchors.focusCastBar = nil
            ApplySpellBarOverride("focusCastBar", GlobalFrame("FocusFrameSpellBar"), castSettings)
        end)
    end
end

---@param bar any
function Overrides.OnUpdateGridLayout(bar)
    if db == nil or not db.barPadding.enabled then
        return
    end
    if MultiBarBottomRight == nil or bar ~= MultiBarBottomRight then
        return
    end
    Overrides.ApplyBarPadding(bar, db.barPadding)
end

--- Re-applies a bar's grid with separate horizontal/vertical padding, using
--- the same public layout utilities Blizzard uses. Containers are plain
--- frames (the secure buttons inside are never re-pointed), so this is safe
--- in and out of combat.
---@param bar any
---@param settings VersaUIPaddingOverrideSettings
function Overrides.ApplyBarPadding(bar, settings)
    if bar == nil or bar.shownButtonContainers == nil or not bar.numRows or bar.numRows < 1 then
        return
    end
    local minPadding = bar.minButtonPadding or 2
    local paddingX = math.max(settings.paddingX, minPadding)
    local paddingY = math.max(settings.paddingY, minPadding)
    local count = #bar.shownButtonContainers
    local stride = math.ceil(count / bar.numRows)
    local xMultiplier = bar.addButtonsToRight and 1 or -1
    local yMultiplier = bar.addButtonsToTop and 1 or -1
    local layout
    if bar.isHorizontal then
        layout = GridLayoutUtil.CreateStandardGridLayout(stride, paddingX, paddingY, xMultiplier, yMultiplier)
    else
        layout = GridLayoutUtil.CreateVerticalGridLayout(stride, paddingX, paddingY, xMultiplier, yMultiplier)
    end
    local anchorPoint = Overrides.ResolvePaddingAnchor(bar)
    GridLayoutUtil.ApplyGridLayout(
        bar.shownButtonContainers,
        AnchorUtil.CreateAnchor(anchorPoint, bar, anchorPoint),
        layout
    )
    bar:Layout()
end

-- === Mouse look speed (CVar override) ===

--- Parses one C_CVar.GetCVar read into a number, falling back to Blizzard's
--- camera defaults (180 yaw / 90 pitch, the values behind the Mouse Look Speed
--- slider in Blizzard_SettingsDefinitions_Frame/Controls.lua).
---@param raw any raw CVar read (string|nil)
---@param fallback number
---@return number
function Overrides.ParseMouseSpeed(raw, fallback)
    local value = tonumber(raw)
    if value == nil then
        return fallback
    end
    return value
end

--- Reads the live camera speeds. Called once, before VersaUI ever writes them.
---@return VersaUIMouseSpeedCapture
function Overrides.CaptureMouseSpeed()
    return {
        yaw = Overrides.ParseMouseSpeed(C_CVar.GetCVar("cameraYawMoveSpeed"), 180),
        pitch = Overrides.ParseMouseSpeed(C_CVar.GetCVar("cameraPitchMoveSpeed"), 90),
    }
end

--- Writes the override speeds. SetCVar and these CVars are legal from tainted
--- code in combat, and the game slider's 90-270 minimum is a UI-side clamp only
--- (Settings.CreateSliderOptions(90, 270, 10)), so sub-90 values stick. The
--- original values persist in SavedVariables, so a disable restores them even
--- after a reload (SetCVar alone would have persisted our override instead).
---@param settings VersaUIMouseLookSpeedSettings
function Overrides.ApplyMouseLookSpeed(settings)
    if settings.originalYaw == nil or settings.originalPitch == nil then
        local captured = Overrides.CaptureMouseSpeed()
        settings.originalYaw = captured.yaw
        settings.originalPitch = captured.pitch
    end
    SetCVar("cameraYawMoveSpeed", settings.yaw)
    SetCVar("cameraPitchMoveSpeed", settings.pitch)
end

--- Restores the captured original speeds and forgets the capture, so the next
--- enable re-captures whatever is live then.
---@param settings VersaUIMouseLookSpeedSettings
function Overrides.ResetMouseLookSpeed(settings)
    if settings.originalYaw == nil or settings.originalPitch == nil then
        return
    end
    SetCVar("cameraYawMoveSpeed", settings.originalYaw)
    SetCVar("cameraPitchMoveSpeed", settings.originalPitch)
    settings.originalYaw = nil
    settings.originalPitch = nil
end

-- === Hook registration ===

-- Frames we already post-hooked, keyed [frame][method]. Keeps the registration
-- idempotent across the Init and PLAYER_LOGIN passes; double hooks would apply
-- our deltas twice.
local hookedFrames = {} ---@type table<any, table<string, boolean>>

--- Post-hooks one frame method. This must target the frame instance, never the
--- shared mixin table: XML mixin methods are copied onto every frame when it is
--- created (the same key/value copy SecureMixin does in
--- Blizzard_SharedXMLBase/Mixin.lua), so the frames Blizzard already made keep
--- calling their own copy and never see a replaced table entry.
---@param frame any
---@param methodName string
---@param handler fun(...)
local function HookFrameMethod(frame, methodName, handler)
    if frame == nil or frame[methodName] == nil then
        return
    end
    local hooked = hookedFrames[frame]
    if hooked == nil then
        hooked = {}
        hookedFrames[frame] = hooked
    end
    if hooked[methodName] then
        return
    end
    hooked[methodName] = true
    hooksecurefunc(frame, methodName, handler)
end

--- Post-hooks a spell bar's SetPoint: every Blizzard re-anchor ends in one -
--- from the cast-start path, the aura container's managed layout, target
--- switches, whichever internal route - so re-asserting here keeps the
--- override in the same execution and no base-position frame can be painted.
--- Our own applies run with suppressSetPointHook set and never re-enter.
---@param id string
---@param bar any
local function HookSpellBarSetPoint(id, bar)
    HookFrameMethod(bar, "SetPoint", function(hookedBar)
        if suppressSetPointHook or forcedBaseCapture[id] or db == nil or guard == nil then
            return
        end
        local settings = GetFrameSettings(id)
        if settings == nil or not settings.enabled then
            return
        end
        RunFrameWrite(hookedBar, function()
            ApplySpellBarOverride(id, hookedBar, settings)
        end)
    end)
end

--- Post-hooks the nameplate level driver. CompactUnitFrame_UpdatePlayerLevelDiff
--- is a plain global from Blizzard_UnitFrame (Shared/CompactUnitFrame.lua), not a
--- frame method, so one registration covers every pooled/reused plate; re-asserting
--- in the same execution as Blizzard's update is what keeps the hide in place
--- without any per-plate state. Guarded on existence like every other hook target
--- (the function is shared across flavors but may be absent on some).
local hookedUpdatePlayerLevelDiff = false
local function HookNameplateLevelUpdates()
    if hookedUpdatePlayerLevelDiff then
        return
    end
    if _G["CompactUnitFrame_UpdatePlayerLevelDiff"] == nil then
        return
    end
    hookedUpdatePlayerLevelDiff = true
    hooksecurefunc(_G, "CompactUnitFrame_UpdatePlayerLevelDiff", function(frame)
        if db == nil or not db.hideNameplateLevel then
            return
        end
        ApplyNameplateLevelUnitFrame(frame, true)
    end)
end

--- Wires every post-hook onto the live frame instances. Safe to call repeatedly
--- (e.g. again on PLAYER_LOGIN for frames that may appear after Init).
local function HookBlizzardFrames()
    HookSpellBarSetPoint("targetCastBar", GlobalFrame("TargetFrameSpellBar"))
    HookSpellBarSetPoint("focusCastBar", GlobalFrame("FocusFrameSpellBar"))
    HookFrameMethod(FocusFrame, "SetSmallSize", function(focusFrame)
        Overrides.OnFocusSizeChanged(focusFrame)
    end)
    HookFrameMethod(MultiBarBottomRight, "UpdateGridLayout", function(bar)
        Overrides.OnUpdateGridLayout(bar)
    end)
    for _, frame in ipairs(GetFactionColorFrames()) do
        HookFrameMethod(frame, "CheckFaction", function(targetFrame)
            Overrides.OnCheckFaction(targetFrame)
        end)
    end
    for _, entry in ipairs(GetBarEntries()) do
        HookFrameMethod(entry.bar, "SetStatusBarTexture", function(hookedBar)
            OnStatusBarTextureChanged(hookedBar)
        end)
        HookFrameMethod(entry.bar, "SetStatusBarColor", function(hookedBar)
            OnStatusBarTextureChanged(hookedBar)
        end)
    end
    HookFrameMethod(TargetFrame, "UpdateHealthBarVisuals", function()
        OnHealthBarVisualsChanged("target")
    end)
    HookFrameMethod(FocusFrame, "UpdateHealthBarVisuals", function()
        OnHealthBarVisualsChanged("focus")
    end)
    -- PetHitIndicator IS the combat-feedback FontString: CombatFeedback_OnUpdate
    -- rewrites its alpha every tick during a fade, so chase each write back to 0.
    -- The equality check also terminates the re-entry our own write causes.
    local petIndicator = GlobalFrame("PetHitIndicator")
    HookFrameMethod(petIndicator, "SetAlpha", function()
        if db == nil or not db.hideHitIndicator then
            return
        end
        if petIndicator.GetAlpha ~= nil and petIndicator:GetAlpha() ~= 0 then
            petIndicator:SetAlpha(0)
        end
    end)
    HookNameplateLevelUpdates()
    for _, name in ipairs(COOLDOWN_VIEWER_FRAME_NAMES) do
        local viewer = GlobalFrame(name)
        -- Blizzard writes the viewers' alpha on several paths (Edit Mode's
        -- Opacity setting, the managed-frame system's AnimIn/Out when the action
        -- bar override toggles). Chase every write back to 0 while the hide is
        -- active; the equality check terminates the re-entry our own write
        -- causes, and an unreadable alpha is left alone for the same reason.
        HookFrameMethod(viewer, "SetAlpha", function(hookedViewer)
            if db == nil or not db.hideCooldownViewerFrames then
                return
            end
            if not Overrides.ShouldHideCooldownViewerFrame(true, IsCooldownViewerEditing(hookedViewer)) then
                return
            end
            local alpha = ReadFrameAlpha(hookedViewer)
            if alpha ~= nil and alpha ~= 0 then
                hookedViewer:SetAlpha(0)
            end
        end)
        -- RefreshLayout re-acquires the pooled items and re-enables their mouse
        -- motion (OnAcquireItemFrame -> SetTooltipsShown); SetIsEditing flips
        -- Edit Mode (and itself calls RefreshLayout). Re-run the full apply after
        -- both so new items follow the hide and editing restores the trackers.
        HookFrameMethod(viewer, "RefreshLayout", function(hookedViewer)
            if db ~= nil and db.hideCooldownViewerFrames then
                ApplyCooldownViewerFrame(hookedViewer)
            end
        end)
        HookFrameMethod(viewer, "SetIsEditing", function(hookedViewer)
            if db ~= nil and db.hideCooldownViewerFrames then
                ApplyCooldownViewerFrame(hookedViewer)
            end
        end)
    end
end

--- On this client (camelot) the ToT health bar renders a few pixels tall
--- past its slot art - present with Blizzard's own atlas, so it is a layout
--- quirk of the borrowed party-mask ToT template, not a texture-swap
--- artifact. The nudge trims the bar height so the top edge lines up with
--- the slot; the mana bar hangs off the bar's bottom-left and stays put.
--- The stock height is captured once so toggling restores it exactly.
local capturedToTHeights = {} ---@type table<any, number>
local TOT_BAR_NUDGE_PX = 2

local function ApplyToTBarNudge()
    local nudge = db ~= nil and db.totBarNudge == true
    for _, frame in ipairs({ TargetFrame, FocusFrame }) do
        local tot = frame ~= nil and frame.totFrame or nil
        local bar = tot ~= nil and tot.HealthBar or nil
        if bar ~= nil and bar.SetHeight ~= nil then
            if capturedToTHeights[bar] == nil then
                local ok, height = pcall(bar.GetHeight, bar)
                capturedToTHeights[bar] = (ok and not IsSecret(height) and height) or nil
            end
            local base = capturedToTHeights[bar]
            if base ~= nil then
                bar:SetHeight(nudge and (base - TOT_BAR_NUDGE_PX) or base)
            end
        end
    end
end

-- === Public API ===

---@param id string one of Overrides.FEATURES, "petAurasOnTop", "barPadding", "mouseLookSpeed",
---"hidePvpIcon", "hideFocusAuras", "hideHitIndicator", "hideGroupIndicator", "hideRestLoop",
---"hideRoleIcon", "hideNameplateLevel", "hideCooldownViewerFrames", "totBarNudge" or "barTexture"
function Overrides.ApplyFeature(id)
    if db == nil or guard == nil then
        return
    end

    if id == "petAurasOnTop" then
        local enabled = (db.petAurasOnTop == true)
        guard:Run(function()
            ApplyPetAuras(enabled)
        end)
        return
    end

    if id == "barPadding" then
        if db.barPadding.enabled then
            Overrides.ApplyBarPadding(MultiBarBottomRight, db.barPadding)
        else
            MultiBarBottomRight:UpdateGridLayout()
        end
        return
    end

    if id == "factionColorDisabled" then
        ApplyFactionColorToAll(db.factionColorDisabled == true)
        return
    end

    if id == "hidePvpIcon" then
        ApplyPvpIconToAll(db.hidePvpIcon == true)
        return
    end

    if id == "hideFocusAuras" then
        ApplyFocusAurasToAll(db.hideFocusAuras == true)
        return
    end

    if id == "hideHitIndicator" then
        ApplyHitIndicator(db.hideHitIndicator == true)
        return
    end

    if id == "hideGroupIndicator" then
        ApplyGroupIndicator(db.hideGroupIndicator == true)
        return
    end

    if id == "hideRestLoop" then
        ApplyRestLoop(db.hideRestLoop == true)
        return
    end

    if id == "hideRoleIcon" then
        ApplyRoleIcon(db.hideRoleIcon == true)
        return
    end

    if id == "hideNameplateLevel" then
        ApplyNameplateLevelToAllPlates(db.hideNameplateLevel == true)
        return
    end

    if id == "hideCooldownViewerFrames" then
        ApplyCooldownViewerFramesToAll()
        return
    end

    if id == "totBarNudge" then
        ApplyToTBarNudge()
        return
    end

    if id == "barTexture" then
        if db.barTexture.enabled then
            ApplyBarTextureToAll()
        else
            ResetBarTextureToAll()
        end
        return
    end

    if id == "mouseLookSpeed" then
        if db.mouseLookSpeed.enabled then
            Overrides.ApplyMouseLookSpeed(db.mouseLookSpeed)
        else
            Overrides.ResetMouseLookSpeed(db.mouseLookSpeed)
        end
        return
    end

    local settings = GetFrameSettings(id)
    if settings == nil then
        return
    end

    if id == "targetLevel" or id == "focusLevel" then
        local pair = ResolveLevelPair(id)
        if pair == nil then
            return
        end
        guard:Run(function()
            if settings.enabled then
                ApplyLevelPair(id, pair, settings)
            else
                ResetLevelPair(id, pair)
            end
        end)
        return
    end

    local frame = ResolveFrame(id)
    if frame == nil then
        return
    end

    if settings.enabled then
        if id == "targetCastBar" or id == "focusCastBar" or id == "petCastBar" then
            RunFrameWrite(frame, function()
                if id == "petCastBar" then
                    ApplyAbsoluteOverride(id, frame, settings)
                else
                    ApplySpellBarOverride(id, frame, settings)
                end
            end)
        else
            RunFrameWrite(frame, function()
                ApplyAbsoluteOverride(id, frame, settings)
            end)
        end
    else
        guard:Run(function()
            ResetToCaptured(id, frame)
        end)
    end
end

function Overrides.ApplyAll()
    if db == nil then
        return
    end
    for _, id in ipairs(Overrides.FEATURES) do
        local settings = GetFrameSettings(id)
        if settings ~= nil and settings.enabled then
            Overrides.ApplyFeature(id)
        end
    end
    if db.petAurasOnTop then
        Overrides.ApplyFeature("petAurasOnTop")
    end
    if db.factionColorDisabled then
        ApplyFactionColorToAll(true)
    end
    if db.hidePvpIcon then
        ApplyPvpIconToAll(true)
    end
    if db.hideFocusAuras then
        ApplyFocusAurasToAll(true)
    end
    if db.hideHitIndicator then
        ApplyHitIndicator(true)
    end
    if db.hideGroupIndicator then
        ApplyGroupIndicator(true)
    end
    if db.hideRestLoop then
        ApplyRestLoop(true)
    end
    if db.hideRoleIcon then
        ApplyRoleIcon(true)
    end
    if db.hideNameplateLevel then
        ApplyNameplateLevelToAllPlates(true)
    end
    if db.hideCooldownViewerFrames then
        ApplyCooldownViewerFramesToAll()
    end
    if db.barPadding.enabled then
        Overrides.ApplyFeature("barPadding")
    end
    if db.mouseLookSpeed.enabled then
        Overrides.ApplyFeature("mouseLookSpeed")
    end
    if db.barTexture.enabled then
        Overrides.ApplyFeature("barTexture")
    end
    ApplyToTBarNudge()
end

--- Prints the runtime facts about the spell bars the override engine depends
--- on, for diagnosing client builds whose behavior drifts from the reference
--- dump. Secret-safe: managed layout state is reported as <secret> instead of
--- erroring. Usage: /versaui debug
function Overrides.DumpSpellBarDiagnostics()
    for _, id in ipairs({ "targetCastBar", "focusCastBar" }) do
        local frame = ResolveFrame(id)
        if frame == nil then
            print("|cffa335eeVersaUI:|r " .. id .. ": frame missing")
        else
            local anchor = "none"
            local numPoints = frame:GetNumPoints()
            if IsSecret(numPoints) then
                anchor = "<secret>"
            elseif numPoints > 0 then
                local point, relativeTo, relativePoint, x, y = frame:GetPoint(1)
                if IsSecret(point) or IsSecret(relativePoint) or IsSecret(x) or IsSecret(y) then
                    anchor = "<secret>"
                else
                    local relativeName = "nil"
                    if relativeTo ~= nil and relativeTo.GetName ~= nil then
                        relativeName = tostring(relativeTo:GetName() or "<anonymous>")
                    end
                    anchor = string.format(
                        "%s %s %s (%s, %s)",
                        tostring(point),
                        relativeName,
                        tostring(relativePoint),
                        tostring(x),
                        tostring(y)
                    )
                end
            end
            print(
                string.format(
                    "|cffa335eeVersaUI:|r %s name=%s AdjustPosition=%s hooked=%s scale=%s anchor: %s",
                    id,
                    tostring(frame:GetName()),
                    type(frame.AdjustPosition),
                    tostring(hookedFrames[frame] ~= nil and hookedFrames[frame].AdjustPosition == true),
                    string.format("%.2f", frame:GetScale() or 0),
                    anchor
                )
            )
        end
    end
end

--- Renders a region's screen-space rect as "left,bottom w×h", secret-safe.
---@param region any|nil
---@return string
local function RectString(region)
    if region == nil or IsSecret(region) then
        return "<secret>"
    end
    local okL, left = pcall(region.GetLeft, region)
    local okB, bottom = pcall(region.GetBottom, region)
    local okW, width = pcall(region.GetWidth, region)
    local okH, height = pcall(region.GetHeight, region)
    if
        not okL
        or not okB
        or not okW
        or not okH
        or IsSecret(left)
        or IsSecret(bottom)
        or IsSecret(width)
        or IsSecret(height)
    then
        return "<secret>"
    end
    return string.format("%.1f,%.1f %.1fx%.1f", left, bottom, width, height)
end

--- Prints the runtime facts about every bar-texture entry: whether the bar
--- resolved, whether VersaUI's replacement fill is installed, what content
--- the current fill shows, its alpha, and which sizes bar/fill/mask have.
--- For diagnosing per-frame drift (e.g. a mask not matching its bar).
--- Secret-safe: managed state is reported as <secret> instead of erroring.
function Overrides.DumpBarTextureDiagnostics()
    if db == nil or guard == nil then
        return
    end
    for _, entry in ipairs(GetBarEntries()) do
        local bar = entry.bar
        local name = "<anon>"
        if bar.GetName ~= nil then
            name = tostring(bar:GetName() or bar:GetDebugName() or "<anon>")
        end
        local fill = appliedBarFills[bar]
        local current = bar.GetStatusBarTexture ~= nil and bar:GetStatusBarTexture() or nil
        local slotIsOurs = false
        local tex = "<none>"
        local fillAlpha = "<secret>"
        if current ~= nil and not IsSecret(current) then
            slotIsOurs = current == fill
            if current.GetTexture ~= nil then
                local ok, value = pcall(current.GetTexture, current)
                tex = ok and tostring(value) or "<error>"
            end
            if current.GetAlpha ~= nil then
                local ok, a = pcall(current.GetAlpha, current)
                fillAlpha = ok and string.format("%.2f", a) or "<error>"
            end
        end
        local mask = GetBarMaskTexture(bar, entry.isHealth)
        local maskSize = "<none>"
        if mask ~= nil and not IsSecret(mask) and mask.GetWidth ~= nil and mask.GetHeight ~= nil then
            local okW, w = pcall(mask.GetWidth, mask)
            local okH, h = pcall(mask.GetHeight, mask)
            if okW and okH and not IsSecret(w) and not IsSecret(h) then
                maskSize = string.format("%.1fx%.1f", w, h)
            end
        end
        print(
            string.format(
                "|cffa335eeVersaUI:|r %s unit=%s health=%s ours=%s slotIsOurs=%s atlasMask=%s tex=%s fillAlpha=%s\n  bar@%s fill@%s mask@%s (%s)",
                name,
                entry.unit,
                tostring(entry.isHealth),
                tostring(fill ~= nil),
                tostring(slotIsOurs),
                tostring(appliedBarAtlasMasks[bar] ~= nil),
                tex,
                fillAlpha,
                RectString(bar),
                RectString(current),
                RectString(mask),
                maskSize
            )
        )
    end
end

--- Prints the runtime facts about the cooldown viewers: whether each resolved
--- and carries the three post-hooks, its Edit Mode state, alpha and protection,
--- its item count and the first item's alpha. For diagnosing a toggle that
--- appears to do nothing (hook misses, alpha writers we do not chase).
--- Secret-safe: unreadable values print <secret>.
function Overrides.DumpCooldownViewerDiagnostics()
    ---@param object any|nil
    ---@param method string
    ---@return any
    local function Call(object, method)
        if object == nil or object[method] == nil then
            return nil
        end
        local ok, result = pcall(object[method], object)
        if not ok then
            return nil
        end
        return result
    end

    ---@param value any
    ---@return string
    local function Describe(value)
        if value == nil then
            return "nil"
        end
        if IsSecret(value) then
            return "<secret>"
        end
        return tostring(value)
    end

    local header = "|cffa335eeVersaUI:|r "
    for _, name in ipairs(COOLDOWN_VIEWER_FRAME_NAMES) do
        local viewer = GlobalFrame(name)
        if viewer == nil then
            print(header .. name .. ": frame missing")
        else
            local hooked = hookedFrames[viewer] or {}
            local items = viewer.GetItemFrames ~= nil and viewer:GetItemFrames() or {}
            local item = items[1]
            print(
                string.format(
                    "%s%s: editing=%s alpha=%s protected=%s shown=%s items=%d hooks(alpha=%s refresh=%s editing=%s) item1Alpha=%s",
                    header,
                    name,
                    tostring(IsCooldownViewerEditing(viewer)),
                    Describe(ReadFrameAlpha(viewer)),
                    Describe(Call(viewer, "IsProtected")),
                    Describe(Call(viewer, "IsShown")),
                    #items,
                    tostring(hooked.SetAlpha == true),
                    tostring(hooked.RefreshLayout == true),
                    tostring(hooked.SetIsEditing == true),
                    Describe(item ~= nil and ReadFrameAlpha(item) or nil)
                )
            )
        end
    end
end

--- Wires events and post-hooks. Called once from bootstrap on ADDON_LOADED.
---@param overridesDB VersaUIOverridesConfig
function Overrides.Init(overridesDB)
    db = overridesDB
    local Guard = VersaUI.guard
    guard = Guard.New(function()
        return InCombatLockdown()
    end)

    local eventFrame = CreateFrame("Frame", "VersaUIOverridesEventFrame", UIParent)
    eventFrame:RegisterEvent("PLAYER_LOGIN")
    eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    eventFrame:RegisterEvent("EDIT_MODE_LAYOUTS_UPDATED")
    eventFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
    eventFrame:RegisterEvent("PLAYER_FOCUS_CHANGED")
    eventFrame:RegisterEvent("UNIT_FACTION")
    eventFrame:RegisterEvent("UNIT_DISPLAYPOWER")
    eventFrame:RegisterUnitEvent("UNIT_TARGET", "target", "focus")
    eventFrame:RegisterEvent("UNIT_SPELLCAST_START")
    eventFrame:RegisterEvent("UNIT_SPELLCAST_CHANNEL_START")
    eventFrame:RegisterUnitEvent("UNIT_AURA", "target", "focus")
    eventFrame:RegisterUnitEvent("UNIT_CLASSIFICATION_CHANGED", "target", "focus")
    eventFrame:SetScript("OnEvent", function(_, event, unit)
        if event == "PLAYER_LOGIN" or event == "EDIT_MODE_LAYOUTS_UPDATED" then
            HookBlizzardFrames()
            Overrides.ApplyAll()
        elseif event == "PLAYER_REGEN_ENABLED" then
            guard:FlushPending()
        elseif event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_CHANNEL_START" then
            if unit == "target" or unit == "focus" then
                ReapplySpellBarsNextTick()
            end
        elseif event == "UNIT_AURA" or event == "UNIT_CLASSIFICATION_CHANGED" then
            -- Aura container and classification switches re-anchor the bar.
            if unit == "target" or unit == "focus" then
                ReapplySpellBarsNextTick()
            end
        elseif event == "PLAYER_TARGET_CHANGED" or event == "PLAYER_FOCUS_CHANGED" then
            ReapplySpellBarsNextTick()
            -- Not every flavor recolors through CheckFaction, so re-whiten on
            -- the unit-change events themselves.
            if db ~= nil and db.factionColorDisabled then
                ApplyFactionColorToAll(true)
            end
            if db ~= nil and db.hidePvpIcon then
                ApplyPvpIconToAll(true)
            end
            if db ~= nil and db.hideFocusAuras then
                ApplyFocusAurasToAll(true)
            end
            if db ~= nil and db.hideHitIndicator then
                ApplyHitIndicator(true)
            end
            if db ~= nil and db.hideGroupIndicator then
                ApplyGroupIndicator(true)
            end
            if db ~= nil and db.hideRestLoop then
                ApplyRestLoop(true)
            end
            if db ~= nil and db.hideRoleIcon then
                ApplyRoleIcon(true)
            end
            if db ~= nil and db.barTexture.enabled then
                ApplyBarTextureToAll()
            end
        elseif event == "UNIT_FACTION" then
            if db ~= nil and db.factionColorDisabled then
                ApplyFactionColorToAll(true)
            end
            if db ~= nil and db.hidePvpIcon then
                ApplyPvpIconToAll(true)
            end
            if db ~= nil and db.hideFocusAuras then
                ApplyFocusAurasToAll(true)
            end
            if db ~= nil and db.hideHitIndicator then
                ApplyHitIndicator(true)
            end
            if db ~= nil and db.hideGroupIndicator then
                ApplyGroupIndicator(true)
            end
            if db ~= nil and db.hideRestLoop then
                ApplyRestLoop(true)
            end
            if db ~= nil and db.hideRoleIcon then
                ApplyRoleIcon(true)
            end
        elseif event == "UNIT_TARGET" then
            -- The ToT frames follow the target's/focus's target; recolor so
            -- class-color mode and the NPC fallback track the new unit.
            if db ~= nil and db.barTexture.enabled then
                ApplyBarTextureToAll()
            end
        elseif event == "UNIT_DISPLAYPOWER" then
            if
                db ~= nil
                and db.barTexture.enabled
                and (
                    unit == "player"
                    or unit == "target"
                    or unit == "focus"
                    or unit == "targettarget"
                    or unit == "focustarget"
                )
            then
                ApplyBarTextureToAll()
            end
        end
    end)

    HookBlizzardFrames()
end

return Overrides
