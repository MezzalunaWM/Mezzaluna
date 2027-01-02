/// The root of Mezzaluna is the root of the scene trees
const Root = @This();

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const utils = @import("utils.zig");

const Output = @import("Output.zig");
const View = @import("View.zig");
const LayerSurface = @import("LayerSurface.zig");

const server = &@import("main.zig").server;
const log = std.log.scoped(.Root);

pending_views: u32,
pending_state_dirty: bool,

scene: *wlr.Scene,
scene_output_layout: *wlr.SceneOutputLayout,

hidden_tree: *wlr.SceneTree,
output_layout: *wlr.OutputLayout,

pub fn init(self: *Root) void {
    log.info("Creating root of mezzaluna\n", .{});

    errdefer utils.oomPanic();

    const output_layout = try wlr.OutputLayout.create(server.wl_server);
    errdefer output_layout.destroy();

    const scene = try wlr.Scene.create();
    errdefer scene.tree.node.destroy();

    self.* = .{
        .scene = scene,
        .scene_output_layout = try scene.attachOutputLayout(output_layout),
        .hidden_tree = try scene.tree.createSceneTree(),
        .output_layout = output_layout,
        .pending_views = 0,
        .pending_state_dirty = false,
    };

    if (server.linux_dmabuf) |dmabuf| self.scene.setLinuxDmabufV1(dmabuf);
}

pub fn deinit(self: *Root) void {
    var output_it = self.output_layout.outputs.safeIterator(.forward);
    while(output_it.next()) |o| {
        std.debug.assert(o.output.data != null);
        const output: *Output = @ptrCast(@alignCast(o.output.data.?));

        output.deinit();
    }

    self.output_layout.destroy();
    self.hidden_tree.node.destroy();
    self.scene.tree.node.destroy();
}

pub fn configureOutputs(self: *const Root) void {
    // update the config with all monitors and send it to the output_manager
    const config = wlr.OutputConfigurationV1.create() catch utils.oomPanic();

    // TODO: do we ommit disabled monitors here?
    var iter = self.scene.outputs.iterator(.forward);
    while (iter.next()) |scene_output| {
        const config_head = wlr.OutputConfigurationV1.Head.create(config, scene_output.output) catch utils.oomPanic();

        if (self.output_layout.get(scene_output.output)) |o| {
            _ = self.output_layout.add(scene_output.output, o.x, o.y) catch utils.oomPanic();

            config_head.state.x = o.x;
            config_head.state.y = o.y;
        }
    }

    server.output_manager.setConfiguration(config);
}

// adapted from dwl
pub fn toplevelFromSurface(surface: *wlr.Surface) ?union(enum) { layersurface: *LayerSurface, view: *View } {
    const root_surface = wlr.Surface.getRootSurface(surface);

    var xdg_surface = wlr.XdgSurface.tryFromWlrSurface(root_surface);
    if (wlr.LayerSurfaceV1.tryFromWlrSurface(root_surface)) |ls| {
        return .{ .layersurface = @alignCast(@ptrCast(ls.data)) };
    }

    if (xdg_surface) |xs| {
        switch (xs.role) {
            .toplevel => {
                const view: *View = @ptrCast(@alignCast(xs.data));
                return .{ .view = view };
            },
            .popup => {
                if (xs.popups.first() == null or xs.popups.first().?.parent == null) {
                    return null;
                }

                const tmp_xdg_surface = wlr.XdgSurface.tryFromWlrSurface(
                    xs.popups.first().?.parent.?
                ) orelse return toplevelFromSurface(xs.popups.first().?.parent.?);

                xdg_surface = tmp_xdg_surface;
            },
            .none => return null,
        }
    }

    return null;
}

// Search output_layout's outputs, and each outputs views
pub fn viewById(self: *Root, id: u64) ?*View {
    _ = self;

    var it = server.views.iterator(.forward);
    while (it.next()) |view| if (view.id == id) return view;

    return null;
}

pub fn outputById(self: *Root, id: u64) ?*Output {
    var output_it = self.output_layout.outputs.iterator(.forward);
    while(output_it.next()) |o| {
        std.debug.assert(o.output.data != null);
        const output: *Output = @ptrCast(@alignCast(o.output.data));

        if(output.id == id) return output;
    }

    return null;
}

pub fn outputFromLayerTree(self: *Root, tree: *wlr.SceneTree) ?*Output {
    var it = self.output_layout.outputs.iterator(.forward);
    while (it.next()) |o| {
        const output: *Output = @ptrCast(@alignCast(o.output.data));
        inline for (@typeInfo(@TypeOf(output.layers)).@"struct".fields) |field| {
            if (tree == @field(output.layers, field.name)) return output;
        }
    }
    return null;
}

pub fn applyPending(self: *Root) void {
    // Check if state is already sending and come back to new pending later
    if (self.pending_views > 0) {
        self.pending_state_dirty = true;
        return;
    }

    self.pending_views = 0;

    var it = server.views.safeIterator(.forward);
    while (it.next()) |view| {
        view.applyPending();
    }

    // Apply sending if no configures were sent
    if (self.pending_views == 0) {
        self.applySending();
    }
}

// If a view is moved from one scene tree to a "later" scene tree
// it will applyPending twice. The second call should do nothing
pub fn applySending(self: *Root) void {
    var it = server.views.safeIterator(.forward);
    while (it.next()) |view| {
        view.applySending();
    }

    // Take care of state that was made pending while handling other sending state
    if (self.pending_state_dirty) {
        self.pending_state_dirty = false;
        self.applyPending();
    }
}
