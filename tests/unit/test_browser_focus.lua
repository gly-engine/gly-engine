local dom  = require('source/engine/browser/dom')
local ss   = require('source/engine/browser/stylesheet')
local ui   = require('source/engine/browser/ui')
local nav  = require('source/engine/browser/navigator')
local test = require('tests/framework/microtest')

-- ─── fixture: root with 3 horizontal focusable children (A, B[.modal], C) ────

local function make_row()
    local root = { config = {}, data = {} }
    local self = dom.node_begin(root, 300, 100)

    local nodes = {}
    for i, x in ipairs({ 0, 100, 200 }) do
        local node = { config = {}, data = {}, callbacks = {} }
        dom.node_add(self, node, { parent = root, focusable = true })
        node.config.offset_x = x
        node.config.offset_y = 0
        node.data.width  = 100
        node.data.height = 100
        nodes[i] = node
    end

    local a, b, c = nodes[1], nodes[2], nodes[3]
    local modal_func = ss.stylesheet(self, 'modal', {})
    ss.css_add(self, modal_func, b, 'modal')

    local std    = { ui = {} }
    local engine = { dom = self }
    ui.install(std, engine)

    return std, self, a, b, c
end

-- ─── std.ui.focus('right .modal') ────────────────────────────────────────────

function test_focus_right_style_finds_matching_node()
    local std, self, a, b = make_row()
    self.focus_current = a
    local result = std.ui.focus('right .modal')
    assert(result ~= nil, 'expected a match for right .modal')
    assert(result.node == b, 'expected to land on B (the .modal node)')
    assert(self.focus_current == b, 'focus_current must move to B')
end

function test_focus_right_style_skips_non_matching_and_returns_nil()
    local std, self, _, _, c = make_row()
    self.focus_current = c
    -- nothing to the right of C has the style; must be null, not a fallback
    local result = std.ui.focus('right .modal')
    assert(result == nil, 'expected nil when no node to the right matches')
    assert(self.focus_current == c, 'focus must not move on a failed filtered search')
end

function test_focus_left_style_finds_matching_node_from_the_right()
    local std, self, _, b, c = make_row()
    self.focus_current = c
    local result = std.ui.focus('left .modal')
    assert(result ~= nil, 'expected a match for left .modal')
    assert(result.node == b, 'expected to land on B (the .modal node)')
end

-- ─── plain directional focus is unaffected by the filter refactor ───────────

function test_focus_right_plain_still_moves_one_step()
    local std, self, a, b = make_row()
    self.focus_current = a
    local result = std.ui.focus('right')
    assert(result ~= nil, 'expected plain right to move')
    assert(result.node == b, 'plain right must land on the immediate neighbor')
end

function test_focus_right_plain_at_boundary_keeps_current()
    local std, self, _, _, c = make_row()
    self.focus_current = c
    local result = std.ui.focus('right')
    assert(result ~= nil, 'plain directional focus keeps returning current node at a boundary')
    assert(result.node == c, 'must stay on C')
end

local function add_focusable(self, parent, x, y)
    local node = { config = {}, data = {}, callbacks = {} }
    dom.node_add(self, node, { parent = parent, focusable = true })
    node.config.offset_x, node.config.offset_y = x, y
    node.data.width, node.data.height = 100, 100
    return node
end

-- grid with three keys stacked at x=0, and outside nodes to its right: one
-- sharing the first key's row (optional) and one below every row.
local function make_navigator_grid(option, with_same_row)
    local root = { config = {}, data = {} }
    local self = dom.node_begin(root, 400, 500)

    local grid = { config = {}, data = {}, callbacks = {} }
    dom.node_add(self, grid, { parent = root })
    grid.config.navigator = option and nav.navigator_modes(option)

    local keys = { add_focusable(self, grid, 0, 0), add_focusable(self, grid, 0, 100), add_focusable(self, grid, 0, 200) }
    local same_row = with_same_row and add_focusable(self, root, 200, 0)
    local off_row = add_focusable(self, root, 200, 350)

    local std = { ui = {} }
    ui.install(std, { dom = self })
    self.focus_current = keys[1]
    return std, self, keys, off_row, same_row
end

function test_navigator_modes_later_entries_override_earlier_ones()
    local modes = nav.navigator_modes({ 'wrap', 'escape-left', 'stop-top' })
    assert(modes.up == 'stop' and modes.down == 'wrap' and modes.left == 'escape' and modes.right == 'wrap')
end

function test_navigator_modes_rejects_unknown_entries()
    assert(not pcall(nav.navigator_modes, { 'jump-left' }), 'unknown mode must raise')
    assert(not pcall(nav.navigator_modes, { 'wrap-middle' }), 'unknown side must raise')
end

function test_focus_right_off_row_stays_without_option()
    local std, self, keys = make_navigator_grid(nil)
    std.ui.focus('right')
    assert(self.focus_current == keys[1], 'off-row node must not be reached without escape')
end

function test_focus_right_off_row_reaches_with_escape_right()
    local std, self, _, off_row = make_navigator_grid({ 'escape-right' })
    std.ui.focus('right')
    assert(self.focus_current == off_row, 'escape-right must reach the off-row node')
end

function test_focus_right_off_row_stays_with_escape_left()
    local std, self, keys = make_navigator_grid({ 'escape-left' })
    std.ui.focus('right')
    assert(self.focus_current == keys[1], 'escape-left must not free the right direction')
end

function test_focus_right_stays_inside_grid_with_stop_right()
    local std, self, keys = make_navigator_grid({ 'stop-right' }, true)
    std.ui.focus('right')
    assert(self.focus_current == keys[1], 'stop-right must not leave the grid')
end

function test_focus_right_stop_overrides_earlier_escape()
    local std, self, keys = make_navigator_grid({ 'escape', 'stop-right' })
    std.ui.focus('right')
    assert(self.focus_current == keys[1], 'a later stop-right must win over escape')
end

function test_focus_down_wraps_from_last_to_first()
    local std, self, keys = make_navigator_grid({ 'wrap' })
    self.focus_current = keys[3]
    std.ui.focus('down')
    assert(self.focus_current == keys[1], 'wrap must go from the last key to the first')
end

function test_focus_up_wraps_from_first_to_last()
    local std, self, keys = make_navigator_grid({ 'wrap-top' })
    std.ui.focus('up')
    assert(self.focus_current == keys[3], 'wrap-top must go from the first key to the last')
end

function test_focus_down_does_not_wrap_with_wrap_top()
    local std, self, keys = make_navigator_grid({ 'wrap-top' })
    self.focus_current = keys[3]
    std.ui.focus('down')
    assert(self.focus_current ~= keys[1], 'wrap-top must not wrap down')
end

function test_focus_up_wraps_to_scrolled_out_last_item()
    local root = { config = {}, data = {} }
    local self = dom.node_begin(root, 400, 200)
    local grid = { config = { cols = 1, rows = 5, navigator = nav.navigator_modes({ 'wrap' }) }, data = {}, callbacks = {} }
    dom.node_add(self, grid, { parent = root })
    self.scroll_registry[grid] = { mode = 'shift', dir = 'row', cols = 1, rows = 2, index = 0 }
    local items = {}
    for i = 1, 5 do
        items[i] = add_focusable(self, grid, 0, (i - 1) * 100)
        items[i].config._scroll_clipped = i > 2
    end
    local std = { ui = {} }
    ui.install(std, { dom = self })
    self.focus_current = items[1]
    std.ui.focus('up')
    assert(self.focus_current == items[5], 'wrap in a scroll grid must reach the last item even when it is scrolled out')
    assert(self.scroll_registry[grid].index == 3, 'the grid must scroll to the last item')
end

function test_wrap_walk_ends_on_zero_sized_nodes()
    local root = { config = {}, data = {} }
    local self = dom.node_begin(root, 400, 400)
    local grid = { config = {}, data = {}, callbacks = {} }
    dom.node_add(self, grid, { parent = root })
    grid.config.navigator = nav.navigator_modes({ 'wrap' })
    local key = add_focusable(self, grid, 100, 0)
    for _ = 1, 2 do
        local flat = add_focusable(self, grid, 0, 0)
        flat.data.width = 0
    end
    local std = { ui = {} }
    ui.install(std, { dom = self })
    self.focus_current = key
    std.ui.focus('right')
    assert(self.focus_current ~= key, 'wrap must land on a zero-sized node instead of looping')
end

test.unit(_G)
