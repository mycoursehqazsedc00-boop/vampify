-- Vampify -- which Vampirism sources the player is wearing.
--
-- Vampirism is not a stat field but a passive item spell (45420-45424 = 1-5%), so it can only be
-- read from the RENDERED tooltip.
--
-- THE TRAP: item-borne and enchant-borne sources use DISJOINT wording --
--   item:    "1% of damage dealt is returned as healing."
--   enchant: "Increase vampirism by 1%."        (Enchant Bracer/Boots - Vampirism, 57146/57148)
-- Matching only the first phrase would silently miss every enchant. A single item can carry both,
-- so never stop at the first match in a slot.

VampifyDetect = {}
local D = VampifyDetect

-- Known Turtle WoW item passive Vampirism spell IDs (1%..5%, from core/const.lua C.SPELL_IDS).
-- Used by the Nampower fast-path (GetEquippedItems + GetItemStatsField("spellID")) so item-borne
-- Vampirism is detected immediately and independent of client locale.
local ITEM_SPELL_PCT = {
    [45420] = 1,
    [45421] = 2,
    [45422] = 3,
    [45423] = 4,
    [45424] = 5,
}

-- Known Turtle WoW permanent Vampirism enchant IDs (from tortoise-wow spell_template EffectMiscValue):
--   3011: Enchant Bracer/Boots - Vampirism (+1%, spells 57146 / 57148)
--   3012: Sigil of Leeching (+2% shoulder enchant, spell 57155)
local ENCHANT_ID_PCT = {
    [3011] = 1,
    [3012] = 2,
}

-- Known Turtle WoW temporary Vampirism buff spell IDs (verified in tortoise-wow spell_template):
--   51001: Vampirism 5 (+5%, uses spell_vampirism)
--   51783: Vampiric Aura (+5%)
--   44086: Mark of Greymane (+5%)
--   51697: Felstone (+4%, Warlock)
local BUFF_SPELL_PCT = {
    [51001] = 5,
    [51783] = 5,
    [44086] = 5,
    [51697] = 4,
}
local BUFF_SPELL_NAME = {
    [51001] = "Vampirism 5",
    [51783] = "Vampiric Aura",
    [44086] = "Mark of Greymane",
    [51697] = "Felstone",
}
local BUFF_SPELL_LIST = { 51001, 51783, 44086, 51697 }
D.BUFF_SPELL_PCT = BUFF_SPELL_PCT

-- Pure: accessors are injected, so this is WoW-free and offline-testable.
function D.scan(getLink, setTooltip, readLines, getNampowerSlot)
    local out = {}
    for slot = 1, 19 do
        local npItemPct, npEnchantPct, hasUnknownEnchant
        if getNampowerSlot then
            npItemPct, npEnchantPct, hasUnknownEnchant = getNampowerSlot(slot)
        end
        if npItemPct and npItemPct > 0 then
            table.insert(out, { slot = slot, percent = npItemPct, kind = "item" })
        end
        if npEnchantPct and npEnchantPct > 0 then
            table.insert(out, { slot = slot, percent = npEnchantPct, kind = "enchant" })
        end
        -- Skip tooltip scan if Nampower already identified the item's Vampirism spell and there is
        -- no unknown permanent enchant left to inspect.
        if not (npItemPct and npItemPct > 0 and not hasUnknownEnchant) then
            local link = getLink(slot)
            if link then
                setTooltip(link)
                local lines = readLines(slot) or {}
                for i = 1, table.getn(lines) do
                    local text = lines[i]
                    if text then
                        local low = string.lower(text)
                        local _, _, pct = string.find(low, "(%d+)%%")
                        if pct then
                            if string.find(low, "returned as healing", 1, true) then
                                if not (npItemPct and npItemPct > 0) then
                                    table.insert(out, { slot = slot, percent = tonumber(pct), kind = "item" })
                                end
                            elseif string.find(low, "vampirism", 1, true) then
                                if not (npEnchantPct and npEnchantPct > 0) then
                                    table.insert(out, { slot = slot, percent = tonumber(pct), kind = "enchant" })
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return out
end

-- SetHyperlink in 1.12 needs the BARE "item:id:enchant:suffix:unique" form. Handing it the full
-- link (with |cff..|Hitem:..|h[Name]|h|r) fails with "Unknown link type" -- confirmed in-game
-- 2026-08-10, where it failed on all 19 equipped slots at once and the detector therefore reported
-- "no sources" for gear that was plainly equipped. This is a known trap already documented by a
-- companion telemetry addon's instrumentation; this addon reproduced the bug by porting the pure
-- scan but rewriting the wiring. Pure, so the extraction itself is covered by tests.
function D.bareLink(link)
    if type(link) ~= "string" then return nil end
    local _, _, bare = string.find(link, "(item:%d+:%d+:%d+:%d+)")
    if bare then return bare end
    -- Some links carry fewer fields.
    local _, _, loose = string.find(link, "(item:%d+[:%d]*)")
    return loose or link
end

function D.summarise(sources)
    local sum, n = 0, table.getn(sources)
    for i = 1, n do sum = sum + (sources[i].percent or 0) end
    return sum / 100, n
end

-- ---- WoW wiring ------------------------------------------------------------------------------

local gearSources, activeBuffs, sources, epoch, listeners = {}, {}, {}, 0, {}
local auraBuf = {}   -- reusable buffer for ClassicAPI v1.24.3 C_UnitAuras.GetPlayerAuraBySpellID
local tip, pending

local function commitSources()
    local merged = {}
    for i = 1, table.getn(gearSources) do
        table.insert(merged, gearSources[i])
    end
    for i = 1, table.getn(BUFF_SPELL_LIST) do
        local id = BUFF_SPELL_LIST[i]
        if activeBuffs[id] then
            table.insert(merged, {
                slot    = 0,
                spellId = id,
                percent = BUFF_SPELL_PCT[id],
                kind    = "buff",
                name    = BUFF_SPELL_NAME[id],
            })
        end
    end
    sources = merged
    epoch = epoch + 1
    for i = 1, table.getn(listeners) do listeners[i](sources, epoch) end
end

-- Snapshot currently active temporary Vampirism buffs on the player (for login /reload).
-- Returns true if the active buff set changed.
local function scanBuffs()
    local found = {}
    if C_UnitAuras and type(C_UnitAuras.GetPlayerAuraBySpellID) == "function" then
        for i = 1, table.getn(BUFF_SPELL_LIST) do
            local id = BUFF_SPELL_LIST[i]
            local ok, data = pcall(C_UnitAuras.GetPlayerAuraBySpellID, id, auraBuf)
            if ok and data then found[id] = true end
        end
    elseif SUPERWOW_VERSION ~= nil and UnitBuff then
        for i = 1, 32 do
            local tex, _, id = UnitBuff("player", i)
            if not tex then break end
            if id and BUFF_SPELL_PCT[id] then found[id] = true end
        end
    elseif type(GetUnitField) == "function" then
        local ok, auras = pcall(GetUnitField, "player", "aura")
        if ok and type(auras) == "table" then
            for i = 1, table.getn(auras) do
                local id = auras[i]
                if id and BUFF_SPELL_PCT[id] then found[id] = true end
            end
        end
    else
        return false
    end

    local changed = false
    for i = 1, table.getn(BUFF_SPELL_LIST) do
        local id = BUFF_SPELL_LIST[i]
        local was = activeBuffs[id] and true or false
        local now = found[id] and true or false
        if was ~= now then
            activeBuffs[id] = now or nil
            changed = true
        end
    end
    return changed
end

local function ensureTip()
    if tip then return tip end
    -- Created ONCE at module scope: frame handles are finite. Owned by WorldFrame rather than
    -- UIParent, which can flash visible on /reload. Never the global GameTooltip -- that fires
    -- every other addon's OnTooltipSetItem hooks 19 times per rescan.
    tip = CreateFrame("GameTooltip", "VampifyScanTooltip", nil, "GameTooltipTemplate")
    tip:SetOwner(WorldFrame, "ANCHOR_NONE")
    return tip
end

local lineBuf = {}
local function readLines()
    -- The tooltip's FontStrings are REUSED, so ClearLines() before each SetHyperlink is what keeps
    -- the previous item's text out of this scan, and NumLines() bounds the read to real lines.
    --
    -- Deliberately NOT filtered on fs:IsVisible(): this tooltip is owned by WorldFrame with
    -- ANCHOR_NONE and is never shown, so its FontStrings report invisible even when their text is
    -- current. Filtering on visibility would silently return zero lines for every item -- the same
    -- silent-zero failure mode as the bare-link bug above. A companion capture addon's proven
    -- detector does not filter either.
    -- Filled DENSELY with table.insert: GetText() returns nil for a blank line, and an indexed
    -- assignment would leave a hole. table.getn on a table with holes is undefined in Lua 5.0, and
    -- D.scan bounds its loop with exactly that -- so a hole could truncate the scan before the
    -- Vampirism line and lose the source silently.
    VampifyConst.resetList(lineBuf)   -- see the comment there: nil-ing indices is not enough in 5.0
    local n = tip:NumLines()
    for i = 1, n do
        local fs = getglobal("VampifyScanTooltipTextLeft"..i)
        local t = fs and fs:GetText()
        if t then table.insert(lineBuf, t) end
    end
    return lineBuf
end

local emptyScan
local retries = 0
local function doScan()
    ensureTip()
    emptyScan = false
    -- Nampower fast-path: snapshot equipped itemIds/enchantIds once per scan (GetEquippedItems
    -- returns a reusable table, so read values before any other Nampower call).
    local npEquip = nil
    if type(GetEquippedItems) == "function" and type(GetItemStatsField) == "function" then
        local ok, eq = pcall(GetEquippedItems, "player")
        if ok and type(eq) == "table" then
            npEquip = {}
            for s = 1, 19 do
                local info = eq[s]
                if info and info.itemId and info.itemId > 0 then
                    local enchId = info.permanentEnchantId or 0
                    npEquip[s] = {
                        itemId = info.itemId,
                        enchantPct = ENCHANT_ID_PCT[enchId],
                        hasUnknownEnchant = (enchId > 0 and not ENCHANT_ID_PCT[enchId]) and true or false,
                    }
                end
            end
        end
    end
    local function getNampowerSlot(slot)
        if not npEquip then return nil, nil, false end
        local info = npEquip[slot]
        if not info then return nil, nil, false end
        local ok, spellIds = pcall(GetItemStatsField, info.itemId, "spellID")
        local itemPct = nil
        if ok and type(spellIds) == "table" then
            for i = 1, table.getn(spellIds) do
                local pct = ITEM_SPELL_PCT[spellIds[i]]
                if pct then itemPct = pct; break end
            end
        end
        return itemPct, info.enchantPct, info.hasUnknownEnchant
    end
    local found = D.scan(
        function(slot) return GetInventoryItemLink("player", slot) end,
        function(link)
            tip:ClearLines()                        -- mandatory, see readLines()
            tip:SetOwner(WorldFrame, "ANCHOR_NONE") -- re-assert in case another addon stole it
            local bare = D.bareLink(link)
            if not bare then emptyScan = true return end
            -- pcall: one unparseable link must not abort the whole 19-slot scan. Without this the
            -- error propagates out of OnUpdate, doScan never reaches its epoch bump, and the addon
            -- sits at zero sources forever while throwing an error every time gear changes.
            if not pcall(function() tip:SetHyperlink(bare) end) then emptyScan = true return end
            -- An uncached item renders nothing; SetHyperlink itself asks the server for it.
            -- When ClassicAPI is present, also call C_Item.RequestLoadItemDataByID to warm the cache.
            if tip:NumLines() == 0 then
                emptyScan = true
                if C_Item and type(C_Item.RequestLoadItemDataByID) == "function" then
                    local _, _, itemId = string.find(bare, "^item:(%d+)")
                    if itemId then pcall(C_Item.RequestLoadItemDataByID, tonumber(itemId)) end
                end
            end
        end,
        readLines,
        getNampowerSlot)
    if emptyScan then
        -- A slot rendered nothing, so this scan cannot distinguish "no Vampirism" from "item not
        -- cached yet" -- waits of ~25 s have been observed. Retry rather than commit a zero.
        --
        -- The condition is emptyScan ALONE, deliberately: what a still-cold slot might be carrying
        -- has nothing to do with what the other slots already yielded. An earlier version also
        -- required `table.getn(found) == 0`, which disarmed the retry the moment ONE source warmed
        -- up -- so a player wearing an item plus a bracer enchant committed the item alone and ran
        -- the rest of the session on a percentage and a per-hit floor that were both too low. That
        -- is invisible from the inside: the rows, the session total and the accumulator all agree
        -- on the understated figure, so no invariant can catch it.
        --
        -- This covers the COLD START too, where `sources` is still empty and committing would leave
        -- the addon dormant for the whole session (5.11) until the next gear change.
        --
        -- Cost of the wider condition: a slot that can NEVER render (an unparseable link hitting the
        -- pcall above) now spends the full retry budget before every commit. Bounded by the cap
        -- below, and the previously committed `sources` stay live throughout -- only a cold start
        -- has nothing to fall back on.
        retries = retries + 1
        if retries <= 40 then return false end     -- ~40 * 0.2 s, then accept reality
    end
    retries = 0
    gearSources = found
    scanBuffs()
    commitSources()
    return true
end

function D.getSources() return sources end
function D.getEpoch()   return epoch end
function D.onChange(fn) table.insert(listeners, fn) end

-- Cheap change detection: UNIT_INVENTORY_CHANGED fires constantly (bags, ammo, durability), so
-- compare the 19 links first and only pay for a tooltip parse on a real change.
local lastLinks = {}
local function linksChanged()
    local changed = false
    for slot = 1, 19 do
        local l = GetInventoryItemLink("player", slot)
        if l ~= lastLinks[slot] then lastLinks[slot] = l; changed = true end
    end
    return changed
end

if CreateFrame then
    local f = CreateFrame("Frame", "VampifyDetectFrame")
    local timerArmed = false
    local scheduleScan

    local function onDetectUpdate()
        if not pending then
            this:SetScript("OnUpdate", nil)
            return
        end
        pending = pending + arg1
        if pending < 0.2 then return end
        pending = nil
        if not doScan() then
            pending = 0   -- uncached tooltip: try again shortly
        else
            this:SetScript("OnUpdate", nil)
        end
    end

    local function runTimerScan()
        timerArmed = false
        if not doScan() then
            scheduleScan()   -- uncached tooltip: try again shortly
        end
    end

    scheduleScan = function()
        if C_Timer and type(C_Timer.After) == "function" then
            if not timerArmed then
                timerArmed = true
                C_Timer.After(0.2, runTimerScan)
            end
        else
            pending = 0
            f:SetScript("OnUpdate", onDetectUpdate)
        end
    end

    f:RegisterEvent("PLAYER_ENTERING_WORLD")
    f:RegisterEvent("UNIT_INVENTORY_CHANGED")
    f:RegisterEvent("PLAYER_AURAS_CHANGED")
    if type(GetNampowerVersion) == "function" then
        f:RegisterEvent("BUFF_ADDED_SELF")
        f:RegisterEvent("BUFF_REMOVED_SELF")
    end
    f:SetScript("OnEvent", function()
        if event == "BUFF_ADDED_SELF" then
            local id = tonumber(arg3)
            if id and BUFF_SPELL_PCT[id] and not activeBuffs[id] then
                activeBuffs[id] = true
                commitSources()
            end
            return
        elseif event == "BUFF_REMOVED_SELF" then
            local id = tonumber(arg3)
            if id and activeBuffs[id] then
                activeBuffs[id] = nil
                commitSources()
            end
            return
        elseif event == "PLAYER_AURAS_CHANGED" then
            if scanBuffs() then commitSources() end
            return
        end
        if event == "UNIT_INVENTORY_CHANGED" and arg1 ~= "player" then return end
        if not linksChanged() and event ~= "PLAYER_ENTERING_WORLD" then return end
        scheduleScan()   -- coalesce bursts: parse after 0.2s, zero idle OnUpdate
    end)
end
