const std = @import("std");
const Grid = @import("./grid.zig").Grid;
pub const Style = Grid.Style;
pub const Span = Grid.Span;
const Focus = @import("./focus.zig").Focus;
const layout = @import("./layout.zig");
const inp = @import("./input.zig");
const wth = @import("./width.zig");
const draw = @import("./draw.zig");

pub const Border = draw.Border;

pub const Text = struct {
    focus: *Focus,
    grid: ?Grid,
    content: []const u8,
    style: Style = .{},

    pub fn init(allocator: std.mem.Allocator, content: []const u8) !Text {
        return .{
            .focus = try Focus.create(allocator, .text),
            .grid = null,
            .content = content,
        };
    }

    pub fn deinit(self: *Text, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        self.clearGrid();
    }

    pub fn build(self: *Text, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        _ = root_focus;
        self.clearGrid();
        // a zero-width or zero-height budget means render nothing
        if (constraint.max_size.width) |max_width| {
            if (max_width == 0) return;
        }
        if (constraint.max_size.height) |max_height| {
            if (max_height == 0) return;
        }
        // measure in display columns, not codepoints: wide (e.g. CJK)
        // runes occupy two cells
        const content_width = try wth.displayWidth(self.content);
        var width = @max(1, @min(content_width, constraint.max_size.width orelse content_width));
        if (constraint.min_size.width) |min_width| {
            width = @max(width, min_width);
            if (constraint.max_size.width) |max_width| width = @min(width, max_width);
        }
        var height: usize = 1;
        if (constraint.min_size.height) |min_height| {
            height = @max(height, min_height);
            if (constraint.max_size.height) |max_height| height = @min(height, max_height);
        }
        var grid = try Grid.init(allocator, .{ .width = width, .height = height });
        errdefer grid.deinit();
        if (!self.style.eql(.{})) grid.fill(self.style);
        var utf8 = (try std.unicode.Utf8View.init(self.content)).iterator();
        var i: usize = 0;
        while (utf8.nextCodepoint()) |char| {
            const w = wth.cellWidth(char);
            if (i + w > grid.size.width) {
                break;
            }
            try grid.setRune(i, 0, char);
            i += w;
        }
        self.grid = grid;
    }

    pub fn input(self: *Text, allocator: std.mem.Allocator, key: inp.Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *Text) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: Text) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *Text) *Focus {
        return self.focus;
    }
};

pub const BoxDirection = enum {
    vert,
    horiz,
};

pub const BoxOptions = struct {
    border: ?draw.Border,
    round_corners: bool = false,
    direction: BoxDirection,
    // optional labels rendered over the top and bottom borders.
    top_label: Span = .{},
    bottom_label: Span = .{},
    // force each child to fill the cross axis when it's bounded.
    stretch: bool = false,
    // blank cells between laid-out children along the main axis
    gap: usize = 0,
    // style for the whole box, border included. children with no bg of
    // their own show this bg through.
    style: Style = .{},
    // swap text and background colors across the whole box, border and
    // children included
    invert: bool = false,
};

pub fn Box(comptime Widget: type) type {
    return struct {
        focus: *Focus,
        grid: ?Grid,
        children: std.array_hash_map.Auto(usize, Child),
        options: BoxOptions,
        // the child whose grid the box shows instead of a copy
        pass_through: ?usize = null,

        pub const Flex = enum {
            none,
            shrink,
            grow,
        };

        pub const Child = struct {
            widget: Widget,
            rect: ?layout.IRect,
            min_size: ?layout.MaybeSize,
            max_size: ?layout.MaybeSize = null,
            // flexible children yield space or fill the space left along the
            // main axis. leave min_size/max_size null; they're overwritten.
            flex: Flex = .none,
            // skipped this build: occupies no space and isn't drawn, as if it
            // produced no grid. its focus subtree drops out too.
            hidden: bool = false,
        };

        pub fn init(allocator: std.mem.Allocator, options: BoxOptions) !Box(Widget) {
            return .{
                .focus = try Focus.create(allocator, .container),
                .grid = null,
                .children = .empty,
                .options = options,
            };
        }

        pub fn deinit(self: *Box(Widget), allocator: std.mem.Allocator) void {
            self.focus.destroy(allocator);
            self.clearGrid();
            for (self.children.values()) |*child| {
                child.widget.deinit(allocator);
            }
            self.children.deinit(allocator);
        }

        pub fn build(self: *Box(Widget), allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
            self.clearGrid();

            const border_size: usize = if (self.options.border) |_| 1 else 0;
            const too_small = (if (constraint.max_size.width) |w| w <= border_size * 2 else false) or
                (if (constraint.max_size.height) |h| h <= border_size * 2 else false);
            if (too_small) {
                self.getFocus().clear();
                for (self.children.values()) |*child| {
                    child.rect = null;
                    child.widget.clearGrid();
                    child.widget.getFocus().clear();
                    child.widget.getFocus().scroll = null;
                }
                return;
            }

            const LayoutChild = struct {
                index: usize,
                min_size: layout.MaybeSize,
                max_size: layout.MaybeSize,
            };
            const no_size: layout.MaybeSize = .{ .width = null, .height = null };
            var layout_order: std.ArrayList(LayoutChild) = .empty;
            defer layout_order.deinit(allocator);
            var grow_count: usize = 0;
            var should_sort = false;
            for (self.children.values(), 0..) |child, i| {
                if (child.flex == .grow) {
                    if (!child.hidden) grow_count += 1;
                    continue;
                }
                try layout_order.append(allocator, .{
                    .index = i,
                    .min_size = child.min_size orelse no_size,
                    .max_size = child.max_size orelse no_size,
                });
                if (child.min_size != null) {
                    should_sort = true;
                }
            }
            if (should_sort) {
                const SortCtx = struct {
                    selected_index: usize,

                    pub fn lessThan(ctx: @This(), a: LayoutChild, b: LayoutChild) bool {
                        const ia: isize = @intCast(a.index);
                        const ib: isize = @intCast(b.index);
                        const a_priority = if (ia <= ctx.selected_index) ia else -ia;
                        const b_priority = if (ib <= ctx.selected_index) ib else -ib;
                        return a_priority > b_priority;
                    }
                };
                if (self.getFocus().child_id) |child_id| {
                    if (self.children.getIndex(child_id)) |index| {
                        std.mem.sort(LayoutChild, layout_order.items, SortCtx{ .selected_index = index }, SortCtx.lessThan);
                    }
                }
            }
            for (self.children.values(), 0..) |child, i| {
                if (child.flex != .grow) continue;
                try layout_order.append(allocator, .{
                    .index = i,
                    .min_size = child.min_size orelse no_size,
                    .max_size = child.max_size orelse no_size,
                });
            }

            var width: usize = 0;
            var height: usize = 0;
            var remaining_width_maybe = if (constraint.max_size.width) |max_width| max_width - (border_size * 2) else null;
            var remaining_height_maybe = if (constraint.max_size.height) |max_height| max_height - (border_size * 2) else null;

            // budget for flex-shrink children along the main axis: the inner
            // size left once every other child has its minimum. null when there's
            // no shrink child or the main axis is unbounded.
            const shrink_budget: ?usize = blk: {
                const main_remaining = switch (self.options.direction) {
                    .horiz => remaining_width_maybe,
                    .vert => remaining_height_maybe,
                } orelse break :blk null;
                var any_shrink = false;
                var others: usize = 0;
                var shown: usize = 0;
                for (layout_order.items) |layout_child| {
                    const child = self.children.values()[layout_child.index];
                    if (child.hidden) continue;
                    shown += 1;
                    if (child.flex == .shrink) {
                        any_shrink = true;
                        continue;
                    }
                    const min_main = switch (self.options.direction) {
                        .horiz => layout_child.min_size.width,
                        .vert => layout_child.min_size.height,
                    };
                    others += min_main orelse 0;
                }
                if (!any_shrink) break :blk null;
                break :blk main_remaining -| others -| self.options.gap * (shown -| 1);
            };

            // measure each flex-shrink child at the budget, then pin it to the
            // result (min == max). for the rest of the layout it then behaves like
            // a fixed-size child: siblings reserve room for it and it can't
            // over-consume, regardless of the order children get built in.
            // measuring (building at the budget) yields min(natural, budget), so
            // the child clips when the leftover is tight and disappears at zero —
            // yielding before any sibling is dropped.
            if (shrink_budget) |budget| {
                var remaining_budget = budget;
                for (layout_order.items) |*layout_child| {
                    const child = &self.children.values()[layout_child.index];
                    if (child.hidden) continue;
                    if (child.flex != .shrink) continue;
                    const measure_max: layout.MaybeSize = switch (self.options.direction) {
                        .horiz => .{ .width = remaining_budget, .height = remaining_height_maybe },
                        .vert => .{ .width = remaining_width_maybe, .height = remaining_budget },
                    };
                    try child.widget.build(allocator, .{
                        .min_size = .{ .width = null, .height = null },
                        .max_size = measure_max,
                    }, root_focus);
                    const measured: usize = if (child.widget.getGrid()) |grid| switch (self.options.direction) {
                        .horiz => grid.size.width,
                        .vert => grid.size.height,
                    } else 0;
                    remaining_budget -|= measured;
                    layout_child.min_size = switch (self.options.direction) {
                        .horiz => .{ .width = measured, .height = null },
                        .vert => .{ .width = null, .height = measured },
                    };
                    layout_child.max_size = layout_child.min_size;
                }
            }

            const grow_target: ?usize = switch (self.options.direction) {
                .horiz => if (constraint.max_size.width orelse constraint.min_size.width) |target| target -| border_size * 2 else null,
                .vert => if (constraint.max_size.height orelse constraint.min_size.height) |target| target -| border_size * 2 else null,
            };

            var last_visible_index: ?usize = null;
            for (layout_order.items, 0..) |layout_child, i| {
                if (!self.children.values()[layout_child.index].hidden) last_visible_index = i;
            }

            // how many children have been laid out, each after the first
            // taking a gap before it
            var placed: usize = 0;
            for (layout_order.items, 0..) |layout_child, sorted_child_index| {
                var child = &self.children.values()[layout_child.index];
                child.rect = null;
                child.widget.clearGrid();
                var gap: usize = if (placed > 0) self.options.gap else 0;

                // a hidden child takes no space: leave its grid cleared so the
                // placement loop routes it through the no-grid branch.
                if (child.hidden) continue;

                // skip any children after the first laid-out child if their min
                // size doesn't fit in what remains
                if (placed > 0) {
                    // the gap only takes room along the main axis
                    const gap_w: usize = if (self.options.direction == .horiz) gap else 0;
                    const gap_h: usize = if (self.options.direction == .vert) gap else 0;
                    const fits_w = if (remaining_width_maybe) |remaining_width|
                        remaining_width > gap_w and (if (layout_child.min_size.width) |min_width| remaining_width >= gap_w + min_width else true)
                    else
                        true;
                    const fits_h = if (remaining_height_maybe) |remaining_height|
                        remaining_height > gap_h and (if (layout_child.min_size.height) |min_height| remaining_height >= gap_h + min_height else true)
                    else
                        true;
                    if (!fits_w or !fits_h) {
                        if (child.flex == .grow) grow_count -= 1;
                        continue;
                    }
                }

                // leave room for the minimum sizes of the children built next.
                // only reserve space along the main axis; children share the
                // cross axis. a child without a minimum is treated as size 0.
                var expected_remaining_width_maybe = remaining_width_maybe;
                var expected_remaining_height_maybe = remaining_height_maybe;
                var child_min_size = layout_child.min_size;
                const expected_remaining_main = switch (self.options.direction) {
                    .horiz => &expected_remaining_width_maybe,
                    .vert => &expected_remaining_height_maybe,
                };
                if (expected_remaining_main.*) |*remaining| remaining.* -|= gap;
                const self_min_main = switch (self.options.direction) {
                    .horiz => child_min_size.width,
                    .vert => child_min_size.height,
                } orelse 0;
                if (expected_remaining_main.*) |*remaining| {
                    for (layout_order.items[sorted_child_index + 1 ..]) |next_layout_child| {
                        const next_child = &self.children.values()[next_layout_child.index];
                        if (next_child.hidden) continue;
                        const next_min_main = switch (self.options.direction) {
                            .horiz => next_layout_child.min_size.width,
                            .vert => next_layout_child.min_size.height,
                        };
                        if (next_min_main) |minimum| {
                            if (minimum == 0) continue;
                            const need = minimum + self.options.gap;
                            if (remaining.* >= self_min_main + need) {
                                remaining.* -= need;
                            }
                        }
                    }
                }

                var grow_size: ?usize = null;
                if (child.flex == .grow) {
                    if (grow_target) |target| {
                        const used = switch (self.options.direction) {
                            .horiz => width,
                            .vert => height,
                        };
                        // each grow child still to come takes a gap too
                        const pending_gaps = self.options.gap * (if (placed > 0) grow_count else grow_count - 1);
                        grow_size = (target -| used -| pending_gaps) / grow_count;
                    }
                    grow_count -= 1;
                }

                // propagate whatever's left of our parent's min-size to the
                // last visible fixed child. flexible children handle that space above.
                if (last_visible_index == sorted_child_index and child.flex == .none) {
                    switch (self.options.direction) {
                        .vert => if (constraint.min_size.height) |min_h| {
                            const inner_min = min_h -| border_size * 2;
                            const remaining = inner_min -| (height + gap);
                            if (remaining > (child_min_size.height orelse 0)) {
                                child_min_size.height = remaining;
                            }
                        },
                        .horiz => if (constraint.min_size.width) |min_w| {
                            const inner_min = min_w -| border_size * 2;
                            const remaining = inner_min -| (width + gap);
                            if (remaining > (child_min_size.width orelse 0)) {
                                child_min_size.width = remaining;
                            }
                        },
                    }
                }

                // clamp the granted max size by any per-child cap so the
                // child can't grow past its declared limit even if there's
                // more room available in the parent.
                var child_max_width = clampMax(expected_remaining_width_maybe, layout_child.max_size.width);
                var child_max_height = clampMax(expected_remaining_height_maybe, layout_child.max_size.height);

                if (grow_size) |size| switch (self.options.direction) {
                    .horiz => {
                        child_min_size.width = size;
                        child_max_width = size;
                    },
                    .vert => {
                        child_min_size.height = size;
                        child_max_height = size;
                    },
                };

                if (self.options.stretch) {
                    switch (self.options.direction) {
                        .vert => if (child_max_width) |max_w| {
                            if (max_w > (child_min_size.width orelse 0)) child_min_size.width = max_w;
                        },
                        .horiz => if (child_max_height) |max_h| {
                            if (max_h > (child_min_size.height orelse 0)) child_min_size.height = max_h;
                        },
                    }
                }

                if (child_max_width) |max_w| if (child_min_size.width) |*min_w| {
                    min_w.* = @min(min_w.*, max_w);
                };
                if (child_max_height) |max_h| if (child_min_size.height) |*min_h| {
                    min_h.* = @min(min_h.*, max_h);
                };

                try child.widget.build(allocator, .{
                    .min_size = child_min_size,
                    .max_size = .{ .width = child_max_width, .height = child_max_height },
                }, root_focus);

                if (child.widget.getGrid()) |child_grid| {
                    // a child with no length along the main axis (like an
                    // empty box) takes no gap, or its neighbors would end
                    // up two gaps apart
                    const length = if (self.options.direction == .vert) child_grid.size.height else child_grid.size.width;
                    if (length > 0) placed += 1 else gap = 0;
                    switch (self.options.direction) {
                        .vert => {
                            if (remaining_height_maybe) |*remaining_height| remaining_height.* -|= gap + child_grid.size.height;
                            width = @max(width, child_grid.size.width);
                            height += gap + child_grid.size.height;
                        },
                        .horiz => {
                            if (remaining_width_maybe) |*remaining_width| remaining_width.* -|= gap + child_grid.size.width;
                            width += gap + child_grid.size.width;
                            height = @max(height, child_grid.size.height);
                        },
                    }
                }
            }

            width += border_size * 2;
            width = @max(width, constraint.min_size.width orelse width);
            height += border_size * 2;
            height = @max(height, constraint.min_size.height orelse height);

            // widen for the labels, up to the width we're allowed
            if (border_size > 0) {
                const label_min = @max(try wth.displayWidth(self.options.top_label.text), try wth.displayWidth(self.options.bottom_label.text));
                if (label_min > 0) {
                    width = @max(width, label_min + border_size * 2);
                    if (constraint.max_size.width) |max_width| width = @min(width, max_width);
                }
            }

            self.getFocus().clear();

            // place each laid-out child after the last along the main axis
            var offset: usize = 0;
            for (self.children.values()) |*child| {
                if (child.widget.getGrid()) |child_grid| {
                    const x: usize, const y: usize, const length: usize = switch (self.options.direction) {
                        .vert => .{ border_size, offset + border_size, child_grid.size.height },
                        .horiz => .{ offset + border_size, border_size, child_grid.size.width },
                    };
                    child.rect = .{ .x = @intCast(x), .y = @intCast(y), .size = child_grid.size };
                    try self.getFocus().addChild(allocator, child.widget.getFocus(), child_grid.size, x, y);
                    // a gap follows each child that has some length
                    offset += if (length > 0) length + self.options.gap else 0;
                } else {
                    // this child wasn't laid out this build (it didn't fit,
                    // so it has no grid). drop its stale focus subtree and
                    // scroll content so they aren't flattened upward, which
                    // would leave phantom focusables/scrolls behind from when
                    // it was last shown.
                    child.widget.getFocus().clear();
                    child.widget.getFocus().scroll = null;

                    try self.getFocus().addChild(allocator, child.widget.getFocus(), .{ .width = 0, .height = 0 }, 0, 0);
                }
            }

            self.pass_through = self.soleChild(width, height);
            if (self.pass_through == null) {
                var grid = try Grid.init(allocator, .{ .width = width, .height = height });
                errdefer grid.deinit();
                if (!self.options.style.eql(.{})) grid.fill(self.options.style);

                // free each child's grid once it's drawn into ours
                for (self.children.values()) |*child| {
                    const rect = child.rect orelse continue;
                    const child_grid = child.widget.getGrid() orelse continue;
                    try grid.drawGrid(child_grid, @intCast(rect.x), @intCast(rect.y));
                    child.widget.clearGrid();
                }

                if (self.options.border) |border| {
                    try draw.border(&grid, border, self.options.round_corners, self.options.top_label, self.options.bottom_label);
                }
                if (self.options.invert) grid.invert();

                self.grid = grid;
            }

            // the top-level build is the only one handed its own focus node as
            // the root focus; reaching it here means the whole focusable tree has
            // just been flattened into root_focus. recover focus if this build
            // dropped the widget that held it (e.g. a flex child that no longer
            // fit and had its focus subtree cleared) by re-deriving it down the
            // selected-child chain. a no-op for nested boxes and whenever focus is
            // still live, so callers never have to manage this themselves.
            if (root_focus == self.getFocus()) root_focus.refocus();
        }

        pub fn input(self: *Box(Widget), allocator: std.mem.Allocator, key: inp.Key, root_focus: *Focus) !void {
            for (self.children.values()) |*child| {
                try child.widget.input(allocator, key, root_focus);
            }
        }

        pub fn clearGrid(self: *Box(Widget)) void {
            if (self.grid) |*grid| {
                grid.deinit();
                self.grid = null;
            }
            if (self.pass_through) |key| {
                if (self.children.getPtr(key)) |child| child.widget.clearGrid();
                self.pass_through = null;
            }
        }

        pub fn getGrid(self: Box(Widget)) ?Grid {
            if (self.pass_through) |key| {
                const child = self.children.get(key) orelse return null;
                return child.widget.getGrid();
            }
            return self.grid;
        }

        pub fn getFocus(self: *Box(Widget)) *Focus {
            return self.focus;
        }

        // the key of the only laid-out child, when it covers the box exactly
        // and the box draws nothing of its own
        fn soleChild(self: *Box(Widget), width: usize, height: usize) ?usize {
            if (self.options.border != null or self.options.invert or !self.options.style.eql(.{})) return null;
            var sole: ?usize = null;
            for (self.children.keys(), self.children.values()) |key, child| {
                const rect = child.rect orelse continue;
                if (sole != null or rect.size.width != width or rect.size.height != height) return null;
                sole = key;
            }
            return sole;
        }

        fn clampMax(parent_max: ?usize, child_max: ?usize) ?usize {
            if (parent_max) |p| {
                if (child_max) |c| return @min(p, c);
                return p;
            }
            return child_max;
        }
    };
}

pub const WrapKind = enum {
    none,
    // break lines anywhere; one codepoint past the edge wraps to the next row
    char,
    // break lines at whitespace and around wide runes; a token too long for
    // a row fills the rest of the current one, then char-wraps. a line's
    // indentation is kept when its first word fits beside it
    word,
};

// a tab advances to the next multiple of this many cells
pub const tab_width = 4;

pub const TextBoxOptions = struct {
    border: ?draw.Border,
    round_corners: bool = false,
    wrap_kind: WrapKind,
    // cells a word-wrapped line's continuation rows start in
    wrap_indent: usize = 0,
    // the column tab stops are counted from
    tab_start: usize = 0,
    // optional labels rendered over the top and bottom borders.
    top_label: Span = .{},
    bottom_label: Span = .{},
    // style for the whole box, border included; span styles layer over it
    style: Style = .{},
    // swap text and background colors across the whole box, border
    // included (e.g. to mark a selected tab)
    invert: bool = false,
    // make bare http and https urls in the content terminal hyperlinks
    detect_links: bool = false,
};

pub const TextBox = struct {
    focus: *Focus,
    grid: ?Grid,
    options: TextBoxOptions,
    content: std.ArrayList(u21),
    // style runs over content, in order: each covers codepoints up to (not
    // including) its end index
    runs: std.ArrayList(Run),
    lines: std.ArrayList(Line),
    // the detected urls, in order, and the text they link to
    links: std.ArrayList(Link) = .empty,
    link_text: std.ArrayList(u8) = .empty,
    // the span links the runs point into
    run_link_text: std.ArrayList(u8),

    pub const Run = struct {
        end: usize,
        style: Style,
        // the span's link as run_link_text[link_start..][0..link_len], none when empty
        link_start: usize = 0,
        link_len: usize = 0,
    };

    // a url over content [start, end), linking to link_text[text_start..]
    const Link = struct {
        start: usize,
        end: usize,
        text_start: usize,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        content: []const u8,
        options: TextBoxOptions,
    ) !TextBox {
        return initSpans(allocator, &.{.{ .text = content }}, options);
    }

    pub fn initSpans(
        allocator: std.mem.Allocator,
        spans: []const Span,
        options: TextBoxOptions,
    ) !TextBox {
        var decoded = try decodeSpans(allocator, spans, options.tab_start);
        errdefer {
            decoded.content.deinit(allocator);
            decoded.runs.deinit(allocator);
            decoded.run_link_text.deinit(allocator);
        }

        const focus = try Focus.create(allocator, .text_box);

        return .{
            .focus = focus,
            .grid = null,
            .options = options,
            .content = decoded.content,
            .runs = decoded.runs,
            .run_link_text = decoded.run_link_text,
            .lines = .empty,
        };
    }

    pub fn deinit(self: *TextBox, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        self.clearGrid();
        self.lines.deinit(allocator);
        self.content.deinit(allocator);
        self.runs.deinit(allocator);
        self.links.deinit(allocator);
        self.link_text.deinit(allocator);
        self.run_link_text.deinit(allocator);
    }

    pub fn setContent(self: *TextBox, allocator: std.mem.Allocator, content: []const u8) !void {
        try self.setSpans(allocator, &.{.{ .text = content }});
    }

    pub fn setSpans(self: *TextBox, allocator: std.mem.Allocator, spans: []const Span) !void {
        const decoded = try decodeSpans(allocator, spans, self.options.tab_start);
        self.content.deinit(allocator);
        self.runs.deinit(allocator);
        self.run_link_text.deinit(allocator);
        self.content = decoded.content;
        self.runs = decoded.runs;
        self.run_link_text = decoded.run_link_text;
    }

    pub fn build(self: *TextBox, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        const border_size: usize = if (self.options.border) |_| 1 else 0;
        if (constraint.max_size.width) |max_width| {
            if (max_width <= border_size * 2) return;
        }
        if (constraint.max_size.height) |max_height| {
            if (max_height <= border_size * 2) return;
        }

        const max_inner_width = if (constraint.max_size.width) |width| width - border_size * 2 else null;
        try wrapLines(allocator, &self.lines, self.content.items, self.options.wrap_kind, max_inner_width, self.options.wrap_indent);
        // found here rather than when the content is set, since the last
        // grid borrows link_text until this build clears it
        try self.findLinks(allocator);

        const focused = root_focus.grandchild_id == self.getFocus().id;
        const border: ?draw.Border = if (self.options.border) |base| .{ .kind = switch (base.kind) {
            .single => if (focused) .double else .single,
            .single_dashed => if (focused) .double_dashed else .single_dashed,
            .hidden, .double, .double_dashed => base.kind,
        }, .style = base.style } else null;

        const max_lines = if (constraint.max_size.height) |height| height - border_size * 2 else self.lines.items.len;
        const visible_lines = @min(self.lines.items.len, max_lines);

        var content_width: usize = 0;
        for (self.lines.items[0..visible_lines]) |line| {
            const line_width = @max(1, @min(line.width, max_inner_width orelse line.width));
            content_width = @max(content_width, line_width);
        }

        var width = content_width + border_size * 2;
        width = @max(width, constraint.min_size.width orelse width);
        var height = visible_lines + border_size * 2;
        height = @max(height, constraint.min_size.height orelse height);

        if (border_size > 0) {
            const label_width = @max(try wth.displayWidth(self.options.top_label.text), try wth.displayWidth(self.options.bottom_label.text));
            if (label_width > 0) {
                width = @max(width, label_width + border_size * 2);
                if (constraint.max_size.width) |max_width| width = @min(width, max_width);
            }
        }

        var grid = try Grid.init(allocator, .{ .width = width, .height = height });
        errdefer grid.deinit();
        if (!self.options.style.eql(.{})) grid.fill(self.options.style);

        // lines are visited in content order, so cursors walk the runs and links
        var run_index: usize = 0;
        var link_index: usize = 0;
        for (self.lines.items[0..visible_lines], 0..) |line, y| {
            const line_width = @max(1, @min(line.width, max_inner_width orelse line.width));
            var x: usize = line.indent;
            for (self.content.items[line.start..line.end], line.start..) |codepoint, i| {
                const rune_width = wth.cellWidth(codepoint);
                if (x + rune_width > line_width) break;
                while (run_index < self.runs.items.len and self.runs.items[run_index].end <= i) run_index += 1;
                // the last run ends at the content length, so the fallback
                // only matters for empty content
                const run: Run = if (run_index < self.runs.items.len) self.runs.items[run_index] else .{ .end = 0, .style = .{} };
                const cell = try grid.cell(x + border_size, y + border_size);
                cell.style = run.style.over(self.options.style);
                while (link_index < self.links.items.len and self.links.items[link_index].end <= i) link_index += 1;
                if (run.link_len != 0) {
                    cell.link = try grid.addLink(self.run_link_text.items[run.link_start..][0..run.link_len]);
                } else if (link_index < self.links.items.len) {
                    const link = self.links.items[link_index];
                    if (link.start <= i) cell.link = try grid.addLink(self.link_text.items[link.text_start..][0 .. link.end - link.start]);
                }
                try grid.setRune(x + border_size, y + border_size, codepoint);
                x += rune_width;
            }
        }

        self.focus.clear();
        if (border) |b| {
            try draw.border(&grid, b, self.options.round_corners, self.options.top_label, self.options.bottom_label);
        }
        if (self.options.invert) grid.invert();

        self.grid = grid;
        if (root_focus == self.getFocus()) root_focus.refocus();
    }

    pub fn input(self: *TextBox, allocator: std.mem.Allocator, key: inp.Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *TextBox) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: TextBox) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *TextBox) *Focus {
        return self.focus;
    }

    // collect the content's bare urls when the options ask for it
    fn findLinks(self: *TextBox, allocator: std.mem.Allocator) !void {
        self.links.clearRetainingCapacity();
        self.link_text.clearRetainingCapacity();
        if (!self.options.detect_links) return;
        const content = self.content.items;
        var i: usize = 0;
        while (i < content.len) : (i += 1) {
            const prefix_len = urlPrefixLen(content, i) orelse continue;
            var end = i + prefix_len;
            var parens: isize = 0;
            while (end < content.len and isUrlChar(content[end])) : (end += 1) {
                if (content[end] == '(') parens += 1;
                if (content[end] == ')') parens -= 1;
            }
            // trailing punctuation ends the sentence, not the url, as does
            // a closing paren the url didn't open
            while (end > i + prefix_len) : (end -= 1) {
                const c = content[end - 1];
                if (c == ')' and parens < 0) {
                    parens += 1;
                } else if (std.mem.findScalar(u21, &.{ '.', ',', ':', ';', '!', '?', '\'' }, c) == null) break;
            }
            if (end == i + prefix_len) continue;
            try self.links.append(allocator, .{ .start = i, .end = end, .text_start = self.link_text.items.len });
            for (content[i..end]) |c| try self.link_text.append(allocator, @intCast(c));
            i = end - 1;
        }
    }

    // the length of the `http://` or `https://` starting a url at `i`
    fn urlPrefixLen(content: []const u21, i: usize) ?usize {
        if (i > 0 and content[i - 1] < 0x80 and std.ascii.isAlphanumeric(@intCast(content[i - 1]))) return null;
        for ([_][]const u8{ "https://", "http://" }) |prefix| {
            if (i + prefix.len > content.len) continue;
            for (prefix, content[i..][0..prefix.len]) |p, c| {
                if (c != p) break;
            } else return prefix.len;
        }
        return null;
    }

    // printable ascii that can sit inside a bare url
    fn isUrlChar(c: u21) bool {
        return c > ' ' and c < 0x7f and c != '<' and c != '>' and c != '"' and c != '`';
    }

    // tabs become spaces up to the next tab stop
    fn decodeSpans(allocator: std.mem.Allocator, spans: []const Span, tab_start: usize) !struct { content: std.ArrayList(u21), runs: std.ArrayList(Run), run_link_text: std.ArrayList(u8) } {
        var codepoints: std.ArrayList(u21) = .empty;
        errdefer codepoints.deinit(allocator);
        var runs: std.ArrayList(Run) = .empty;
        errdefer runs.deinit(allocator);
        var run_link_text: std.ArrayList(u8) = .empty;
        errdefer run_link_text.deinit(allocator);
        var column: usize = 0;
        for (spans) |span| {
            var utf8 = (try std.unicode.Utf8View.init(span.text)).iterator();
            while (utf8.nextCodepoint()) |codepoint| {
                if (codepoint == '\t') {
                    const spaces = if (column < tab_start)
                        tab_start - column
                    else
                        tab_width - (column - tab_start) % tab_width;
                    try codepoints.appendNTimes(allocator, ' ', spaces);
                    column += spaces;
                    continue;
                }
                try codepoints.append(allocator, codepoint);
                column = if (codepoint == '\n') 0 else column + wth.cellWidth(codepoint);
            }
            const link = span.link orelse "";
            try runs.append(allocator, .{ .end = codepoints.items.len, .style = span.style, .link_start = run_link_text.items.len, .link_len = link.len });
            try run_link_text.appendSlice(allocator, link);
        }
        return .{ .content = codepoints, .runs = runs, .run_link_text = run_link_text };
    }
};

// a wrapped line: the content indices [start, end), drawn `indent` cells in,
// and their display width including the indent
pub const Line = struct {
    start: usize,
    end: usize,
    width: usize,
    indent: usize = 0,
};

// replace `lines` with `content` wrapped at `max_width`; unbounded when null,
// where only newlines break. word wrapping starts continuation rows
// `wrap_indent` cells in when that leaves room for content.
pub fn wrapLines(allocator: std.mem.Allocator, lines: *std.ArrayList(Line), content: []const u21, kind: WrapKind, max_width: ?usize, wrap_indent: usize) !void {
    lines.clearRetainingCapacity();
    const width = max_width orelse return wrapChars(allocator, lines, content, null);
    switch (kind) {
        .none => try wrapChars(allocator, lines, content, null),
        .char => try wrapChars(allocator, lines, content, width),
        .word => try wrapWords(allocator, lines, content, width, if (wrap_indent < width) wrap_indent else 0),
    }
}

fn wrapChars(allocator: std.mem.Allocator, lines: *std.ArrayList(Line), content: []const u21, max_width: ?usize) !void {
    var start: usize = 0;
    var width: usize = 0;
    for (content, 0..) |codepoint, i| {
        if (codepoint == '\n') {
            try lines.append(allocator, .{ .start = start, .end = i, .width = width });
            start = i + 1;
            width = 0;
            continue;
        }

        const rune_width = wth.cellWidth(codepoint);
        if (max_width) |limit| {
            if (width > 0 and width + rune_width > limit) {
                try lines.append(allocator, .{ .start = start, .end = i, .width = width });
                start = i;
                width = 0;
            }
        }
        width += rune_width;
    }
    try lines.append(allocator, .{ .start = start, .end = content.len, .width = width });
}

fn wrapWords(allocator: std.mem.Allocator, lines: *std.ArrayList(Line), content: []const u21, max_width: usize, wrap_indent: usize) !void {
    // the row being filled: content [line_start, line_end) through its last word
    var line_start: usize = 0;
    var line_end: usize = 0;
    var line_width: usize = 0;
    var line_indent: usize = 0;
    // whitespace after the row's last word, counted only if another word joins it
    var gap: usize = 0;
    var i: usize = 0;

    while (i < content.len) {
        const codepoint = content[i];
        if (codepoint == '\n') {
            try lines.append(allocator, .{ .start = line_start, .end = line_end, .width = line_width, .indent = line_indent });
            i += 1;
            line_start = i;
            line_end = i;
            line_width = 0;
            line_indent = 0;
            gap = 0;
            continue;
        }

        if (codepoint == ' ' or codepoint == '\t') {
            // leading whitespace isn't skipped: line_start stays before it
            // until the line's first word decides whether to keep it
            if (line_width > 0) gap += 1;
            i += 1;
            continue;
        }

        const word_start = i;
        var word_width: usize = 0;
        while (i < content.len) : (i += 1) {
            const current = content[i];
            if (current == '\n' or current == ' ' or current == '\t') break;
            // a wide rune is a word of its own, since the scripts that use
            // them don't put spaces between words
            const rune_width = wth.cellWidth(current);
            if (rune_width == 2) {
                if (i == word_start) {
                    word_width = 2;
                    i += 1;
                }
                break;
            }
            word_width += rune_width;
        }
        const word_end = i;

        // a line's first word keeps the indentation before it when both
        // fit; otherwise the indentation is dropped
        if (line_width == 0) {
            const indent = word_start - line_start;
            if (indent + word_width <= max_width) {
                line_width = indent;
            } else {
                line_start = word_start;
            }
        }

        if (line_width + gap + word_width <= max_width) {
            line_end = word_end;
            line_width += gap + word_width;
        } else if (wrap_indent + word_width <= max_width) {
            try lines.append(allocator, .{ .start = line_start, .end = line_end, .width = line_width, .indent = line_indent });
            line_start = word_start;
            line_end = word_end;
            line_width = wrap_indent + word_width;
            line_indent = wrap_indent;
        } else {
            // a word too wide for a continuation row fills the rest of this
            // row, then splits across continuation rows
            if (line_width > 0 and line_width + gap + wth.cellWidth(content[word_start]) > max_width) {
                try lines.append(allocator, .{ .start = line_start, .end = line_end, .width = line_width, .indent = line_indent });
                line_start = word_start;
                const first_w = wth.cellWidth(content[word_start]);
                line_indent = if (wrap_indent + first_w <= max_width) wrap_indent else 0;
                line_width = line_indent;
            } else {
                line_width += gap;
            }
            for (content[word_start..word_end], word_start..) |current, index| {
                const rune_width = wth.cellWidth(current);
                if (line_width > line_indent and line_width + rune_width > max_width) {
                    try lines.append(allocator, .{ .start = line_start, .end = index, .width = line_width, .indent = line_indent });
                    line_start = index;
                    line_indent = if (wrap_indent + rune_width <= max_width) wrap_indent else 0;
                    line_width = line_indent;
                }
                line_width += rune_width;
            }
            line_end = word_end;
        }
        gap = 0;
    }

    try lines.append(allocator, .{ .start = line_start, .end = line_end, .width = line_width, .indent = line_indent });
}

pub const TextInputOptions = struct {
    border: ?draw.Border = .single_dashed,
    round_corners: bool = false,
    // visible width in codepoints, excluding the border (null = fill
    // the available width)
    visible_width: ?usize = 20,
    // when true, every character is rendered as a bullet so the
    // actual content isn't visible on screen
    password: bool = false,
    // optional labels rendered over the top and bottom borders. when
    // empty, that border is drawn unchanged.
    top_label: Span = .{},
    bottom_label: Span = .{},
    // optional form-field name; the web renderer emits it as the
    // HTML `name` attribute so the value is submitted with that key.
    name: []const u8 = "",
    // prevent changes to the content while retaining cursor navigation
    read_only: bool = false,
    // when false, the content (and cursor) aren't drawn into the grid
    render_content: bool = true,
    // edit multiple lines: enter inserts a newline, long lines soft
    // word-wrap, and the height grows with the content
    multiline: bool = false,
    // when false, multiline rows only break at newlines and long ones
    // are clipped
    wrap: bool = true,
    // content rows shown, fixed: shorter content leaves blank rows,
    // longer content scrolls (null = grow with the content, bounded
    // only by the constraint)
    visible_height: ?usize = null,
    // options for multiline scrolling; only fill, show_bar, and
    // web_native are honored
    scroll: ScrollOptions = .{},
    // style for the whole input, border included
    style: Style = .{},
    // swap text and background colors across the whole input, border
    // included. the cursor flips back so it stays visible.
    invert: bool = false,
};

pub const TextInput = struct {
    focus: *Focus,
    grid: ?Grid,
    content: std.ArrayList(u21),
    cursor: usize,
    scroll_offset: usize,
    options: TextInputOptions,
    // multiline state: content index where each visual row starts, the
    // first displayed row, and the wrap width of the last build (so input
    // can recompute the rows between builds)
    row_starts: std.ArrayList(usize),
    row_offset: usize,
    last_wrap_width: ?usize,

    pub fn init(allocator: std.mem.Allocator, options: TextInputOptions) !TextInput {
        return .{
            .focus = try Focus.create(allocator, if (options.password)
                .text_input_password
            else if (options.multiline)
                .text_area
            else
                .text_input),
            .grid = null,
            .content = .empty,
            .cursor = 0,
            .scroll_offset = 0,
            .options = options,
            .row_starts = .empty,
            .row_offset = 0,
            .last_wrap_width = null,
        };
    }

    pub fn deinit(self: *TextInput, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        self.clearGrid();
        self.content.deinit(allocator);
        self.row_starts.deinit(allocator);
    }

    // replace all typed content at once. cursor lands at the end so
    // subsequent edits (or rendering) treat it as the new state.
    pub fn setContent(self: *TextInput, allocator: std.mem.Allocator, bytes: []const u8) !void {
        var content: std.ArrayList(u21) = .empty;
        errdefer content.deinit(allocator);
        var utf8 = (try std.unicode.Utf8View.init(bytes)).iterator();
        while (utf8.nextCodepoint()) |cp| {
            try content.append(allocator, cp);
        }

        self.content.deinit(allocator);
        self.content = content;
        self.cursor = self.content.items.len;
        self.scroll_offset = 0;
        self.row_offset = 0;
    }

    pub fn clear(self: *TextInput, allocator: std.mem.Allocator) void {
        self.content.clearAndFree(allocator);
        self.cursor = 0;
        self.scroll_offset = 0;
        self.row_offset = 0;
    }

    // encode the stored codepoints into a single owned utf-8 buffer
    pub fn text(self: *const TextInput, allocator: std.mem.Allocator) ![]u8 {
        var text_buffer: std.ArrayList(u8) = .empty;
        errdefer text_buffer.deinit(allocator);
        for (self.content.items) |cp| {
            var encoded: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(cp, &encoded);
            try text_buffer.appendSlice(allocator, encoded[0..len]);
        }
        return text_buffer.toOwnedSlice(allocator);
    }

    // display columns the codepoint at content index i occupies on
    // screen. password mode renders a bullet regardless of the hidden
    // codepoint, so everything is one column there.
    fn contentCellWidth(self: *const TextInput, i: usize) usize {
        if (self.options.password) return 1;
        return wth.cellWidth(self.content.items[i]);
    }

    // display columns of the content range [start, end)
    fn columnsBetween(self: *const TextInput, start: usize, end: usize) usize {
        var total: usize = 0;
        for (start..end) |i| total += self.contentCellWidth(i);
        return total;
    }

    // rebuild row_starts: the content index where each visual row begins.
    // rows break on "\n" (kept in the row, stripped for display) and soft
    // word-wrap at wrap_width display columns, so every index lands in
    // exactly one row.
    fn computeRowStarts(self: *TextInput, allocator: std.mem.Allocator, wrap_width: usize) !void {
        self.row_starts.clearRetainingCapacity();
        try self.row_starts.append(allocator, 0);
        var col: usize = 0;
        var last_space: ?usize = null;
        for (self.content.items, 0..) |cp, i| {
            if (cp == '\n') {
                try self.row_starts.append(allocator, i + 1);
                col = 0;
                last_space = null;
                continue;
            }
            const w = self.contentCellWidth(i);
            // an overflowing space stays put as trailing whitespace
            // instead of opening a row of its own; the next word breaks
            const is_space = cp == ' ';
            if (self.options.wrap and !is_space and col > 0 and col + w > wrap_width) {
                // break after the row's last space if it has one,
                // otherwise char-wrap
                const start = if (last_space) |space| space + 1 else i;
                try self.row_starts.append(allocator, start);
                col = self.columnsBetween(start, i);
                last_space = null;
            }
            if (is_space) last_space = i;
            col += w;
        }
    }

    // the visual row the cursor currently sits on
    fn cursorRow(self: *const TextInput) usize {
        var row = self.row_starts.items.len - 1;
        while (self.row_starts.items[row] > self.cursor) row -= 1;
        return row;
    }

    // the largest cursor index on the row: its "\n" (or last soft-wrapped
    // char) when another row follows, else the end of the content
    fn rowMaxIndex(self: *const TextInput, row: usize) usize {
        return if (row + 1 < self.row_starts.items.len)
            self.row_starts.items[row + 1] - 1
        else
            self.content.items.len;
    }

    // for parents routing arrow keys: whether up/down has a row to move
    // to, or should move focus out of the input instead
    pub fn cursorOnFirstRow(self: *TextInput, allocator: std.mem.Allocator) !bool {
        if (!self.options.multiline) return true;
        const wrap_width = self.last_wrap_width orelse return true;
        try self.computeRowStarts(allocator, wrap_width);
        return self.cursorRow() == 0;
    }

    pub fn cursorOnLastRow(self: *TextInput, allocator: std.mem.Allocator) !bool {
        if (!self.options.multiline) return true;
        const wrap_width = self.last_wrap_width orelse return true;
        try self.computeRowStarts(allocator, wrap_width);
        return self.cursorRow() == self.row_starts.items.len - 1;
    }

    pub fn build(self: *TextInput, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();

        const focused = root_focus.grandchild_id == self.focus.id;
        const effective_border: ?draw.Border = if (self.options.border) |base| .{ .kind = switch (base.kind) {
            .single => if (focused) .double else .single,
            .single_dashed => if (focused) .double_dashed else .single_dashed,
            .hidden, .double, .double_dashed => base.kind,
        }, .style = base.style } else null;

        const border_size: usize = if (effective_border) |_| 1 else 0;
        const min_height: usize = 1 + border_size * 2;
        if (constraint.max_size.height) |max_height| {
            if (max_height < min_height) return;
        }
        var height = @max(min_height, constraint.min_size.height orelse min_height);
        if (constraint.max_size.height) |max_height| height = @min(height, max_height);

        // width is fixed at the option's visible_width (longer content
        // scrolls horizontally inside it), or fills the constraint. an
        // unbounded fill has no width to take, so it renders nothing.
        const width: usize = blk: {
            const visible_width = self.options.visible_width orelse break :blk constraint.max_size.width orelse constraint.min_size.width orelse return;
            // widen for the labels so they stay visible between the corners
            const label_min = if (border_size > 0)
                @max(try wth.displayWidth(self.options.top_label.text), try wth.displayWidth(self.options.bottom_label.text))
            else
                0;
            var desired_width = @max(visible_width, label_min) + border_size * 2;
            if (constraint.min_size.width) |min_width| desired_width = @max(desired_width, min_width);
            break :blk if (constraint.max_size.width) |max_width|
                @min(desired_width, max_width)
            else
                desired_width;
        };

        if (width <= border_size * 2) return;

        const inner_width = width - border_size * 2;

        if (self.options.multiline) {
            try self.buildMultiline(allocator, constraint, root_focus, effective_border, width, inner_width);
            return;
        }

        // keep the cursor inside the visible window, measured in display
        // columns (a wide rune fills two)
        if (self.cursor < self.scroll_offset) {
            self.scroll_offset = self.cursor;
        } else {
            // the cursor's own cell: a content rune, or one trailing
            // space column when it sits past the end. the window can
            // land at most on the cursor itself — a wide cursor rune in
            // a one-column window just doesn't render.
            const cursor_w: usize = if (self.cursor < self.content.items.len) self.contentCellWidth(self.cursor) else 1;
            var cursor_columns = self.columnsBetween(self.scroll_offset, self.cursor) + cursor_w;
            while (self.scroll_offset < self.cursor and cursor_columns > inner_width) {
                cursor_columns -= self.contentCellWidth(self.scroll_offset);
                self.scroll_offset += 1;
            }
        }

        // deleting text can leave the window part empty while more text is
        // hidden to its left. pull the window back while the text after it,
        // plus the column the cursor takes past the end, still fits
        var tail_columns: usize = 1;
        var tail_index = self.scroll_offset;
        while (tail_index < self.content.items.len and tail_columns <= inner_width) : (tail_index += 1) {
            tail_columns += self.contentCellWidth(tail_index);
        }
        while (self.scroll_offset > 0) {
            const w = self.contentCellWidth(self.scroll_offset - 1);
            if (tail_columns + w > inner_width) break;
            tail_columns += w;
            self.scroll_offset -= 1;
        }

        var grid = try Grid.init(allocator, .{ .width = width, .height = height });
        errdefer grid.deinit();
        if (!self.options.style.eql(.{})) grid.fill(self.options.style);

        const has_focus = root_focus.grandchild_id == self.focus.id;

        // text + cursor (skipped when an external overlay owns the display)
        if (self.options.render_content) {
            var col: usize = 0;
            var content_index = self.scroll_offset;
            const cell_y = border_size;
            while (col < inner_width) {
                const cell_x = col + border_size;
                if (content_index < self.content.items.len) {
                    const w = self.contentCellWidth(content_index);
                    // a wide rune that doesn't fit the last column is
                    // left undrawn
                    if (col + w > inner_width) break;
                    if (content_index == self.cursor and has_focus) {
                        (try grid.cell(cell_x, cell_y)).style.inverted = true;
                    }
                    try grid.setRune(cell_x, cell_y, if (self.options.password) '•' else self.content.items[content_index]);
                    col += w;
                    content_index += 1;
                } else {
                    if (self.cursor == content_index and has_focus) {
                        // cursor sits past the last char — paint a space underneath
                        try grid.setRune(cell_x, cell_y, ' ');
                        (try grid.cell(cell_x, cell_y)).style.inverted = true;
                    }
                    break;
                }
            }
        }

        // border
        if (effective_border) |border| {
            try draw.border(&grid, border, self.options.round_corners, self.options.top_label, self.options.bottom_label);
        }
        if (self.options.invert) grid.invert();

        self.grid = grid;
    }

    fn viewportRows(self: *const TextInput, rows: usize, min_rows: usize, avail_rows: ?usize) usize {
        if (self.options.scroll.fill) {
            if (avail_rows) |available| return available;
        }
        const wanted = @max(if (self.options.visible_height) |v| @max(1, v) else rows, min_rows);
        return @min(wanted, avail_rows orelse wanted);
    }

    fn buildMultiline(self: *TextInput, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus, effective_border: ?draw.Border, width: usize, inner_width: usize) !void {
        const border_size: usize = if (effective_border) |_| 1 else 0;

        // rows the constraint allows; null = unbounded. A bounded height
        // that cannot fit the borders and one content row renders nothing,
        // matching the other widgets' zero-budget behavior.
        const avail_rows: ?usize = if (constraint.max_size.height) |max_height|
            max_height -| border_size * 2
        else
            null;
        if (avail_rows) |available| {
            if (available == 0) return;
        }
        const min_rows = (constraint.min_size.height orelse 0) -| border_size * 2;

        // one column is reserved so the caret can sit past a full row;
        // when the rows overflow, another goes to the scroll bar (which
        // only adds rows, so the bar decision can't flip back)
        var bar: usize = 0;
        var wrap_width = @max(1, inner_width -| 1);
        try self.computeRowStarts(allocator, wrap_width);
        var rows = self.row_starts.items.len;
        var vp_h = self.viewportRows(rows, min_rows, avail_rows);
        if (inner_width > 1 and rows > vp_h and self.options.scroll.show_bar and !self.options.scroll.web_native) {
            bar = 1;
            wrap_width = @max(1, inner_width -| 2);
            try self.computeRowStarts(allocator, wrap_width);
            rows = self.row_starts.items.len;
            vp_h = self.viewportRows(rows, min_rows, avail_rows);
        }
        self.last_wrap_width = wrap_width;

        // keep the cursor's row inside the visible window
        const cur_row = self.cursorRow();
        if (cur_row < self.row_offset) {
            self.row_offset = cur_row;
        } else if (cur_row >= self.row_offset + vp_h) {
            self.row_offset = cur_row + 1 - vp_h;
        }
        self.row_offset = @min(self.row_offset, rows -| vp_h);

        var grid = try Grid.init(allocator, .{ .width = width, .height = vp_h + border_size * 2 });
        errdefer grid.deinit();
        if (!self.options.style.eql(.{})) grid.fill(self.options.style);

        const has_focus = root_focus.grandchild_id == self.focus.id;

        // rows + cursor (skipped when an external overlay owns the display)
        if (self.options.render_content) {
            const content_width = inner_width - bar;
            for (0..vp_h) |view_row| {
                const row = self.row_offset + view_row;
                if (row >= rows) break;
                const start = self.row_starts.items[row];
                var end = if (row + 1 < rows) self.row_starts.items[row + 1] else self.content.items.len;
                if (end > start and self.content.items[end - 1] == '\n') end -= 1;
                var col: usize = 0;
                for (start..end) |i| {
                    const w = self.contentCellWidth(i);
                    if (col + w > content_width) break;
                    try grid.setRune(border_size + col, border_size + view_row, if (self.options.password) '•' else self.content.items[i]);
                    col += w;
                }
            }

            if (has_focus) {
                const cur_col = self.columnsBetween(self.row_starts.items[cur_row], self.cursor);
                if (cur_col < inner_width - bar) {
                    const view_row = cur_row - self.row_offset;
                    const cursor_x = border_size + cur_col;
                    const cursor_y = border_size + view_row;
                    const cursor_cell = try grid.cell(cursor_x, cursor_y);
                    if (cursor_cell.rune == 0 and !cursor_cell.continuation) {
                        try grid.setRune(cursor_x, cursor_y, ' ');
                    }
                    cursor_cell.style.inverted = true;
                    if (cur_col + 1 < inner_width - bar) {
                        const next_cell = try grid.cell(cursor_x + 1, cursor_y);
                        if (next_cell.continuation) next_cell.style.inverted = true;
                    }
                }
            }

            if (bar == 1) {
                try draw.scrollBarVert(&grid, border_size + inner_width - 1, border_size, vp_h, rows, vp_h, @intCast(self.row_offset));
            }
        }

        if (effective_border) |border| {
            try draw.border(&grid, border, self.options.round_corners, self.options.top_label, self.options.bottom_label);
        }
        if (self.options.invert) grid.invert();

        self.grid = grid;
    }

    // move the cursor to the cell a left click landed on. the root focus
    // knows where the last build put the input on screen.
    fn click(self: *TextInput, allocator: std.mem.Allocator, mouse: inp.Mouse, root_focus: *Focus) !void {
        if (mouse.button != .left or !self.options.render_content) return;
        const r = (root_focus.children.get(self.focus.id) orelse return).rect;
        if (mouse.x < r.x or mouse.y < r.y or mouse.x >= r.x + r.size.width or mouse.y >= r.y + r.size.height) return;
        // the clicked row's first index and the last the cursor can take.
        // a click on the border counts as one on the nearest cell.
        const border_size: usize = if (self.options.border != null) 1 else 0;
        const inner_w = r.size.width -| border_size * 2;
        const inner_h = r.size.height -| border_size * 2;
        if (inner_w == 0 or inner_h == 0) return;
        var col = @min((mouse.x - r.x) -| border_size, inner_w - 1);
        var start = self.scroll_offset;
        var max = self.content.items.len;
        if (self.options.multiline) {
            try self.computeRowStarts(allocator, self.last_wrap_width orelse return);
            const view_row = @min((mouse.y - r.y) -| border_size, inner_h - 1);
            const row = @min(self.row_offset + view_row, self.row_starts.items.len - 1);
            start = self.row_starts.items[row];
            max = self.rowMaxIndex(row);
        }
        self.cursor = start;
        while (self.cursor < max and col >= self.contentCellWidth(self.cursor)) : (self.cursor += 1) {
            col -= self.contentCellWidth(self.cursor);
        }
    }

    pub fn input(self: *TextInput, allocator: std.mem.Allocator, key: inp.Key, root_focus: *Focus) !void {
        if (self.options.read_only) switch (key) {
            .enter, .delete, .backspace, .codepoint => return,
            else => {},
        };
        if (self.options.multiline) {
            switch (key) {
                .enter => {
                    try self.content.insert(allocator, self.cursor, '\n');
                    self.cursor += 1;
                    return;
                },
                .arrow_up, .arrow_down, .home, .end => {
                    const wrap_width = self.last_wrap_width orelse return;
                    try self.computeRowStarts(allocator, wrap_width);
                    const row = self.cursorRow();
                    switch (key) {
                        .arrow_up, .arrow_down => {
                            const target_row = if (key == .arrow_up) blk: {
                                if (row == 0) return;
                                break :blk row - 1;
                            } else blk: {
                                if (row + 1 >= self.row_starts.items.len) return;
                                break :blk row + 1;
                            };
                            var col = self.columnsBetween(self.row_starts.items[row], self.cursor);
                            const max = self.rowMaxIndex(target_row);
                            var i = self.row_starts.items[target_row];
                            while (i < max and col >= self.contentCellWidth(i)) : (i += 1) {
                                col -= self.contentCellWidth(i);
                            }
                            self.cursor = i;
                        },
                        .home => self.cursor = self.row_starts.items[row],
                        .end => self.cursor = self.rowMaxIndex(row),
                        else => unreachable,
                    }
                    return;
                },
                else => {},
            }
        }
        switch (key) {
            .arrow_left => self.cursor -|= 1,
            .arrow_right => if (self.cursor < self.content.items.len) {
                self.cursor += 1;
            },
            .home => self.cursor = 0,
            .end => self.cursor = self.content.items.len,
            .delete => if (self.cursor < self.content.items.len) {
                _ = self.content.orderedRemove(self.cursor);
            },
            .backspace => if (self.cursor > 0) {
                _ = self.content.orderedRemove(self.cursor - 1);
                self.cursor -= 1;
            },
            .codepoint => |cp| {
                // ignore control characters; only printable text is inserted
                if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return;
                try self.content.insert(allocator, self.cursor, cp);
                self.cursor += 1;
            },
            .mouse => |mouse| try self.click(allocator, mouse, root_focus),
            else => {},
        }
    }

    pub fn clearGrid(self: *TextInput) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: TextInput) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *TextInput) *Focus {
        return self.focus;
    }
};

pub const ScrollDirection = enum {
    vert,
    horiz,
    both,
};

pub const ScrollOptions = struct {
    direction: ScrollDirection = .vert,
    show_bar: bool = true,
    // when true, expose the full unclipped content (and skip the text
    // scrollbar and focus-rect clipping) so a web renderer can place the
    // content in a natively-scrollable element
    web_native: bool = false,
    // when true, the grid fills its bounded viewport (content drawn at the
    // top-left, any scroll bar pinned to the far edge) instead of shrinking
    // to the content. lets a bordered/parent layout keep the bar at its
    // edge even when the content is smaller than the viewport.
    fill: bool = false,
};

pub fn Scroll(comptime Widget: type) type {
    return struct {
        grid: ?Grid,
        child: *Widget,
        x: isize,
        y: isize,
        options: ScrollOptions,
        // the content viewport of the last build, bars excluded. unlike the grid
        // it survives clearGrid, which a parent calls once it has drawn the grid.
        viewport: ?layout.Size = null,
        // the content's size on the last build, which outlives the content
        // grid the terminal path frees
        content_size: ?layout.Size = null,

        // subtract a scroll bar's reserved column/row from an optional size
        // constraint, keeping at least one cell. a null (unbounded) size stays null.
        fn subReserve(size: ?usize, reserve: usize) ?usize {
            return if (size) |s| (if (s > reserve) s - reserve else 1) else null;
        }

        // an unbounded axis has no viewport, so its offset is left alone
        fn clampOffsets(self: *Scroll(Widget), content: layout.Size, view_w: ?usize, view_h: ?usize) void {
            if (view_w) |w| self.x = std.math.clamp(self.x, 0, if (content.width > w) @as(isize, @intCast(content.width - w)) else 0);
            if (view_h) |h| self.y = std.math.clamp(self.y, 0, if (content.height > h) @as(isize, @intCast(content.height - h)) else 0);
        }

        // the constraint to lay the child out under, shrinking the bounded axis
        // by the column/row each bar reserves so content never sits under it.
        fn childConstraint(direction: ScrollDirection, constraint: layout.Constraint, reserve_w: usize, reserve_h: usize) layout.Constraint {
            const min_size: layout.MaybeSize = .{
                .width = if (constraint.min_size.width) |w| w -| reserve_w else null,
                .height = if (constraint.min_size.height) |h| h -| reserve_h else null,
            };
            return switch (direction) {
                .vert => .{
                    .min_size = min_size,
                    .max_size = .{ .width = subReserve(constraint.max_size.width, reserve_w), .height = null },
                },
                .horiz => .{
                    .min_size = min_size,
                    .max_size = .{ .width = null, .height = subReserve(constraint.max_size.height, reserve_h) },
                },
                .both => .{
                    .min_size = min_size,
                    .max_size = .{ .width = null, .height = null },
                },
            };
        }

        pub fn init(allocator: std.mem.Allocator, widget: Widget, options: ScrollOptions) !Scroll(Widget) {
            const child = try allocator.create(Widget);
            errdefer allocator.destroy(child);
            child.* = widget;
            return .{
                .grid = null,
                .child = child,
                .x = 0,
                .y = 0,
                .options = options,
            };
        }

        pub fn deinit(self: *Scroll(Widget), allocator: std.mem.Allocator) void {
            self.clearGrid();
            self.child.deinit(allocator);
            allocator.destroy(self.child);
        }

        pub fn build(self: *Scroll(Widget), allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
            self.clearGrid();
            // drop the borrowed content grid before the child can rebuild
            self.getFocus().scroll = null;
            self.viewport = null;
            self.content_size = null;

            if (constraint.max_size.width == 0 or constraint.max_size.height == 0) {
                self.getFocus().clear();
                self.child.clearGrid();
                return;
            }

            // lay the child out at the full viewport first so we can tell whether
            // it actually overflows. a bar (and the column/row it steals) is only
            // worth showing when the content doesn't fit.
            const dir = self.options.direction;
            try self.child.build(allocator, childConstraint(dir, constraint, 0, 0), root_focus);

            // web-native mode: the browser scrolls a real element holding the
            // full content, so keep self.grid only as the viewport footprint (for
            // the parent's layout), hand the full child grid to the renderer via
            // the focus node, and leave the child's focus rects in content space
            // (no clip/shift) and draw no scrollbar.
            if (self.options.web_native) {
                if (self.child.getGrid()) |child_grid| {
                    const avail_w = constraint.max_size.width orelse child_grid.size.width;
                    const avail_h = constraint.max_size.height orelse child_grid.size.height;
                    const content_w = @max(1, if (self.options.fill) avail_w else @min(child_grid.size.width, avail_w));
                    const content_h = @max(1, if (self.options.fill) avail_h else @min(child_grid.size.height, avail_h));
                    self.clampOffsets(child_grid.size, constraint.max_size.width, constraint.max_size.height);
                    self.grid = try Grid.initFromGrid(allocator, child_grid, .{ .width = content_w, .height = content_h }, 0, 0);
                    self.viewport = .{ .width = content_w, .height = content_h };
                    self.content_size = child_grid.size;
                    self.getFocus().scroll = .{
                        .content = child_grid,
                        .offset_x = self.x,
                        .offset_y = self.y,
                        .direction = dir,
                    };
                }
                return;
            }

            var reserve_w: usize = 0;
            var reserve_h: usize = 0;
            if (self.options.show_bar) {
                const can_vert = dir == .vert or dir == .both;
                const can_horiz = dir == .horiz or dir == .both;
                // a bar shrinks the cross viewport by one, which can tip the
                // other axis into overflowing — or, once min_size shrinks for a
                // .both child, let a spurious cross bar drop back out.
                for (0..2) |_| {
                    const measured = self.child.getGrid() orelse break;
                    const vp_w = constraint.max_size.width orelse measured.size.width;
                    const vp_h = constraint.max_size.height orelse measured.size.height;
                    var next_w: usize = 0;
                    var next_h: usize = 0;
                    for (0..2) |_| {
                        // hide the bar if there isn't room for it and at
                        // least one column or row of content
                        next_w = if (can_vert and vp_w > 1 and measured.size.height > vp_h -| next_h) 1 else 0;
                        next_h = if (can_horiz and vp_h > 1 and measured.size.width > vp_w -| next_w) 1 else 0;
                    }
                    if (next_w == reserve_w and next_h == reserve_h) break;
                    reserve_w = next_w;
                    reserve_h = next_h;
                    if (dir != .both or constraint.min_size.width != null or constraint.min_size.height != null) {
                        try self.child.build(allocator, childConstraint(dir, constraint, reserve_w, reserve_h), root_focus);
                    }
                }
            }

            if (self.child.getGrid()) |child_grid| {
                const bound_w = subReserve(constraint.max_size.width, reserve_w);
                const bound_h = subReserve(constraint.max_size.height, reserve_h);
                const avail_w = bound_w orelse child_grid.size.width;
                const avail_h = bound_h orelse child_grid.size.height;
                const content_w = @max(1, if (self.options.fill) avail_w else @min(child_grid.size.width, avail_w));
                const content_h = @max(1, if (self.options.fill) avail_h else @min(child_grid.size.height, avail_h));
                self.clampOffsets(child_grid.size, bound_w, bound_h);

                var grid = try Grid.init(allocator, .{
                    .width = content_w + reserve_w,
                    .height = content_h + reserve_h,
                });
                errdefer grid.deinit();
                try grid.drawGridView(child_grid, .{ .width = content_w, .height = content_h }, self.x, self.y);
                if (reserve_w == 1) {
                    try draw.scrollBarVert(&grid, content_w, 0, content_h, child_grid.size.height, content_h, self.y);
                }
                if (reserve_h == 1) {
                    try draw.scrollBarHoriz(&grid, 0, content_h, content_w, child_grid.size.width, content_w, self.x);
                }
                self.grid = grid;
                self.viewport = .{ .width = content_w, .height = content_h };
                self.content_size = child_grid.size;
                self.getFocus().scroll = .{
                    .content = null,
                    .offset_x = self.x,
                    .offset_y = self.y,
                    .direction = dir,
                };

                // the child registered its focusable descendants at content-space
                // coordinates; shift them into the viewport (by the scroll offset)
                // and clip to the visible area so click hit-testing lines up with
                // what's drawn. anything scrolled out of view becomes zero-size,
                // which never matches a hit-test.
                const view_w: isize = @intCast(content_w);
                const view_h: isize = @intCast(content_h);
                var iter = self.getFocus().children.iterator();
                while (iter.next()) |entry| {
                    const r = &entry.value_ptr.rect;
                    const x0 = @max(@as(isize, @intCast(r.x)) - self.x, 0);
                    const y0 = @max(@as(isize, @intCast(r.y)) - self.y, 0);
                    const x1 = @min(@as(isize, @intCast(r.x + r.size.width)) - self.x, view_w);
                    const y1 = @min(@as(isize, @intCast(r.y + r.size.height)) - self.y, view_h);
                    r.* = if (x1 > x0 and y1 > y0)
                        .{ .x = @intCast(x0), .y = @intCast(y0), .size = .{ .width = @intCast(x1 - x0), .height = @intCast(y1 - y0) } }
                    else
                        .{ .x = 0, .y = 0, .size = .{ .width = 0, .height = 0 } };
                }

                // only the viewport is shown, so the content needn't stay
                self.child.clearGrid();
            }
        }

        pub fn input(self: *Scroll(Widget), allocator: std.mem.Allocator, key: inp.Key, root_focus: *Focus) !void {
            try self.child.input(allocator, key, root_focus);
        }

        // the content stays with the child, so a renderer can still read it
        // after a parent frees this viewport
        pub fn clearGrid(self: *Scroll(Widget)) void {
            if (self.grid) |*grid| {
                grid.deinit();
                self.grid = null;
            }
        }

        pub fn getGrid(self: Scroll(Widget)) ?Grid {
            return self.grid;
        }

        // the offset that shows [start, start + length) in a viewport of
        // `view` cells: the span's start when that lies before the offset or
        // the span exceeds the viewport, otherwise just far enough along to
        // reach its end
        fn offsetToShow(offset: isize, start: isize, length: usize, view: usize) isize {
            if (start < offset) return start;
            return @max(offset, @min(start, start + @as(isize, @intCast(length)) - @as(isize, @intCast(view))));
        }

        pub fn scrollToRect(self: *Scroll(Widget), rect: layout.IRect) void {
            const viewport = self.viewport orelse return;
            if (self.options.direction == .horiz or self.options.direction == .both) {
                self.x = offsetToShow(self.x, rect.x, rect.size.width, viewport.width);
            }
            if (self.options.direction == .vert or self.options.direction == .both) {
                self.y = offsetToShow(self.y, rect.y, rect.size.height, viewport.height);
            }
        }

        // keep the scroll offsets within the content, using the last build's
        // viewport and content
        pub fn clampToContent(self: *Scroll(Widget)) void {
            const viewport = self.viewport orelse return;
            const content = self.content_size orelse return;
            self.clampOffsets(content, viewport.width, viewport.height);
        }

        pub fn getFocus(self: *Scroll(Widget)) *Focus {
            return self.child.getFocus();
        }
    };
}

pub fn Stack(comptime Widget: type) type {
    return struct {
        focus: *Focus,
        children: std.array_hash_map.Auto(usize, Widget),

        pub fn init(allocator: std.mem.Allocator) !Stack(Widget) {
            return .{
                .focus = try Focus.create(allocator, .container),
                .children = .empty,
            };
        }

        pub fn deinit(self: *Stack(Widget), allocator: std.mem.Allocator) void {
            self.focus.destroy(allocator);
            for (self.children.values()) |*child| {
                child.deinit(allocator);
            }
            self.children.deinit(allocator);
        }

        pub fn build(self: *Stack(Widget), allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
            self.clearGrid();
            self.getFocus().clear();
            if (self.getSelected()) |selected_widget| {
                try selected_widget.build(allocator, constraint, root_focus);
                if (selected_widget.getGrid()) |child_grid| {
                    try self.getFocus().addChild(allocator, selected_widget.getFocus(), child_grid.size, 0, 0);
                }
            }
            // as the root, recover focus the way a Box does when this build
            // dropped the widget that held it
            if (root_focus == self.getFocus()) root_focus.refocus();
        }

        pub fn input(self: *Stack(Widget), allocator: std.mem.Allocator, key: inp.Key, root_focus: *Focus) !void {
            if (self.getSelected()) |selected_widget| {
                try selected_widget.input(allocator, key, root_focus);
            }
        }

        // every child's grid, not only the selected one's: the selection
        // may have moved since the last build, leaving the old child's behind
        pub fn clearGrid(self: *Stack(Widget)) void {
            for (self.children.values()) |*child| {
                child.clearGrid();
            }
        }

        pub fn getGrid(self: Stack(Widget)) ?Grid {
            if (self.getSelected()) |selected_widget| {
                return selected_widget.getGrid();
            } else {
                return null;
            }
        }

        pub fn getFocus(self: *Stack(Widget)) *Focus {
            return self.focus;
        }

        pub fn getSelected(self: Stack(Widget)) ?*Widget {
            if (self.focus.child_id) |child_id| {
                if (self.children.getIndex(child_id)) |current_index| {
                    return &self.children.values()[current_index];
                }
            }
            return null;
        }
    };
}
