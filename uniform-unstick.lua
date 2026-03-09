--!--@ module=true

local gui = require('gui')
local overlay = require('plugins.overlay')
local utils = require('utils')
local widgets = require('gui.widgets')
local world = df.global.world
local plotinfo = df.global.plotinfo

local validArgs = utils.invert({
    'all',
    'drop',
    'free',
    'multi',
    'help'
})

-- TODO the plan is to capture this logging for an overview and a detailed report.
-- TODO maybe we want the detailed log and a global table for stat-tracking,
--   then produce an overview/report from the collected stats?
--   then the user can drill down for details.
local function dlog(...)    print(...); end                         -- detailed logging
local function dlogf(...)   dlog(string.format(...)); end           --   same, but like printf
local function log(...)     print(...); end                         -- overview logging
local function logf(...)    log(string.format(...)); end
-- TODO it would be nice to have errors logged in red in the overview log.  possible?  look into pens.
local function errlog(...)  log(...); dfhack.printerr(...); end    -- error logging & dfhack.printerr()
local function errlogf(...) dlog(string.format(...)); end

-- LuaLS typechecking does not support casting to fields of a class.  this is a workaround.
---@alias df.item.id integer
---@alias df.unit.id integer
---@alias df.historical_figure.id integer
---@alias df.squad.id integer

--- copyall(), but adjusts the copy of a DF vector to Lua 1-based indexing, what a pain.  <br>
--- hopefully works on other DF table-ish variable types, or Lua tables for that matter.  <br>
--- tested extensively on DF vectors, not so much on DF arrays.  be careful.
---@nodiscard
---@generic T
---@param vector DFContainer|T[]  # really accepts 'any', but we need to typecheck these ones.
---@return `T`[]                  # 'any', again.
local function copyall_vector(vector)
    local t = copyall(vector)
    ---@cast t -DFContainer
    if utils.is_container(vector)
        ---@cast vector DFContainer
        and #vector > 0
        --  and (tostring(v._type):find('^vector<')         -- these tests are probably
        --      or tostring(v._type):find('%[%d*%]$') )     --   no longer necessary.
    then
        assert(#t == #vector-1)
        assert(t[0] == vector[0])
        assert(t[#vector-1] == vector[#vector-1])
        table.insert(t, 1, t[0])
        t[0] = nil
        assert(#vector == #t)
        assert(t[1] == vector[0])
        assert(t[#vector] == vector[#vector-1])
    end
    return t
end

--- appends the source list or DF container to the destination list.  returns the destination list.
---@generic T
---@param source DFContainer|(T[])
---@param destination `T`[]
---@return T[]
local function table_append(source, destination)
-- TODO maybe: give this a better name.
    assert(type(source) == "table" or utils.is_container(source))
    assert(type(destination) == "table")
    if #source > 0 then
        source = utils.is_container(source) and copyall_vector(source) or source
        local assert_check_1 = #destination + #source
        table.move(source, 1, #source, #destination+1, destination)
        assert(#destination == assert_check_1)
    end
    return destination
end

--- produces an item description similar to `item #12345 '+bronze helm+'`
--- or `item #23456 '(nonexistent item)'`
---@nodiscard
---@param item df.item.id|df.item|nil
---@return string
local function item_description(item)
    assert(df.item:is_instance(item) or math.type(item) == "integer")
    ---@type integer
    local item_id = (math.type(item) == "integer" and item) or (item and df.item.is_instance(item) and item.id) or -1
    item = (math.type(item) == "integer" and df.item.find(item)) or (item and df.item.is_instance(item) and item) or nil
    ---@cast item -df.item.id
    local desc = string.format("item #%d '%s'", item_id, item and dfhack.items.getDescription(item, 0, true) or "(nonexistent item)")
    local gref = (item) and (item.flags.artifact) and dfhack.items.getGeneralRef(item, df.general_ref_type.IS_ARTIFACT) or nil
    local artifact = (gref) and gref:getArtifact() or nil
    local artname = (artifact) and (' (' .. dfhack.translation.translateName(artifact.name) .. ')') or ''
    desc = desc .. artname
    return desc
end

---@nodiscard
---@param item df.item
---@return df.coord?
local function get_visible_item_pos(item)
    local x, y, z = dfhack.items.getPosition(item)
    if not x or not y or not z then
        return
    end

    if dfhack.maps.isTileVisible(x, y, z) then
        return xyz2pos(x, y, z)
    end
end

--- map item ids to a list of unit ids.  the unit id list is roughly sorted by the best position
---   to keep posession of the item in case of a double-assignment conflict. <br>
--- this list does not include items in positions without a historical figure assigned. <br>
--- this list links directly to squad position, so is not valid across ticks.  clear it! <br>
---   TODO consider how to change that to be safer.
-- the sorting rules, best to worst:
--   the hf who is explicitly assigned an item,
--   the hf who named a weapon/shield,
--     (even if not a soldier) (TODO correct?)
--   any hfs who are attached to a weapon/shield (only if currently a soldier)
--     (sorted by lowest squad up, lowest position up)
--   then all other hfs who are assigned it, lowest squad up, lowest position up.
---@type table<df.item.id, df.squad_position[]>
Uitems = {}

--- this adds data to the *global variable* Uitems
---@param pos df.squad_position
local function gather_uniform_items(pos)
    --?local count
    local eq = pos.equipment
    for key,slot in pairs(eq.uniform) do
        for k,uniform_spec in ipairs(slot) do
            for idx,item_id in ipairs(uniform_spec.assigned) do
                --?count = count + 1
            end
        end
    end

    for _,special_case in ipairs( { "quiver", "backpack", "flask" } ) do
        local item_id = eq[special_case]
        if item_id ~= -1 then
            --?count = count + 1
        end
    end
end


--- remove an item id from the relevant `items_assigned.*` subvector,
---     and add it to the relevant `items_unassigned.*` subvector. <br>
--- if the item does not exist, the item id is removed from all of the
---     `items_assigned.*` and `items_unassigned.*` subvectors. <br>
--- there are also some special cases which remove the item id from both the relevant
---     `items_assigned.*` subvector and the `items_unassigned.*` subvector. <br>
---@param hf_id df.historical_figure.id     # generally copied from the squad.position.  -1 means no hf.
---@param item_id df.item.id                #
---@param desc string?                      # a unique description of where the item is.
--                                          #   (squad, position, body part, etc.)
local function unasssign_item_id(hf_id, item_id, desc)
--
--  this implementation partially based on `fix-orphaned-equipment.cpp` by `github.com/jczpqf`. thank you!
--
--  TODO maybe: a (probably global variable) list of items to NOT process?
--      I'm leaning toward a map  item_id : { hf_id, hf_id, hf_id, ... } where the *first* hf_id is the
--      best choice for owner.  (named a weapon/shield, has grown attached to a weapon/shield, or simply
--      is first in line when processing squad-by-squad, position-by-position.
--
--  considerations:
--    * named items need special processing, which may need to be done elsewhere.
--      (this does not *seem* to be necessary for items a soldier has grown attached to.)
--      (note: a named item is an `.artifact` but not an `.artifact_mood`.  the artifact has a single
--      family claim which is the hf of the soldier that named the artifact.
--    * for both the named item case and the predecessor "has grown attached to" case, the soldier's
--      `.used_items` (a sorted vector) contains the item, with `.flags.has_grown_attached`.
--    * double-assigned items should remain allocated.
--      (in this case, should the 'assignment count' of the double-assigned item be decremented?)
--      (in particular, I can easily see it happen that an item might have a valid assignment and
--      an assignment to an unoccupied squad/position.)  (solved by the abovementioned map.)
--    * ammo which is assigned to a squad (in `squad.ammo.ammunition.squad_ammo_spec[].assigned[]` )
--          but not assigned to a particular member (in `squad.ammo.ammo_items` and `squad.ammo.ammo_units`
--          can and should be *not* in `squad.ammo.allocated`, but *yes* in `items_assigned.AMMO`.

    assert(math.type(item_id) == "integer")
    assert(type(desc) == "string" or type(desc) == "nil")

    -- TODO we are IGNORING double-assignments.  in this function.  for now.

    local item = df.item.find(item_id)
    desc = ((desc and #desc > 0) and (desc .. ' ') or '') .. item_description(item)
    if item then
        ---@type string
        local key = df.item_type[item:getType()]
        --  hack: when a soldier grows attached to a weapon or shield, or the soldier actually
        --      names the item, it can be forbidden (but it doesn't always happen).
        --      we'll brute-force this case instead of checking forbidden but in hf's inventory vs.
        --      forbidden and in another unit's inventory vs. forbidden and not in any unit's inventory.
        --  hack: flasks/waterskins also often end up forbidden for unknown reasons.
        if (key == "WEAPON" or key == "SHIELD" or key == "FLASK") and item.flags.forbid then
            dlogf("  INFO: special case: %s: unforbidding %s", key, desc)
            item.flags.forbid = false
        end
        dlogf("  unassigning %s", desc)

        if not (utils.erase_sorted(plotinfo.equipment.items_assigned[key], item_id)) then
            dlogf("  INFO: unexpectedly, %s\n    was not in the items_assigned.%s vector.",
               desc, key)
        end

        --  special cases:
        --  * TODO if the item has flags.in_building set, it should not be in either assigned
        --      or unassigned.  (in the base game, this can happen for displayed items.
        --      for modded games, it can happen if the item is part of a custom workshop's
        --      build items.  for DFHack, the entomb script can create this state.)
        --  * TODO other item flags.  start with
            --   "items that have any of dump, forbid, garbage_collect, hostile, on_fire, rotten, trader, in_building, construction, owned, removed, encased, or spider_web are excluded"
            -- forbid should be removed from this set.  so should dump, probably.  in_building might allow cheesing removing attached-to/named items.  important?
        --  * DONE if the item was named by a soldier, it should not be in unassigned.
        --      it can be in assigned if it's still part of the soldier's uniform.
        --     (I believe that's true even if the soldier is dead.)
        --      it can also not be in either, that seems to be legal as well.
        --  * DONE if the item is damaged, it is okay to be in unassigned, but it's also okay to not
        --      be in either.  (it's probably not desirable to reassign a damaged piece of armor.)
        --      note: armor items which are damaged in combat to the point that item.wear > 0
        --          are not in either assigned or unassigned.  clothing items which wear out naturally
        --          do remain in unassigned.  (later: not always, it seems.)
        if (item.flags.artifact and not item.flags.artifact_mood)   -- named item case.
            or (item:getWear() > 0)                                 -- damaged item case.
        then    -- silently remove the item id from the items_unassigned subvector.
            utils.erase_sorted(plotinfo.equipment.items_unassigned[key], item_id)

        elseif not (utils.insert_sorted(plotinfo.equipment.items_unassigned[key], item_id)) then
            dlogf("  INFO: unexpectedly, %s\n    was already in the items_unassigned.%s vector.",
               desc, key)
        end

    else    -- item does not exist.
        local found = false
        --  this is slow-ish because it binary searches 16 (or so) vectors potentially
        --      containing hundreds or thousands of item ids each.  happily, it's a rare case.
        for _,items_vec in ipairs({ "items_assigned", "items_unassigned" }) do
            for key,vec in pairs(plotinfo.equipment[items_vec]) do
                local success = (#vec ~= 0) and (utils.erase_sorted(vec, item_id))
                if success then
                    dlogf("  removing %s\n    from %s.%s.", desc, items_vec, key)
                    found = true
                end
            end
        end
        if not found then
            dlogf("  INFO: %s\n    was not found in any items_assigned or items_unassigned vector.",
                desc)
        end
    end
end

--- removes a piece of equipment from a squad position. <br>
--- returns the number of items (0 or 1) removed from the uniform.
---@param pos df.squad_position
---@param item_id df.item.id
---@param desc string?      # descriptive prefix for logging. ex: "squad 123 position 4"
---@return integer
local function remove_item_from_position(pos, item_id, desc)
    local eq = pos.equipment
    for key,slot in pairs(eq.uniform) do
        for k,uniform_spec in ipairs(slot) do
            for idx,assigned_item_id in ipairs(uniform_spec.assigned) do
                if assigned_item_id == item_id then
-- TODO deal with a specified .item : is nil-ing it enough or does the item need modified?
                    local desc = string.format("%s %-8s %s,%s", desc, key, k, idx)
                    unasssign_item_id(pos.occupant, item_id, desc)
                    uniform_spec.assigned:erase(idx)
                    utils.erase_sorted(eq.assigned_items, item_id)
                    return 1
                end
            end
        end
    end

    for _,special_case in ipairs( { "quiver", "backpack", "flask" } ) do
        if eq[special_case] == item_id then
            local desc = string.format("%s %-8s", desc, special_case)
            unasssign_item_id(pos.occupant, item_id, desc)
            eq[special_case] = -1
            utils.erase_sorted(eq.assigned_items, item_id)
            return 1
        end
    end
    return 0
end

--- removes all allocated equipment from a squad position. <br>
--- returns the number of items removed from the uniform, and an unsorted list of the item ids. <br>
---     (these items are not guaranteed to exist.) <br>
--- the squad will not be marked for equipment update. <br>
--- TODO if there is a unit in the fort assigned to the position, it will be flagged for uniform update.
---@param pos df.squad_position
---@param desc string?      # descriptive prefix for logging.  ex: "squad 245 position 4"
---@return integer
---@return df.item.id[]
local function remove_all_items_from_position(pos, desc)
    local eq = pos.equipment
    local count, removed_ids = 0, {}

    for key,slot in pairs(eq.uniform) do
        for k,uniform_spec in ipairs(slot) do
            for idx,item_id in ipairs(uniform_spec.assigned) do
-- TODO deal with a specified .item : is nil-ing it enough or does the item need modified?
                local desc = string.format("%s %-8s %s,%s", desc, key, k, idx)
                unasssign_item_id(pos.occupant, item_id, desc)
                table.insert(removed_ids, item_id)
                utils.erase_sorted(eq.assigned_items, item_id)
                count = count + 1
            end
            uniform_spec.assigned:resize(0)
        end
    end

    for _,special_case in ipairs( { "quiver", "backpack", "flask" } ) do
        local item_id = eq[special_case]
        if item_id ~= -1 then
            local desc = string.format("%s %-8s", desc, special_case)
            unasssign_item_id(pos.occupant, item_id, desc)
            table.insert(removed_ids, item_id)
            eq[special_case] = -1
            utils.erase_sorted(eq.assigned_items, item_id)
            count = count + 1
        end
    end

    -- this should never happen, because we should have purged all if the item ids above.
    -- but old versions of this script did leave this vector populated with garbage, so....
    if #eq.assigned_items > 0 then
        for _, item_id in ipairs(eq.assigned_items) do
            -- TODO complain?
            unasssign_item_id(pos.occupant, item_id, desc)
            table.insert(removed_ids, item_id)
            count = count + 1
        end
        eq.assigned_items:resize(0)
    end

    if count > 0 then
        logf("removed %d items from %s.", count, desc)
    end
    return count, removed_ids
end

---@param squad df.squad
---@param what? string      # flag names from the df.equipment_update enum.  nil == everything.
local function mark_squad_for_equipment_update(squad, what)
    -- default: flag everything for update except 'buildings'.
    what = what or "weapon,armor,shoes,shield,helm,gloves,ammo,pants,backpack,quiver,flask"
    for _,key in ipairs(what:split(',')) do
        squad.ammo.update[key] = true           -- set the squad flags,
        plotinfo.equipment.update[key] = true   -- and the global flags
    end
end

--- removes all items assigned to a squad.  currently this is the squad's ammo. <br>
--- returns the number of items removed from the squad, and an unsorted list of the item ids. <br>
---   (these items are not guaranteed to exist.)
---@param squad df.squad
---@param desc string   # descriptive prefix for logging.  ex: "squad 245 position 4"
---@return integer
---@return df.item.id[]
local function remove_squad_items_from_squad(squad, desc)
    local count = 0
    local removed_ids = {}

    for i,spec in ipairs(squad.ammo.ammunition) do
        for _,id in ipairs(spec.assigned) do
            local desc = desc .. " ammo_spec " .. i
            count = count + 1
            unasssign_item_id(-1, id, desc)
            table.insert(removed_ids, id)
        end
        spec.assigned:resize(0)
    end
    -- the pass through this vector is to catch cases where it got out-of-sync with the
    --   various ammo_spec.assigned vectors.  not sure if this still occurs in practice.
    for i,id in ipairs(squad.ammo.ammo_items) do
        local desc = desc .. " ammo_items"
        if not utils.linear_index(removed_ids, id) then
            count = count + 1
            unasssign_item_id(-1, id, desc)
            table.insert(removed_ids, id)
        end
    end
    squad.ammo.ammo_items:resize(0)
    squad.ammo.ammo_units:resize(0)
    squad.ammo.update.ammo = true

    if count > 0 then
        logf("unassigned %d items from %s, which has no members but had squad-level " ..
            "assigned equipment.", count, desc)
    end
    return count, removed_ids
end

--- returns the number of items removed from uniforms, and an unsorted list of the item ids.
---     (some of these items may not actually exist.)
---@return integer
---@return df.item.id[]
local function purge_equipment_from_all_squads_unoccupied_positions()
    --  so it turns out that *disbanded* squads do have their items properly unassigned.
    --  which is really good because disbanded squads are *deleted* from the squads vector.
    --  so there is no remaining record of what items were assigned to what soldier.
    --      (unless it remains in unit.uniform.uniforms.REGULAR|TRAINING|TRAINING_RANGED, maybe?)
    --      (yes, in fact it does!.)
    local total = 0
    ---@type df.item.id
    local purged_ids = {}

    logf("removing assigned equipment from all unoccupied positions of all squads.")

--[==[  TODO
    for _,id in ipairs(plotinfo.equipment.ammo_items)   do something; end
    for _,ammo_spec in ipairs(plotinfo.equipment.hunter_ammunition) do
        -- not sure if this can legally be a double-allocation with .ammo_items above.
        -- TODO test some hunters already!  it's been months!
        for _,id in ipairs(ammo_spec.assigned) do something; end
    end
    for _,id in ipairs(plotinfo.equipment.work_weapons) do something; end
--]==]

--- TODO explore what happens when a squad with assigned equipment is disbanded.
---     (also, what if there were members in it?  is that possible?)

    for _,squad_id in ipairs(plotinfo.main.fortress_entity.squads) do
        local squad = df.squad.find(squad_id)
        if not squad then
            dlog("WARNING: df.squad.find(%d) failed.", squad_id)
            goto continue_squad
        end
        local desc = "squad " .. squad_id
        local a_position_was_occupied = false

        for i,pos in ipairs(squad.positions) do
            if pos.occupant ~= -1 then
                a_position_was_occupied = true
            else
                local desc = desc .. " unoccupied position " .. i+1
                local count, removed_ids = remove_all_items_from_position(pos, desc)
                table_append(removed_ids, purged_ids)
                total = total + count

                --  disablling this: since we're only removing and making available equipment
                --      from UNoccupied positions, I decided not to flag for equipment update.
                if false and count > 0 then
                    mark_squad_for_equipment_update(squad)
                end
            end
        end

        --  if the squad was completely empty, then also remove squad-level equipment (i.e. ammo).
        if not a_position_was_occupied then
            local count, removed_ids = remove_squad_items_from_squad(squad, desc)
            table_append(removed_ids, purged_ids)
            total = total + count
            --  again, disabling this.
            if false and count > 0 then
                mark_squad_for_equipment_update(squad, "ammo")
            end
        end
        ::continue_squad::
    end

    if total > 0 then
        logf("grand total: unassigned %d items.", total)
    else
        logf("grand total: no items were unassigned from empty positions of uniforms.")
    end
    return total, purged_ids
end

--[=[  TODO this is temp for testing.
do
local a, b = purge_equipment_from_all_squads_unoccupied_positions()
print("purged", a, "equipment items", '#', #b, 'id list:')
for _,id in ipairs(b) do dfhack.print(id, ''); end; print()
return
end
--]=]

--  TODO test retire/unretire fort better.  on my one test, all uniform items are neither in items.assigned.* nor in items_unassigned.*
--  that general case will need to be fixed.

---@nodiscard
---@param unit df.unit
---@return df.squad_position?
local function get_squad_position(unit)
    local squad = df.squad.find(unit.military.squad_id)
    if not squad then
        return
    end

    if squad.entity_id ~= df.global.plotinfo.group_id then
        logf("WARNING: unit %s is a member of a squad from another site!\n" ..
            "This may be preventing them from doing any useful work.\n" ..
            "You can fix this by assigning them to a local squad and then unassigning them.",
            dfhack.units.getReadableName(unit))
        return
    end

    if #squad.positions > unit.military.squad_position then
        return squad.positions[unit.military.squad_position]
    end
end

---returns a list of body parts (by index) that can wear a piece of armor.
---@nodiscard
---@param unit df.unit
---@param item df.item
---@return integer[]  # list of indices into caste(unit).body_info.body_parts
local function bodyparts_that_can_wear(unit, item)
    local bodyparts = {}
    local unitparts = dfhack.units.getCasteRaw(unit).body_info.body_parts

    for bodypart_flag, item_type in pairs({
        HEAD       = df.item_helmst,
        UPPERBODY  = df.item_armorst,
        GRASP      = df.item_glovesst,
        LOWERBODY  = df.item_pantsst,
        STANCE     = df.item_shoesst,
    }) do
        if item._type == item_type then
            for index, part in ipairs(unitparts) do
                if part.flags[bodypart_flag] then
                    table.insert(bodyparts, index)
                end
            end
        end
    end

    return bodyparts
end

---@param unit_name string
---@param labor_name string
local function print_bad_labor(unit_name, labor_name)
    logf("WARNING: unit %s has the %s labor enabled, which conflicts with military uniforms.",
        unit_name, labor_name)
end

---Will figure out which items need to be moved to the floor, returns an item_id to item map
---  and a flag that indicates whether a separator line needs to be printed
---@unit df.unit
---@param args table<string, string|string[]>  # as returned by utils.processArgs()
---@return table<integer, df.item>
---@return boolean
local function process(unit, args)
    local silent = args.all -- Don't print details if we're iterating through all dwarves
    local unit_name = dfhack.units.getReadableName(unit)
    local printed = false

    if not silent then
        logf("Processing unit %s", unit_name)
        printed = true
    end

    -- The return value
    local to_drop = {} -- item id to item object

    -- First get squad position for an early-out for non-military dwarves
    local squad_position = get_squad_position(unit)
    if not squad_position then
        if not silent then
            logf("%s does not have a military uniform.", unit_name)
            printed = true
        end
        return to_drop, printed
    end

    if unit.status.labors.MINE then
        print_bad_labor(unit_name, "mining")
        printed = true
    elseif unit.status.labors.CUTWOOD then
        print_bad_labor(unit_name, "woodcutting")
        printed = true
    elseif unit.status.labors.HUNT then
        print_bad_labor(unit_name, "hunting")
        printed = true
    end

    -- Find all worn items which may be at issue.
    local worn_items = {} -- map of item ids to item objects
    local worn_parts = {} -- map of item ids to body part ids
    for _, inv_item in ipairs(unit.inventory) do
        local item = inv_item.item
        -- Include weapons so we can check we have them later
        if inv_item.mode == df.inv_item_role_type.Worn or
            inv_item.mode == df.inv_item_role_type.Weapon or
            inv_item.mode == df.inv_item_role_type.Strapped or
            inv_item.mode == df.inv_item_role_type.Flask
        then
            worn_items[item.id] = item
            worn_parts[item.id] = inv_item.body_part_id
        end
    end

    -- Now get info about which items have been assigned as part of the uniform
    local uniform_assigned_items = {} -- assigned item ids mapped to item objects
    for _, uniform_slot_specs in ipairs(squad_position.equipment.uniform) do
        for _, uniform_spec in ipairs(uniform_slot_specs) do
            for _, assigned_item_id in ipairs(uniform_spec.assigned) do
                -- Include weapon and shield so we can avoid dropping them, or pull them out of container/inventory later
                uniform_assigned_items[assigned_item_id] = df.item.find(assigned_item_id)
            end
        end
    end
    for _, special_case in ipairs({"quiver", "backpack", "flask"}) do
        local assigned_item_id = squad_position.equipment[special_case]
        if assigned_item_id ~= -1 then
            uniform_assigned_items[assigned_item_id] = df.item.find(assigned_item_id)
        end
    end

    -- Figure out which assigned items are currently not being worn
    -- and if some other unit is carrying the item, unassign it from this unit's uniform

    local present_ids = {} -- map of item ID to item object
    local missing_ids = {} -- map of item ID to item object
    for item_id, item in pairs(uniform_assigned_items) do
        if not worn_items[item_id] then
            if not silent then
                dlogf("%s is missing an assigned item, %s", unit_name, item_description(item))
                printed = true
            end
            if dfhack.items.getGeneralRef(item, df.general_ref_type.UNIT_HOLDER) then
                dlogf("%s cannot equip item: another unit has a claim on %s", unit_name,
                    item_description(item))
                printed = true
                if args.free then
                    dlog("  Removing from uniform")
                    uniform_assigned_items[item_id] = nil
                    remove_item_from_position(squad_position, item_id)
                end
            else
                missing_ids[item_id] = item
                if args.free then
                    to_drop[item_id] = item
                end
            end
        else
            present_ids[item_id] = item
        end
    end

    -- Make the equipment.assigned_items list consistent with what is present in equipment.uniform
    for i=#(squad_position.equipment.assigned_items)-1,0,-1 do
        local assigned_item_id = squad_position.equipment.assigned_items[i]
        if uniform_assigned_items[assigned_item_id] == nil then
            local item = df.item.find(assigned_item_id)
            if item ~= nil then
                dlogf("%s has an improperly assigned item, %s; removing it", unit_name,
                    item_description(item))
            else
                dlogf("%s has a nonexistent item assigned, item # %d; removing it", unit_name,
                    assigned_item_id)
            end
            printed = true
            squad_position.equipment.assigned_items:erase(i)
        end
    end

    -- Figure out which worn items should be dropped

    -- First, figure out which body parts are covered by the uniform pieces we have.
    -- unless --multi is specified, in which we don't care
    local covered = {} -- map of body part id to true/nil
    if not args.multi then
        for item_id, item in pairs(present_ids) do
            -- only the five clothing types can block armor for the bodypart they're worn on.
            if utils.linear_index({ df.item_helmst, df.item_armorst, df.item_glovesst,
                df.item_pantsst, df.item_shoesst }, item._type)
            then
                covered[worn_parts[item_id]] = true
            end
        end
    end

    -- Figure out body parts which should be covered but aren't
    local uncovered = {}
    for _, item in pairs(missing_ids) do
        for _, bp in ipairs(bodyparts_that_can_wear(unit, item)) do
            if not covered[bp] then
                uncovered[bp] = true
            end
        end
    end

    -- Drop clothing (except uniform pieces) from body parts which should be covered but aren't
    for worn_item_id, item in pairs(worn_items) do
        if uniform_assigned_items[worn_item_id] == nil  -- don't drop uniform pieces
            -- only the five clothing types can block armor for the bodypart they're worn on.
            and utils.linear_index({ df.item_helmst, df.item_armorst, df.item_glovesst,
                df.item_pantsst, df.item_shoesst }, item._type)
        then
            if uncovered[worn_parts[worn_item_id]] then
                dlogf("%s potentially has %s blocking a missing uniform item.", unit_name, 
                    item_description(item))
                printed = true
                if args.drop then
                    to_drop[worn_item_id] = item
                end
            end
        end
    end

    return to_drop, printed
end

---@param item_list df.item[]
---@param printed boolean
local function do_drop(item_list, printed)
    if not item_list then
        return
    end

    for _, item in pairs(item_list) do
        local pos = get_visible_item_pos(item)

        -- only drop if the item is on the map and is being held by a unit.
        if not pos then
            errlogf("Could not find drop location for %s", item_description(item))
        elseif dfhack.items.getHolderUnit(item) == nil then
            -- errlogf("Not in inventory: %s", item_description(item))
        else
            if dfhack.items.moveToGround(item, pos) then
                dlogf("Dropped %s", item_description(item))
            else
                errlogf("Could not drop %s", item_description(item))
            end
        end
    end

    -- add a spacing line if there was any output
    if printed then
        dlog()
    end
end

---@param args table<string, string|string[]>  # as returned by utils.processArgs()
local function main(args)
    if args.help then
        print(dfhack.script_help())
        return
    end

    if args.all then
        for _, unit in ipairs(dfhack.units.getCitizens(true)) do
            do_drop(process(unit, args))
        end
    else
        local unit = dfhack.gui.getSelectedUnit()
        if unit then
            do_drop(process(unit, args))
        else
            qerror("Please select a unit if not running with --all")
        end
    end
end

ReportWindow = defclass(ReportWindow, widgets.Window)
ReportWindow.ATTRS {
    frame_title='Equipment conflict report',
    frame={w=100, h=35},
    resizable=true,
    resize_min={w=60, h=20},
    report=DEFAULT_NIL,
}

function ReportWindow:init()
    self:addviews{
        widgets.Label{
            frame={t=0, l=0},
            text_pen=COLOR_YELLOW,
            text='Equipment conflict report:',
        },
        widgets.Panel{
            frame={t=2, b=7},
            subviews={
                widgets.WrappedLabel{
                    frame={t=0},
                    text_to_wrap=self.report,
                },
            },
        },
        widgets.WrappedLabel{
            frame={b=4, h=2, l=0},
            text_pen=COLOR_LIGHTRED,
            text_to_wrap='After resolving conflicts, be sure to click the "Update equipment" button to reassign new equipment!',
            auto_height=false,
        },
        widgets.Panel{
            frame={b=0, w=34, h=3},
            frame_style=gui.FRAME_THIN,
            subviews={
                widgets.HotkeyLabel{
                    label='Try to resolve conflicts',
                    key='CUSTOM_CTRL_T',
                    on_activate=function()
                        dfhack.run_script('uniform-unstick', '--all', '--drop', '--free')
                        self.parent_view:dismiss()
                    end,
                },
            },
        },
    }
end

ReportScreen = defclass(ReportScreen, gui.ZScreenModal)
ReportScreen.ATTRS {
    focus_path='equipreport',
    report=DEFAULT_NIL,
}

function ReportScreen:init()
    self:addviews{ReportWindow{report=self.report}}
end

local MIN_WIDTH = 26

EquipOverlay = defclass(EquipOverlay, overlay.OverlayWidget)
EquipOverlay.ATTRS{
    desc='Adds a link to the equip screen to fix equipment conflicts.',
    default_pos={x=7,y=23},
    default_enabled=true,
    viewscreens='dwarfmode/Squads/Equipment/Default',
    frame={w=MIN_WIDTH, h=1},
    version=1
}

function EquipOverlay:init()
    self:addviews{
        widgets.TextButton{
            view_id='button',
            frame={t=0, w=MIN_WIDTH, r=0, h=1},
            label='Detect conflicts',
            key='CUSTOM_CTRL_T',
            on_activate=self:callback('run_report'),
        },
        widgets.TextButton{
            view_id='button_good',
            frame={t=0, w=MIN_WIDTH, r=0, h=1},
            label='  No conflicts  ',
            text_pen=COLOR_GREEN,
            key='CUSTOM_CTRL_T',
            visible=false,
        },
    }
end

function EquipOverlay:run_report()
    local output = dfhack.run_command_silent({'uniform-unstick', '--all'})
    if #output == 0 then
        self.subviews.button.visible = false
        self.subviews.button_good.visible = true
        local end_ms = dfhack.getTickCount() + 5000
        local function label_reset()
            if dfhack.getTickCount() < end_ms then
                dfhack.timeout(10, 'frames', label_reset)
            else
                self.subviews.button_good.visible = false
                self.subviews.button.visible = true
            end
        end
        label_reset()
    else
        ReportScreen{report=output}:show()
    end
end

function EquipOverlay:preUpdateLayout(parent_rect)
    self.frame.w = math.max(0, parent_rect.width - 133) + MIN_WIDTH
end

OVERLAY_WIDGETS = {overlay=EquipOverlay}

if dfhack_flags.module then
    return
end

main(utils.processArgs({...}, validArgs))
