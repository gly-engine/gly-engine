--! @file navigator.lua
--! @brief Focus and spatial navigation. Owns: focus_list, focus_current.
--! @details
--! INVARIANT: focus_list contains only nodes where config.focusable == true.
--! INVARIANT: focus_current is always in focus_list, or nil.
--! set_focus() swaps :focus style variants and fires focus/unfocus callbacks.
--! focus_navigate() dispatches to grid-index navigation or spatial scoring.

local ss        = require('source/engine/browser/stylesheet')
local layout    = require('source/engine/browser/layout')
local lifecycle = require('source/engine/browser/lifecycle')
local dom       = require('source/engine/browser/dom')
local pause     = require('source/engine/browser/pause')

-- --- Helper functions -------------------------------------------------------

--! @brief Check if needle is a descendant of (or equal to) node.
local function is_descendant(node, needle)
    if node == needle then return true end
    if node.childs then
        for _, child in ipairs(node.childs) do
            if is_descendant(child, needle) then return true end
        end
    end
    return false
end

--! @brief Find the first focusable node in a subtree (depth-first).
--! @details Skips dead nodes (cfg.parent==nil) - they linger in parent.childs
--!   until the next bus() rebuild after node_del. Also skips span-hidden
--!   subtrees (span=0): those are collapsed to 0x0 at their parent's origin
--!   and must never be reachable as a focus target.
local function find_focusable(node)
    if node.config.parent == nil then return nil end
    if node.config._span_hidden then return nil end
    if node.config.focusable then return node end
    if node.childs then
        for _, child in ipairs(node.childs) do
            local found = find_focusable(child)
            if found then return found end
        end
    end
    return nil
end

--! @brief DFS the tree returning the first focusable node declared on the
--!        current screen (visible, not scroll-clipped, not span-hidden,
--!        not paused, not dead). Mirrors the filters dom.event_dispatch uses
--!        to decide whether a node is "live" right now.
local function find_first(self, node)
    node = node or self.root
    local cfg = node.config
    if node ~= self.root and cfg.parent == nil then return nil end
    if cfg.visible == false
       or cfg._scroll_clipped
       or cfg._span_hidden
       or (cfg.uid and pause.is_paused(self, cfg.uid, '*')) then
        return nil
    end
    if cfg.focusable then return node end
    if node.childs then
        for _, child in ipairs(node.childs) do
            local found = find_first(self, child)
            if found then return found end
        end
    end
    return nil
end

--! @brief Find the nearest scroll-enabled grid ancestor of node.
local function find_scroll_parent(self, node)
    local current = node.config.parent
    while current do
        if self.scroll_registry[current] then return current end
        current = current.config.parent
    end
    return nil
end

-- --- ensure_visible ----------------------------------------------------------

--! @brief Adjust the scroll index so that focus_node is within the visible window.
--! @param self engine.dom
--! @param grid_node table  the scroll-enabled grid container
--! @param focus_node table  the newly focused node
local function ensure_visible(self, grid_node, focus_node)
    local scroll = self.scroll_registry[grid_node]
    if not scroll then return end

    local childs = grid_node.childs
    if not childs then return end

    local function is_desc(root, needle)
        if root == needle then return true end
        if root.childs then
            for _, c in ipairs(root.childs) do
                if is_desc(c, needle) then return true end
            end
        end
        return false
    end

    local child_index = -1
    for i, child in ipairs(childs) do
        if is_desc(child, focus_node) then
            child_index = i - 1  -- 0-based
            break
        end
    end

    if child_index < 0 then return end

    -- flow: scroll.index = focused item index, layout handles all positioning
    if scroll.mode == 'peek' then
        if scroll.index == child_index then return end
        scroll.index = child_index
        dom.mark_dirty(self, grid_node)
        return
    end

    local step          = layout.slide_step(scroll)
    local visible_count = scroll.cols * scroll.rows
    local first_visible = scroll.index * step
    local last_visible  = first_visible + visible_count - 1

    if child_index < first_visible then
        if scroll.mode == 'page' then
            scroll.index = math.floor(child_index / step)
        else
            scroll.index = child_index
        end
    elseif child_index > last_visible then
        if scroll.mode == 'page' then
            scroll.index = math.floor(child_index / step)
        else
            scroll.index = child_index - visible_count + 1
        end
    else
        return  -- already visible, no change needed
    end

    if scroll.index < 0 then scroll.index = 0 end
    dom.mark_dirty(self, grid_node)
end

-- --- set_focus --------------------------------------------------------------

--! @brief Move focus to a new node, swapping :focus styles and firing callbacks.
--! @param self engine.dom
--! @param node table  node to receive focus
--! @return table|nil  the node now focused, or nil if no movement happened
local function set_focus(self, node)
    if not node then return nil end
    -- dead-node guard: node_del nils cfg.parent on every killed node;
    -- those linger in node_list / parent.childs until the next bus() rebuild,
    -- so any selector could still resolve to them. Never focus a dead node.
    if node ~= self.root and node.config.parent == nil then return nil end
    -- span-hidden guard: span=0 nodes collapse to 0x0 at their parent's origin
    -- (see layout.lua) but keep config.focusable == true, so any selector or
    -- spatial search could still resolve to them. Never focus one.
    if node.config._span_hidden then return nil end
    if pause.is_paused(self, node.config.uid, '*') then return nil end
    local old = self.focus_current
    if old == node then return nil end

    -- remove :focus styles from old node and fire unfocus callback
    if old then
        for name, focus_func in pairs(old.config.style_focus or {}) do
            ss.css_del(self, focus_func, old)
            local base_func = self.stylesheet_func[name]
            if base_func then ss.css_add(self, base_func, old) end
        end
        lifecycle.unfocus(self, old)

        -- reset scroll position on any scroll ancestor of `old` that the new
        -- focus actually left - ancestors still shared with `node` (e.g. an
        -- outer scroll wrapping both grids) keep their position untouched
        local left_scroll = find_scroll_parent(self, old)
        while left_scroll do
            if not is_descendant(left_scroll, node) then
                local scroll = self.scroll_registry[left_scroll]
                scroll.vindex = nil
                if scroll.index ~= 0 then
                    scroll.index = 0
                    dom.mark_dirty(self, left_scroll)
                end
            end
            left_scroll = find_scroll_parent(self, left_scroll)
        end
    end

    self.focus_current = node

    -- apply :focus styles to new node and fire focus callback
    for name, focus_func in pairs(node.config.style_focus or {}) do
        local base_func = self.stylesheet_func[name]
        if base_func then ss.css_del(self, base_func, node) end
        ss.css_add(self, focus_func, node)
    end
    lifecycle.focus(self, node)

    -- ensure all scroll ancestors reveal this node (inner -> outer)
    local scroll_parent = find_scroll_parent(self, node)
    while scroll_parent do
        ensure_visible(self, scroll_parent, node)
        scroll_parent = find_scroll_parent(self, scroll_parent)
    end

    return node
end

-- --- Spatial navigation -----------------------------------------------------

--! @brief Score every focusable node against `current` in `direction`, restricted
--!   to those for which `filter` is true, and return the closest one.
--! @details Shared by focus_navigate_spatial (filter = accept-all) and the
--!   filtered directional search (filter = selector predicate).
--! @param self engine.dom
--! @param current table  currently focused node
--! @param direction string  'up'|'down'|'left'|'right'
--! @param filter function(node)->boolean
--! @return table|nil  closest matching candidate, or nil
local function best_directional_candidate(self, current, direction, filter, off_band)
    local cx = current.config.offset_x + current.data.width  / 2
    local cy = current.config.offset_y + current.data.height / 2
    local c_left   = current.config.offset_x
    local c_right  = current.config.offset_x + current.data.width
    local c_top    = current.config.offset_y
    local c_bottom = current.config.offset_y + current.data.height

    local best_node  = nil
    local best_score = math.huge

    for i = 1, #self.focus_list do
        local candidate = self.focus_list[i]
        if candidate ~= current
           and candidate.config.visible ~= false
           and not candidate.config._scroll_clipped
           and not candidate.config._span_hidden
           and candidate.config.focusable
           and not pause.is_paused(self, candidate.config.uid, '*')
           and filter(candidate) then

            local px = candidate.config.offset_x + candidate.data.width  / 2
            local py = candidate.config.offset_y + candidate.data.height / 2
            local dx, dy = px - cx, py - cy

            -- require no overlap on the navigation axis so same-row/col items
            -- are never picked when pressing up/down or left/right
            local valid = false
            local score = 0

            local p_left   = candidate.config.offset_x
            local p_right  = p_left + candidate.data.width
            local p_top    = candidate.config.offset_y
            local p_bottom = p_top  + candidate.data.height
            local y_overlap = off_band or (p_top < c_bottom and p_bottom > c_top)

            -- left/right: no X overlap + must share the same Y band
            -- up/down:    no Y overlap (any X is fine, score handles proximity)
            if direction == 'right' and p_left >= c_right and y_overlap then
                valid = true; score = dx + math.abs(dy) * 3
            elseif direction == 'left' and p_right <= c_left and y_overlap then
                valid = true; score = -dx + math.abs(dy) * 3
            elseif direction == 'down' and p_top >= c_bottom then
                valid = true; score = dy + math.abs(dx) * 3
            elseif direction == 'up' and p_bottom <= c_top then
                valid = true; score = -dy + math.abs(dx) * 3
            end

            if valid and score < best_score then
                best_score = score
                best_node  = candidate
            end
        end
    end

    return best_node
end

local function accept_all() return true end

local NAVIGATOR_SIDES = {
    [''] = { 'up', 'down', 'left', 'right' },
    top = { 'up' }, bottom = { 'down' }, left = { 'left' }, right = { 'right' },
}

local NAVIGATOR_MODES = { escape = true, stop = true, wrap = true }

local OPPOSITE = { up = 'down', down = 'up', left = 'right', right = 'left' }

--! @brief Resolve a grid navigator option list into one mode per direction.
--! @details Entries are 'mode' or 'mode-side', read in order: a later entry
--!   overrides an earlier one for the directions it names, so
--!   {'wrap', 'escape-left'} wraps up/down/right and escapes left.
--! @param list table  e.g. {'wrap', 'escape-left', 'stop-top'}
--! @return table  direction -> 'escape'|'stop'|'wrap'
local function navigator_modes(list)
    local modes = {}
    for _, entry in ipairs(list) do
        local mode, side = entry:match('^(%a+)%-?(%a*)$')
        local directions = NAVIGATOR_SIDES[side or '']
        if not NAVIGATOR_MODES[mode] or not directions then
            error('[error] invalid grid navigator option: ' .. tostring(entry))
        end
        for _, direction in ipairs(directions) do
            modes[direction] = mode
        end
    end
    return modes
end

--! @brief Nearest ancestor grid that sets a navigator mode for direction.
--! @return string|nil, table|nil  the mode and the grid that set it
local function navigator_mode(node, direction)
    local parent = node.config.parent
    while parent do
        local mode = parent.config.navigator and parent.config.navigator[direction]
        if mode then return mode, parent end
        parent = parent.config.parent
    end
end

--! @brief Farthest node behind current that filter accepts, where a wrap lands.
--! @details Bounded by the focus list: zero-sized nodes on the same edge are
--!   behind each other, so an unbounded walk could bounce between them.
local function wrap_candidate(self, current, direction, filter)
    local last = nil
    for _ = 1, #self.focus_list do
        local probe = best_directional_candidate(self, last or current, OPPOSITE[direction], filter)
        if not probe then break end
        last = probe
    end
    return last
end

--! @brief Find best focus candidate in a given direction using position scoring.
--! @details The nearest grid with a navigator mode for direction can make the
--!   move escape its row when nothing shares it, stop at the grid edge, or
--!   wrap around to the grid's other end.
--! @param self engine.dom
--! @param current table  currently focused node
--! @param direction string  'up'|'down'|'left'|'right'
--! @param filter function(node)->boolean|nil  restricts candidates; nil = any
--! @return table|nil  the newly focused node, or nil if none matched
local function focus_navigate_spatial(self, current, direction, filter)
    filter = filter or accept_all
    local mode, group = navigator_mode(current, direction)
    local inside = (mode == 'stop' or mode == 'wrap') and function(node) return is_descendant(group, node) and filter(node) end
    local accept = inside or filter
    local best_node = best_directional_candidate(self, current, direction, accept)
        or (mode == 'escape' and best_directional_candidate(self, current, direction, accept, true))
        or (mode == 'wrap' and wrap_candidate(self, current, direction, accept))
    if not best_node then return nil end

    -- entering a scroll grid from outside always lands on its first focusable
    -- item instead of whichever of its items scored closest - but only for a
    -- plain (unfiltered) move; a selector-filtered search must land on the
    -- exact node it matched, not just "some node in the same grid".
    if filter == accept_all then
        local scroll_parent = find_scroll_parent(self, best_node)
        local target = scroll_parent and find_focusable(scroll_parent) or best_node
        return set_focus(self, target or best_node)
    end

    return set_focus(self, best_node)
end

-- --- Index navigation (inside scroll grid) ----------------------------------

--! @brief Single logical-index step within a scroll grid (no filtering).
--! @param self engine.dom
--! @param grid_node table  the scroll-enabled grid container
--! @param current table  currently focused node
--! @param direction string  'up'|'down'|'left'|'right'
--! @return table|nil  next focusable node, or nil if at boundary
local function step_grid_index(self, grid_node, current, direction)
    local cfg    = grid_node.config
    local childs = grid_node.childs
    if not childs then return nil end

    local cols = cfg.cols
    local rows = cfg.rows
    local dir  = cfg.dir

    -- find current child index (1-based)
    local idx = 0
    for i, child in ipairs(childs) do
        if child == current or is_descendant(child, current) then
            idx = i; break
        end
    end
    if idx == 0 then return nil end

    local next_idx = idx
    local total    = #childs

    local scroll_state = self.scroll_registry[grid_node]
    local mode = scroll_state and scroll_state.mode or 'shift'

    if dir == 'col' then
        -- col-major (horizontal list): left/right are the primary axis
        -- up/down escape to spatial - single row has nothing above or below
        if rows == 1 and (direction == 'down' or direction == 'up') then
            return nil
        end
        local current_row = (idx - 1) % rows
        if direction == 'down' then
            if mode == 'page' and current_row == rows - 1 then return nil end
            next_idx = idx + 1
        elseif direction == 'up' then
            if mode == 'page' and current_row == 0 then return nil end
            next_idx = idx - 1
        elseif direction == 'right' then next_idx = idx + rows
        elseif direction == 'left'  then next_idx = idx - rows
        end
    else  -- 'row'
        -- row-major (vertical list): up/down are the primary axis
        -- left/right escape to spatial - single column has nothing beside it
        if cols == 1 and (direction == 'left' or direction == 'right') then
            return nil
        end
        local current_col = (idx - 1) % cols
        if direction == 'right' then
            if mode == 'page' and current_col == cols - 1 then return nil end
            next_idx = idx + 1
        elseif direction == 'left' then
            if mode == 'page' and current_col == 0 then return nil end
            next_idx = idx - 1
        elseif direction == 'down'  then next_idx = idx + cols
        elseif direction == 'up'    then next_idx = idx - cols
        end
    end

    -- peek carousels only loop forward, forever (an odometer, not a mirror):
    -- going past the last item always continues from the first again, but
    -- going backward unwinds through every lap it actually took to get here
    -- and stops dead at the true first item - no wrap, no shortcut back.
    if mode == 'peek' then
        local step = next_idx - idx
        local vindex = scroll_state.vindex
        if not vindex or vindex % total ~= idx - 1 then
            vindex = idx - 1
        end
        if step > 0 then
            vindex = vindex + step
        elseif step < 0 then
            if vindex + step < 0 then return nil end
            vindex = vindex + step
        end
        scroll_state.vindex = vindex
        next_idx = (vindex % total) + 1
    end

    if cfg.navigator and cfg.navigator[direction] == 'wrap' then
        next_idx = (next_idx - 1) % total + 1
    end

    if next_idx < 1 or next_idx > total then return nil end
    return find_focusable(childs[next_idx])
end

--! @brief Navigate focus within a scroll grid using logical child index.
--! @details With a filter, keeps stepping in `direction` - skipping children
--!   that fail it - until a match is found or the grid boundary is reached.
--!   On failure, rolls back any peek odometer state (scroll_state.vindex)
--!   mutated while probing, so a failed search never desyncs a later, plain
--!   directional press. With no filter this degenerates to a single step,
--!   identical to the old unfiltered behavior.
--! @param self engine.dom
--! @param grid_node table  the scroll-enabled grid container
--! @param current table  currently focused node
--! @param direction string  'up'|'down'|'left'|'right'
--! @param filter function(node)->boolean|nil  restricts candidates; nil = any
--! @return table|nil  next matching focusable node, or nil if none found
local function focus_navigate_grid(self, grid_node, current, direction, filter)
    filter = filter or accept_all
    local scroll_state = self.scroll_registry[grid_node]
    local saved_vindex = scroll_state and scroll_state.vindex

    local probe   = current
    local visited = {}
    while true do
        local next_node = step_grid_index(self, grid_node, probe, direction)
        if not next_node or visited[next_node] then
            if scroll_state then scroll_state.vindex = saved_vindex end
            return nil
        end
        visited[next_node] = true
        if filter(next_node) then return next_node end
        probe = next_node
    end
end

-- --- Top-level navigation dispatch ------------------------------------------

--! @brief Dispatch a directional navigation event to the appropriate handler.
--! @details Walks scroll parents from nearest to farthest - each off-axis nil
--!   bubbles up to the next outer grid until one handles it or spatial takes
--!   over. With a filter (e.g. std.ui.focus('right .modal')), every stage
--!   only accepts filter-matching nodes.
--! @param self engine.dom
--! @param direction string  'up'|'down'|'left'|'right'
--! @param filter function(node)->boolean|nil  restricts candidates; nil = any
--! @return table|nil  the newly focused node, or nil if none matched
local function focus_navigate(self, direction, filter)
    local current = self.focus_current
    if not current then return nil end

    local mode, group = navigator_mode(current, direction)
    local scroll_parent = find_scroll_parent(self, current)
    while scroll_parent and ((mode ~= 'stop' and mode ~= 'wrap') or is_descendant(group, scroll_parent)) do
        local next_node = focus_navigate_grid(self, scroll_parent, current, direction, filter)
        if next_node then
            return set_focus(self, next_node)
        end
        scroll_parent = find_scroll_parent(self, scroll_parent)
    end

    return focus_navigate_spatial(self, current, direction, filter)
end

-- --- Public interface --------------------------------------------------------

--! @brief Check whether a node is currently focused.
--! @param self engine.dom
--! @param node table
--! @return boolean
local function is_focused(self, node)
    return self.focus_current == node
end

--! @brief Trigger click callback on the currently focused node.
--! @param self engine.dom
local function press(self)
    local node = self.focus_current
    if node and not pause.is_paused(self, node.config.uid, '*') and node.callbacks.click then
        local prev = self.current_node
        self.current_node = node
        if self.std then
            node.callbacks.click(node.data, self.std)
        end
        self.current_node = prev
    end
end

local P = {
    set_focus              = set_focus,
    focus_navigate         = focus_navigate,
    focus_navigate_spatial = focus_navigate_spatial,
    focus_navigate_grid    = focus_navigate_grid,
    find_scroll_parent     = find_scroll_parent,
    find_focusable         = find_focusable,
    find_first             = find_first,
    is_descendant          = is_descendant,
    navigator_modes        = navigator_modes,
    is_focused             = is_focused,
    press                  = press,
}

return P
