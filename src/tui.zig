//! A terminal user interface library for Linux and Zig, with no
//! dependencies beyond the standard library.
//!
//! `Session` owns raw terminal modes and turns stdin into events; `Canvas`
//! composes a frame in cells, and the widgets draw into clipped views of
//! it. Inline interfaces keep finished output in normal scrollback, while
//! `Session.Options.alternate_screen` gives full-screen programs their own
//! surface. `Editor` builds multiline input on those same pieces.
//! `Markdown` draws complete documents or streamed lines, including
//! fenced SVG and Mermaid flowchart diagrams and bar charts. `Svg`,
//! `Mermaid` and `BarChart` also render on their own. stdin and the supplied writer (stdout) must be
//! the same terminal.
//!
//! ```zig
//! const tui = @import("tui");
//! var session = try tui.Session.init(allocator, writer, .{ .alternate_screen = true, .mouse = true });
//! defer session.deinit();
//! var canvas = tui.Canvas.init(allocator);
//! defer canvas.deinit();
//! var list = tui.List{ .items = &.{ "one", "two" } };
//! while (true) {
//!     const view = try canvas.begin(tui.size());
//!     var areas: [2]tui.Rect = undefined;
//!     const rows = tui.split(.{ .cols = view.cols, .rows = view.rows }, .vertical, &.{ .{ .flex = 1 }, .{ .fixed = 1 } }, 0, &areas);
//!     const body = try (tui.Panel{ .title = "Files" }).draw(rows[0].view(view));
//!     try list.draw(body);
//!     try tui.statusBar(rows[1].view(view), "q quits", "", .{ .dim = true });
//!     try session.present(&canvas, .{ .row = 0, .col = 0 });
//!     switch (try session.next(-1)) {
//!         .key => |key| if (key.code == .character and key.char == 'q') break else _ = list.handleKey(key),
//!         .mouse => |mouse| _ = list.handleMouse(body, mouse),
//!         .resize => try session.clear(),
//!         .eof => break,
//!         else => {},
//!     }
//! }
//! ```

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Button = @import("tui/actions.zig").Button;
pub const Dropdown = @import("tui/actions.zig").Dropdown;
pub const ContextMenu = @import("tui/actions.zig").ContextMenu;
pub const ActionResult = @import("tui/actions.zig").Result;
pub const cad = @import("tui/cad.zig");
pub const canvas = @import("tui/canvas.zig");
pub const Canvas = canvas.Canvas;
pub const View = canvas.View;
pub const Style = canvas.Style;
pub const Color = canvas.Color;
pub const Palette = canvas.Palette;
pub const setPalette = canvas.setPalette;
pub const Shade = canvas.Shade;
pub const colors = @import("tui/colors.zig");
pub const Dialog = @import("tui/dialog.zig").Dialog;
pub const events = @import("tui/events.zig");
pub const Event = events.Event;
pub const Key = events.Key;
pub const Code = events.Code;
pub const Mouse = events.Mouse;
pub const Decoder = events.Decoder;
pub const Toggle = @import("tui/forms.zig").Toggle;
pub const RadioGroup = @import("tui/forms.zig").RadioGroup;
pub const Segmented = @import("tui/forms.zig").Segmented;
pub const frames = @import("tui/frames.zig");
/// Wrap stdout's writer in this so each flush reaches the screen at once.
pub const Frames = frames.Frames;
pub const highlight = @import("tui/highlight.zig");
pub const languages = @import("tui/languages.zig");
pub const layout = @import("tui/layout.zig");
pub const Layer = layout.Layer;
pub const Layers = layout.Layers;
pub const markdown = @import("tui/markdown.zig");
pub const Markdown = markdown.Markdown;
pub const mermaid = @import("tui/mermaid.zig");
pub const Mermaid = mermaid.Chart;
pub const MultiSelect = @import("tui/multi_select.zig").MultiSelect;
pub const Breadcrumbs = @import("tui/navigation.zig").Breadcrumbs;
pub const Accordion = @import("tui/navigation.zig").Accordion;
const pet_effect = @import("tui/pet.zig");
pub const picture = @import("tui/picture.zig");
pub const Picture = picture.Picture;
pub const Pictures = picture.Pictures;
pub const plot = @import("tui/plot.zig");
pub const BarChart = plot.BarChart;
pub const Tooltip = @import("tui/popups.zig").Tooltip;
pub const ToastStack = @import("tui/popups.zig").ToastStack;
pub const responsive = @import("tui/responsive.zig");
pub const SearchPicker = @import("tui/search_picker.zig").SearchPicker;
pub const session = @import("tui/session.zig");
pub const Session = session.Session;
const snow_effect = @import("tui/snow.zig");
pub const SplitPane = @import("tui/split_pane.zig").SplitPane;
pub const svg = @import("tui/svg.zig");
pub const Svg = svg.Svg;
pub const table = @import("tui/table.zig");
pub const Grid = table.Grid;
pub const terminal = @import("tui/terminal.zig");
pub const Size = terminal.Size;
pub const Position = terminal.Position;
pub const Region = terminal.Region;
pub const size = terminal.size;
/// One sanitized line within a cell limit, with an ellipsis when clipped.
pub const preview = terminal.preview;
pub const textWidth = terminal.textWidth;
pub const TextInput = @import("tui/text_input.zig").TextInput;
pub const TreeView = @import("tui/tree_view.zig").TreeView;
pub const widgets = @import("tui/widgets.zig");
pub const Rect = widgets.Rect;
pub const Edge = widgets.Edge;
pub const Dock = widgets.Dock;
pub const Anchor = widgets.Anchor;
pub const Direction = widgets.Direction;
pub const Constraint = widgets.Constraint;
pub const split = widgets.split;
pub const grid = widgets.grid;
pub const fitColumns = widgets.fitColumns;
pub const overlay = widgets.overlay;
pub const Alignment = widgets.Alignment;
pub const Wrap = widgets.Wrap;
pub const TextOptions = widgets.TextOptions;
pub const drawText = widgets.drawText;
pub const drawPreview = widgets.drawPreview;
pub const Span = widgets.Span;
pub const drawSpans = widgets.drawSpans;
pub const drawSpansAt = widgets.drawSpansAt;
pub const measureSpans = widgets.measureSpans;
pub const Border = widgets.Border;
pub const Panel = widgets.Panel;
pub const Scroll = widgets.Scroll;
pub const drawScrollbar = widgets.drawScrollbar;
pub const List = widgets.List;
pub const Viewport = widgets.Viewport;
pub const navigate = widgets.navigate;
pub const Table = widgets.Table;
pub const Tabs = widgets.Tabs;
pub const Focus = widgets.Focus;
pub const progress = widgets.progress;
pub const statusBar = widgets.statusBar;
pub const checkbox = widgets.checkbox;
pub const mouseIn = widgets.mouseIn;

const modal_poll_ms = 50;
/// Stop holding live output for a button press with no release, motion
/// or focus-loss report, matching `lendMouse`'s native selection window.
const press_hold_ms: i64 = 5000;
/// Write trusted text in one style. Sanitize untrusted text first, or draw
/// it into a Canvas, which never parses ANSI.
pub fn styled(w: *Writer, style: Style, text: []const u8) !void {
    try style.start(w);
    try w.writeAll(text);
    try style.end(w);
}

/// A command completion, including nested subcommands separated by a single
/// space (e.g. `/autoresearch pause`). Top-level matches appear while typing a
/// single token; once a command matches exactly or a space follows it, its
/// direct nested subcommands appear. Typing an exact command without pressing
/// arrows or Tab keeps Enter submitting the parent command.
pub const Choice = struct {
    text: []const u8,
    description: []const u8,
};

/// Plain text before the first line. Continuation lines indent by its width
/// in cells; set `width` only when the terminal would measure it differently.
pub const Prompt = struct {
    text: []const u8,
    style: Style = .{},
    width: usize = 0,
};

/// Opt-in decorations for the editor's live draft: a frame around it, a
/// placeholder while it's empty, and a footer under any completion menu.
/// The strings are borrowed, so they must outlive the editing.
///
/// Almost none of this reaches scrollback. Submitted or cancelled input
/// collapses to the plain prompt at full height, with only a rail in the
/// frame's colour down its left edge to say whose words they were, and
/// a screen that can't
/// spare eight cells to type in, a draft row, the frame and footer, and a
/// menu row when choices match gets that same plain prompt live. A footer
/// row appears only when either side has text, and the right side keeps
/// its room on narrow terminals.
pub const Chrome = struct {
    placeholder: []const u8 = "",
    /// Where the session is, set into the right of the frame's top edge.
    /// Short of room the branch goes first, then the start of the path.
    project: []const u8 = "",
    branch: []const u8 = "",
    footer_left: []const u8 = "",
    /// Cells before the left side when the footer is idle and wide
    /// enough, such as the placeholder cells of a terminal graphics
    /// image. A notice and Bash mode replace it, and a
    /// narrow footer drops it before any text.
    footer_icon: ?Icon = null,
    /// A short fact about the left side, drawn after it as
    /// ` · detail` and kept whole while the left side clips. Empty
    /// keeps the footer exactly as it was before this slot existed.
    footer_detail: []const u8 = "",
    /// Cells for the detail, between the separator and its words,
    /// under the same rules as `footer_icon`: a notice and Bash mode
    /// replace them, and a narrow footer drops both icons before the
    /// text goes unreadable.
    footer_detail_icon: ?Icon = null,
    /// Kept whole after the detail; the right side yields to it.
    footer_note: []const u8 = "",
    /// Shorter alternatives for `footer_note` on narrower panes (for
    /// example without `"Total "`, then rate only), tried in order before
    /// dropping the note entirely.
    footer_note_compact: []const u8 = "",
    footer_note_minimal: []const u8 = "",
    footer_right: []const u8 = "",
    border: Border = .rounded,
    border_style: Style = .{ .dim = true },
    footer_style: Style = .{ .dim = true },
    // Italic alone: dim on top of a theme's own muted text isn't legible.
    placeholder_style: Style = .{ .italic = true },
    /// Set when a draft starting with `!` runs as a shell command: the
    /// frame takes this style and the footer says so.
    shell_style: ?Style = null,
    /// Set to let `->` at the start of a draft turn on queue mode. The
    /// frame, its title, the prompt and the waiting tasks take this style.
    queue_style: ?Style = null,
};

/// The rail a submitted prompt keeps, beside every row that has a
/// gutter for it. One cell in the frame's colour finds a turn in
/// scrollback as well as a background did, without painting the full
/// width behind a short sentence or guessing what colour the terminal
/// behind it is.
pub const prompt_rail = "▎";

/// A footer icon and what the terminal needs before it can show one.
/// `setup` is trusted escape bytes — a graphics image transmission,
/// say — which the editor sends before a new `generation` first draws
/// and again after a screen clear, since clearing deletes the images
/// a transmission created. Steady frames don't resend it, so an icon
/// costs a frame nothing beyond its cells. Everything is borrowed.
pub const Icon = struct {
    spans: []const Span,
    setup: []const u8 = "",
    generation: u64 = 0,
};

/// A footer the editor keeps moving. `update` gets the editor's clock
/// in milliseconds and the chrome it may rewrite — the detail and its
/// icon, say — just before every live draw sends icon setups, so a new
/// generation reaches the terminal ahead of the cells that show it.
/// The idle prompt wakes every `interval_ms` for as long as the detail
/// or its icon is there to see; zero or less leaves the updates to draws
/// something else asked for, and no animation at all costs no wakeups.
/// A modal, an idle panel, a notice, Bash mode and a terminal that has
/// reported losing focus all pause it, since none of them shows the
/// footer. The owner quantizes the clock, so a draw the owner didn't
/// expect may call `update` again without producing a new frame.
pub const FooterAnimation = struct {
    ctx: *anyopaque,
    interval_ms: i32 = 160,
    update: *const fn (*anyopaque, *Chrome, i64) anyerror!void,
};

/// Active work sits in the frame. Compact fallbacks keep the spinner.
pub const Status = struct {
    pub const tick_ms = 20;
    spinner_bytes: usize = 0,
    /// Elapsed border frames, independent of the compact spinner.
    tick: usize = 0,
    text: []const u8,
    metrics: []const u8 = "",
    /// A two-cell picture before the title, already held by the terminal.
    mark: ?*const Picture = null,
};

test {
    std.testing.refAllDecls(@This());
}

/// A panel that temporarily replaces the composer inside the same live
/// region. The editor routes input to it wherever input arrives — the
/// blocking prompt or `pollInput` during output — so opening one never
/// pauses the work behind it and nothing reaches scrollback. `submit`
/// claims a submitted draft (a command, say) by returning true; the
/// draft clears and no prompt ends. While `active`, `render` draws in
/// place of the draft and `event` receives every key and paste. With mouse
/// reporting enabled, left and wheel presses inside an anchored panel are
/// delivered in panel-local coordinates.
pub const Modal = struct {
    ctx: *anyopaque,
    submit: *const fn (*anyopaque, []const u8) anyerror!bool,
    /// Optional handler for drafts submitted with `->` while work is running,
    /// so non-interrupting side commands (like `/usage`) can open immediately
    /// without blocking queued prompts or stopping the active turn.
    queue_submit: ?*const fn (*anyopaque, []const u8) anyerror!bool = null,
    active: *const fn (*anyopaque) bool,
    placement: *const fn (*anyopaque) Placement = defaultPlacement,
    /// Background work needs timeout events; an idle modal costs none.
    polling: *const fn (*anyopaque) bool,
    event: *const fn (*anyopaque, Event) anyerror!void,
    render: *const fn (*anyopaque, *Canvas, Size) anyerror!Position,

    /// Overlays share the screen with the transcript. Bottom prompts take
    /// the composer's place, so they stay below live output.
    pub const Placement = enum {
        top,
        center,
        bottom,

        pub fn origin(self: Placement, available: usize, rows: usize) usize {
            const spare = available -| rows;
            return switch (self) {
                .top => 0,
                .center => spare / 2,
                .bottom => spare,
            };
        }
    };

    fn defaultPlacement(_: *anyopaque) Placement {
        return .top;
    }
};

/// A live header above the composer, for a session that hasn't said
/// anything yet. It stays in the region rather than scrollback, which
/// is what lets it animate on a timer and lets a modal or a tall draft
/// take its rows without leaving fragments behind. Submitting calls
/// `commit` first, so whatever becomes permanent lands above the
/// prompt in the order somebody saw it.
pub const Splash = struct {
    ctx: *anyopaque,
    active: *const fn (*anyopaque) bool,
    rows: *const fn (*anyopaque, usize) usize,
    /// The clock is the editor's, so frames agree with its timeout.
    draw: *const fn (*anyopaque, View, i64) anyerror!void,
    commit: *const fn (*anyopaque) anyerror!void,
    /// Zero keeps the idle prompt from costing any wakeups.
    interval_ms: i32 = 0,
};

/// Where Ctrl-V gets a picture. The draft is text, so an image goes in as
/// a marker its owner recognizes later. Both strings are borrowed: the
/// marker until the next paste, the problem for as long as it's shown.
/// A setting the composer cycles without leaving the draft: Shift-Tab
/// when no completion menu is up, Alt-T and Alt-Shift-T either way.
/// The hook owns what the levels are and says where it landed, in the
/// footer until the next key.
pub const Cycle = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, back: bool) ?[]const u8,
};

pub const ImageSource = struct {
    ctx: *anyopaque,
    paste: *const fn (*anyopaque) Result,

    pub const Result = union(enum) { marker: []const u8, problem: []const u8 };
};

/// Swaps the secrets in text on its way into the draft for markers. Null
/// means there were none; otherwise the caller owns the result.
pub const SecretFilter = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, Allocator, []const u8) anyerror!?[]u8,
};

/// A secret marker is `[Secret LABEL, hidden; scripts can use $SECRET_7F3A2C]`:
/// plain words, since the model reads it too.
pub const secret_open = "[Secret ";
pub const secret_middle = ", hidden; scripts can use $";
const secret_icon = "🔒 ";
const secret_icon_width = 3;

/// Length of the secret marker `text` starts with, or zero.
pub fn secretMarker(text: []const u8) usize {
    if (!std.mem.startsWith(u8, text, secret_open)) return 0;
    const label = secretLabel(text);
    if (label.len == 0) return 0;
    var i = secret_open.len + label.len;
    if (!std.mem.startsWith(u8, text[i..], secret_middle ++ "SECRET_")) return 0;
    i += secret_middle.len + "SECRET_".len;
    if (text.len < i + 7 or text[i + 6] != ']') return 0;
    for (text[i..][0..6]) |c| if (!std.ascii.isDigit(c) and (c < 'A' or c > 'F')) return 0;
    return i + 7;
}

fn secretLabel(text: []const u8) []const u8 {
    const rest = text[secret_open.len..];
    var n: usize = 0;
    while (n < rest.len and n < 40 and (std.ascii.isAlphanumeric(rest[n]) or rest[n] == ' ')) n += 1;
    return rest[0..n];
}

/// Length of the image or secret marker `text` starts with, or zero.
fn markerLen(text: []const u8) usize {
    return if (text.len == 0 or text[0] != '[') 0 else @max(imageMarker(text), secretMarker(text));
}

/// Cells a marker takes on screen.
fn markerWidth(text: []const u8) usize {
    return if (secretMarker(text) > 0) secret_icon_width + secretLabel(text).len else 2;
}

/// What an image marker looks like on screen: Font Awesome's image icon,
/// from the Nerd Fonts range. It takes two cells, and the blank second one
/// lets terminals draw the icon at full size.
pub const image_icon = "\u{f03e} ";
const image_open = "[Image ";

/// Length of the image marker `text` starts with, or zero. Only the exact
/// form a paste makes counts, so ordinary brackets stay text.
fn imageMarker(text: []const u8) usize {
    if (!std.mem.startsWith(u8, text, image_open)) return 0;
    const id = image_open.len + 16;
    if (text.len <= id) return 0;
    for (text[image_open.len..id]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return 0;
    for ([_][]const u8{ ".png]", ".jpeg]", ".webp]", ".gif]" }) |end|
        if (std.mem.startsWith(u8, text[id..], end)) return id + end.len;
    return 0;
}

/// `text` with every image and secret marker shown as its icon. The caller owns it.
pub fn withImageIcons(gpa: Allocator, text: []const u8) ![]u8 {
    var shown: std.ArrayList(u8) = .empty;
    errdefer shown.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const marker = markerLen(text[i..]);
        if (marker > 0) {
            if (secretMarker(text[i..]) > 0) {
                try shown.appendSlice(gpa, secret_icon);
                try shown.appendSlice(gpa, secretLabel(text[i..]));
            } else try shown.appendSlice(gpa, image_icon);
            i += marker;
        } else {
            try shown.append(gpa, text[i]);
            i += 1;
        }
    }
    return shown.toOwnedSlice(gpa);
}

/// Whoever keeps the permanent rows, so a resize can lay them out again.
/// `compose` returns newline-terminated rows that leave room for the
/// composer, valid until its next call.
pub const Transcript = struct {
    ctx: *anyopaque,
    compose: *const fn (*anyopaque, Size) anyerror!Page,
    prompt: *const fn (*anyopaque, []const u8) anyerror!void,
    blank: *const fn (*anyopaque) anyerror!void,
    forget: *const fn (*anyopaque) void,
    /// The mouse over permanent rows, when `Editor.mouse` turned it on.
    /// The owner can answer with `Region.patch` for a hover, or with
    /// `Region.rewind` to write rows again at another height.
    pointer: ?*const fn (*anyopaque, Size, Pointer) anyerror!void = null,

    /// Journal-backed clients can scroll without losing mouse coordinates.
    scroll: ?*const fn (*anyopaque, Size, usize, Transcript.Scroll) anyerror!void = null,
    /// Include the original page even if the drag has scrolled past it.
    snapshot: ?*const fn (*anyopaque, Size, usize, ?Transcript.Scroll, ?usize) anyerror!Snapshot = null,
    pub const Snapshot = struct { page: Page, start: usize, current: usize };
    pub const Scroll = union(enum) { up: usize, down: usize, live };

    pub const Pointer = struct {
        /// Permanent rows from the pointer's to the newest, inclusive, so
        /// 1 is the newest. Null when it's over anything else.
        above: ?usize,
        /// How many permanent rows are on screen; higher ones are out of
        /// reach.
        visible: usize,
        /// A left click that began and ended on this row.
        click: bool = false,
        /// Exact left click, not a horizontal drag across the same row.
        click_col: ?usize = null,
        hover_col: ?usize = null,
    };

    /// `full` when older rows were left out for lack of room.
    pub const Page = struct { bytes: []const u8, rows: usize, full: bool };
};

pub const Editor = struct {
    gpa: Allocator,
    w: *Writer,
    prompt: Prompt,
    term: Session,
    frame: Canvas,
    /// Rows the composer itself last took, without the snow over it.
    body_rows: usize = 0,
    /// Null keeps the plain prompt. Set it before `readLine`.
    chrome: ?Chrome = null,
    snow: ?snow_effect.Scene = null,
    pet: ?pet_effect.Pet = null,
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    screen_dirty: bool = false,
    choices: []const Choice = &.{},
    palette: CommandPalette = .{},
    path_io: ?std.Io = null,
    paths: @import("tui/paths.zig").Menu = .{},
    choice: usize = 0,
    menu_navigated: bool = false,
    menu_dismissed: bool = false,
    /// First wrapped row in the viewport. It only moves when it must, so
    /// editing the middle of a long prompt doesn't make the screen jump.
    view_start: usize = 0,
    rows: std.ArrayList(Row) = .empty,
    /// Width and gutter from the last live `layout`, so Up/Down can
    /// re-wrap after edits even without a redraw between keys.
    layout_cols: usize = 0,
    layout_indent: usize = 0,
    history: std.ArrayList([]const u8) = .empty,
    // Short prompts live for the session. Keep them together instead of
    // pinning a general allocator bucket of transient data each turn.
    short_history: std.heap.MemoryPool([256]u8) = .empty,
    /// Index into history; its length means the draft being typed.
    at: usize = 0,
    draft: std.ArrayList(u8) = .empty,
    draft_cursor: usize = 0,
    /// Milliseconds, not whole seconds: taps crossing a second boundary
    /// must not look a second apart.
    ctrl_c_at: ?i64 = null,
    /// The line `readLine` last returned. It can't borrow `text`: the
    /// caller runs a whole turn on it while typeahead drafts the next one.
    submitted: std.ArrayList(u8) = .empty,
    /// A submit, cancel, exit or EOF that typeahead already reached. The
    /// bytes after it stay undecoded, for the prompt after that one.
    queued: ?Action = null,
    /// Typeahead held back while a modal that arrived behind a queued
    /// action has the keyboard, in the order it was typed. `fenced` says
    /// the current modal already took its snapshot, so input the user
    /// types at the modal itself is never swept into it.
    deferred: std.ArrayList(u8) = .empty,
    deferred_at: usize = 0,
    fenced: bool = false,
    /// During output a caller can accept submissions immediately. Each
    /// accepted line borrows its storage from history, not the live draft.
    accept: ?*const fn ([]const u8) bool = null,
    /// Set while work runs that Esc can cancel.
    interrupt: ?*const fn () void = null,
    modal: ?Modal = null,
    frame_placement: Modal.Placement = .bottom,
    // While set, the region owns the transcript as well as the panel.
    panel_origin: ?usize = null,
    cycle: ?Cycle = null,
    splash: ?Splash = null,
    footer_animation: ?FooterAnimation = null,
    /// An app-owned live panel that also needs to present at the idle prompt.
    idle_panel: ?IdlePanel = null,

    images: ?ImageSource = null,
    secrets: ?SecretFilter = null,
    /// Why the last image paste failed, in the footer until the next key.
    notice: ?[]const u8 = null,
    notice_bad: bool = true,
    transcript: ?Transcript = null,
    selection: ?@import("tui/selection.zig") = null,
    /// The journal is showing older rows instead of the live tail.
    browsing: bool = false,
    transcript_pending: bool = false,
    pressed: ?usize = null,
    pressed_col: ?usize = null,
    pressed_at: i64 = 0,
    moved_col: bool = false,
    pending: std.ArrayList([]const u8) = .empty,
    /// Prompts for after the current turn, one turn each, oldest first.
    /// These own their storage: they can outlive edits to history.
    later: std.ArrayList([]const u8) = .empty,
    /// The draft is a task for after the current turn. Typing `->` at its
    /// start sets this and leaves the text; Backspace there clears it and
    /// puts back the `-`.
    queue_mode: bool = false,
    /// Set around `composeDraft` while work runs; never kept past it, so
    /// the idle prompt can't inherit a finished turn's spinner.
    status: ?Status = null,
    status_shown: bool = false,
    pulse_shown: bool = false,
    /// How much of a task list is finished, set into the frame's bottom
    /// edge as a line running from 0% to 100%. Unlike `status` it stays
    /// until its owner clears it, so an unfinished list still shows at
    /// the idle prompt; a finished one is the owner's to retire. It
    /// costs no row, and a borderless, plain or submitted prompt has no
    /// edge to carry it, so nothing of it reaches scrollback.
    progress: ?Progress = null,
    /// How full something long-lived is — a model's context — drawn
    /// into that same bottom edge in the frame's own colour, with no
    /// label, because the edge filling up says it plainly enough. Task
    /// progress draws over it in cyan and the end of this fill stays as
    /// a tick in the frame's colour, so neither reading hides the other.
    /// Null until both numbers are known, and nothing reaches scrollback.
    context: ?Fill = null,
    /// The generation of each footer icon whose setup reached the
    /// terminal; null before the first one and after every screen
    /// clear. The icons change on their own schedules, so neither
    /// one's generation says anything about the other.
    icon_sent: ?u64 = null,
    detail_icon_sent: ?u64 = null,
    /// Terminal size the live region was last drawn for; zero where it
    /// isn't known. A draft composed into someone else's layout knows
    /// the width but not the screen height, which the anchor carries.
    /// Reflowed rows aren't reachable by counting, whatever drew them.
    drawn_cols: usize = 0,
    drawn_rows: usize = 0,
    /// Where `pollInput` looks for typeahead. The session owns stdin in
    /// normal use; tests point this at a pipe.
    input_fd: posix.fd_t = 0,
    /// While waiting for a prompt, `readLine` returns an empty line once
    /// this is readable, with the draft kept for the next call.
    wake: posix.fd_t = -1,

    /// Finished work out of a known total. The editor derives the
    /// percentage and the filled length from the same count, so the
    /// words and the line can't tell different stories.
    pub const Progress = struct {
        done: usize,
        total: usize,
    };

    /// A used share of a known total, in whatever unit its owner counts.
    pub const Fill = struct {
        used: u64,
        total: u64,
    };

    const Row = struct { start: usize, end: usize, indent: usize };

    /// Captures the terminal settings that `deinit` and `restore` put back.
    /// Nothing changes on screen until `readLine` or `beginOutput`.
    pub fn init(gpa: Allocator, w: *Writer, prompt: Prompt) !Editor {
        return .{
            .gpa = gpa,
            .w = w,
            .prompt = prompt,
            .term = try Session.capture(gpa, w, .{}),
            .frame = Canvas.init(gpa),
        };
    }

    pub fn deinit(e: *Editor) void {
        e.term.stop();
        e.term.restore();
        e.freeAllocations();
    }

    fn freeAllocations(e: *Editor) void {
        e.discardSelection();
        e.deinitHistory();
        e.paths.clear(e.gpa);
        e.palette.query.deinit(e.gpa);
        e.palette.matches.deinit(e.gpa);
        e.pending.deinit(e.gpa);
        for (e.later.items) |line| e.gpa.free(line);
        e.later.deinit(e.gpa);
        e.draft.deinit(e.gpa);
        e.rows.deinit(e.gpa);
        e.text.deinit(e.gpa);
        e.submitted.deinit(e.gpa);
        e.deferred.deinit(e.gpa);
        e.frame.deinit();
        e.term.decoder.deinit(e.gpa);
        e.term.region.deinit();
    }

    /// Puts the captured settings back immediately. A signal handler can
    /// call this before exiting; it doesn't allocate or touch the writer.
    pub fn restore(e: *const Editor) void {
        e.term.restore();
    }

    /// Switches to the mode used while the caller produces output. Echo
    /// stays off, so keys typed ahead wait for the next prompt, but Ctrl-C
    /// raises a signal again.
    /// Report the pointer to `transcript`. Without a journal-backed scroll
    /// callback, the terminal still handles the wheel itself.
    pub fn mouse(e: *Editor, on: bool) void {
        if (!on) {
            e.term.pauseMouse();
            e.clearPressed();
        }
        e.term.options.mouse = on;
        e.term.options.hover = on;
    }

    pub fn christmas(e: *Editor, on: bool) void {
        e.snow = if (on) .{} else null;
    }

    pub fn showPet(e: *Editor, on: bool) void {
        e.pet = if (on) .{} else null;
    }

    fn scrollTranscript(e: *Editor, direction: Transcript.Scroll) !void {
        const t = e.transcript orelse return;
        const scroll = t.scroll orelse return;
        const anchor = e.term.region.anchor orelse return;
        const screen = terminal.size();
        if (e.screen_dirty or e.anchorStale(screen) or (e.drawn_cols != 0 and e.drawn_cols != screen.cols)) return;
        try scroll(t.ctx, screen, anchor.screen - anchor.span, direction);
    }

    pub fn holdingView(e: *const Editor) bool {
        return !e.modalActive() and (e.browsing or e.pressed != null or e.selection != null or e.term.mouse_lent);
    }

    fn clearPressed(e: *Editor) void {
        if (e.selection != null) return;
        e.pressed = null;
        e.pressed_col = null;
    }

    fn expirePressed(e: *Editor) void {
        if (e.pressed == null or e.selection != null) return;
        if (session.milliseconds() - e.pressed_at < press_hold_ms) return;
        e.pressed = null;
        e.pressed_col = null;
    }

    fn discardSelection(e: *Editor) void {
        if (e.selection) |*s| s.deinit();
        e.selection = null;
        e.pressed = null;
        e.pressed_col = null;
    }

    pub fn clearSelection(e: *Editor) !void {
        if (e.selection) |*s| {
            defer e.discardSelection();
            if (!e.screen_dirty and !e.anchorStale(terminal.size())) try s.paint(e.w, null);
        }
    }

    fn drag(e: *Editor, m: Mouse) !bool {
        const row = e.pressed orelse return false;
        const col = e.pressed_col orelse return false;
        const wheel = m.button == .wheel_up or m.button == .wheel_down;
        if (wheel and m.action != .press) return true;
        if (!wheel and (m.action == .press or (m.action == .motion and m.button != .left))) return false;
        const screen = terminal.size();
        if (e.screen_dirty or e.anchorStale(screen) or (e.drawn_cols != 0 and e.drawn_cols != screen.cols)) return false;
        if (wheel or e.selection == null) {
            if (!wheel and row == m.row and col == m.col) return false;
            const t = e.transcript orelse return false;
            const snapshot = t.snapshot orelse return false;
            const a = e.term.region.anchor orelse return false;
            const top = a.screen - a.span;
            const start = if (e.selection) |*old| blk: {
                try old.paint(e.w, null);
                break :blk old.start_offset;
            } else null;
            if (start == null) try e.point(null, false, null);
            const view = try snapshot(t.ctx, screen, top, if (wheel) try e.wheelBurst(m) else null, start);
            const live = if (e.term.region.height == 0) "" else e.term.region.previous.written();
            const older = view.current -| view.start;
            const newer = view.start -| view.current;
            const extra = older + newer;
            const origin: Position = .{ .row = row + (if (row < top) older else extra), .col = col };
            var next = try @import("tui/selection.zig").init(e.gpa, .{ .rows = screen.rows + extra, .cols = screen.cols }, origin, top + extra, top + extra -| view.page.rows, view.page.bytes, live);
            next.start_offset = view.start;
            next.first_visible = newer;
            next.visible_history = top;
            next.history_end = top + extra;
            if (e.selection) |*old| old.deinit();
            e.selection = next;
        }
        const s = &e.selection.?;
        try s.paint(e.w, .{ .row = @min(screen.rows - 1, m.row), .col = m.col });
        if (m.action == .release) {
            e.pressed = null;
            e.pressed_col = null;
            // An empty drag must not silently hold back incoming output.
            if (!try s.copy(e.w)) try e.clearSelection();
        }
        return true;
    }

    // Only consume complete wheel reports already in this read. A reversal
    // must clamp against the edge reached by the previous burst first.
    fn wheelBurst(e: *Editor, first: Mouse) !Transcript.Scroll {
        const button = first.button;
        var count: usize = 1;
        var peek: Decoder = .{};
        defer peek.deinit(e.gpa);
        burst: while (std.mem.startsWith(u8, e.term.bytes[e.term.head..e.term.tail], "\x1b[<")) {
            for (e.term.bytes[e.term.head..e.term.tail], e.term.head..) |byte, i| {
                if (try peek.feed(e.gpa, byte)) |event| {
                    if (event != .mouse or event.mouse.action != .press or event.mouse.button != button) break;
                    // A moving wheel can cross into an interactive panel.
                    if (event.mouse.col != first.col or event.mouse.row != first.row) break;
                    e.term.head = i + 1;
                    count += 1;
                    continue :burst;
                }
                if (peek.state == .ground) break;
            }
            break;
        }
        return if (button == .wheel_up) .{ .up = count } else .{ .down = count };
    }

    fn panelMouse(e: *Editor, event: ?Mouse) bool {
        const panel = e.idle_panel orelse return false;
        const mouseFn = panel.mouse orelse return false;
        return mouseFn(panel.ctx, event);
    }

    fn handleMouse(e: *Editor, m: Mouse) !void {
        if (e.term.mouse_lent) return; // reports queued before the handoff
        if (e.pressed != null and (m.button == .wheel_up or m.button == .wheel_down)) {
            if (!e.modalActive()) _ = try e.drag(m);
            return;
        }
        if (m.action == .press or e.modalActive()) try e.clearSelection();
        if (!e.modalActive() and try e.drag(m)) return;
        if (e.selection != null) {
            if (e.pressed != null and m.action == .motion and m.button == .none) try e.clearSelection(); // release lost
            return;
        }
        if (e.idle_panel != null and e.idle_panel.?.mouse != null and e.term.options.mouse and e.pressed == null) {
            const screen = terminal.size();
            if (e.modalActive() or e.browsing or e.screen_dirty or e.term.region.anchor == null or
                e.anchorStale(screen) or e.drawn_cols != screen.cols)
            {
                _ = e.panelMouse(null);
            } else if (e.panelMouse(m)) return;
        }
        // Use the displayed origin for overlays and the bottom edge for prompts.
        if (e.modalActive() and m.action == .press and e.term.options.mouse and
            (m.button == .left or m.button == .wheel_up or m.button == .wheel_down))
        {
            const screen = terminal.size();
            const origin = e.panel_origin orelse Modal.Placement.bottom.origin(screen.rows, e.frame.rows);
            if (e.term.region.anchor != null and !e.screen_dirty and !e.anchorStale(screen) and
                e.drawn_cols == screen.cols and m.col < e.frame.cols and
                m.row >= origin and m.row - origin < e.frame.rows)
            {
                e.pressed = null;
                var local = m;
                local.row -= origin;
                if (e.modal) |modal| if (modal.active(modal.ctx))
                    return modal.event(modal.ctx, .{ .mouse = local });
                e.palette.mouse(e, local);
                return;
            }
        }
        if (e.pet) |*pet| {
            const screen = terminal.size();
            if (e.modalActive() or e.screen_dirty or e.anchorStale(screen) or e.drawn_cols != screen.cols) pet.hide();
            if (pet.pointer(m, session.milliseconds())) {
                e.pressed = null;
                return;
            }
        }
        if (e.snow) |*snow| {
            const screen = terminal.size();
            if (e.modalActive() or e.screen_dirty or e.anchorStale(screen) or e.drawn_cols != screen.cols) snow.hide();
            if (snow.pointer(m, session.milliseconds())) {
                e.pressed = null;
                return;
            }
        }
        if (m.button == .wheel_up or m.button == .wheel_down) {
            if (e.transcript != null and e.transcript.?.scroll != null and !e.modalActive()) {
                e.pressed = null;
                e.pressed_col = null;
                if (m.action == .press) try e.scrollTranscript(try e.wheelBurst(m));
                return;
            }
        }
        const horizontal = if (e.pressed_col) |col| @max(col, m.col) - @min(col, m.col) > 1 else false;
        const lend = switch (m.action) {
            .press => m.button != .left,
            // Allow one cell of click jitter, but lend same-line drags too.
            .motion => m.button != .none and (e.pressed != m.row or horizontal),
            .release => false,
        };
        if (lend) {
            e.pressed = null;
            // Scrolling on loses one notch each time; a selection takes
            // longer to finish.
            e.term.lendMouse(switch (m.button) {
                .wheel_up, .wheel_down, .wheel_left, .wheel_right => 1000,
                else => 5000,
            });
            e.pressed_col = null;
            if (m.button != .left) try e.point(null, false, null);
            return; // Do not patch the row under a native selection.
        }
        switch (m.action) {
            .press => {
                e.pressed = m.row;
                e.pressed_col = m.col;
                e.pressed_at = session.milliseconds();
                e.moved_col = false;
            },
            .release => {
                const click = e.pressed == m.row;
                e.pressed = null;
                if (e.moved_col or m.col != e.pressed_col) e.pressed_col = null;
                if (click) try e.point(m.row, true, null);
            },
            .motion => {
                if (m.col != e.pressed_col) e.moved_col = true;
                if (m.button == .none) {
                    e.pressed = null; // release may have happened outside the window
                    try e.point(m.row, false, m.col);
                }
            },
        }
    }

    /// Screen rows mean something only while the anchor matches the screen.
    fn point(e: *Editor, row: ?usize, click: bool, hover_col: ?usize) !void {
        const t = e.transcript orelse return;
        const f = t.pointer orelse return;
        const anchor = e.term.region.anchor orelse return;
        const screen = terminal.size();
        if (e.screen_dirty or e.anchorStale(screen) or (e.drawn_cols != 0 and e.drawn_cols != screen.cols)) return;
        const visible = anchor.screen - anchor.span;
        const above = if (row) |r| if (r < visible and !e.modalActive()) visible - r else null else null;
        try f(t.ctx, screen, .{ .above = above, .visible = visible, .click = click, .click_col = if (click) e.pressed_col else null, .hover_col = hover_col });
    }

    pub fn beginOutput(e: *Editor) !void {
        try e.term.beginOutput();
    }

    /// A deliberate clear: a later resize doesn't bring the rows back.
    pub fn clearScreen(e: *Editor) !void {
        if (e.transcript) |t| t.forget(t.ctx);
        try e.clearScreenAt(terminal.size());
    }

    pub fn clearScreenAt(e: *Editor, screen: Size) !void {
        e.discardSelection();
        try e.term.clearAt(screen);
        e.icon_sent = null; // `2J` deletes the terminal's images
        e.detail_icon_sent = null;
        e.screen_dirty = false;
        e.drawn_cols = screen.cols;
        e.drawn_rows = screen.rows;
    }

    /// Start over at a new size, with the transcript laid out for it.
    pub fn resized(e: *Editor, screen: Size) !void {
        e.panel_origin = null;
        e.discardSelection();
        const t = e.transcript orelse return e.clearScreenAt(screen);
        const page = try t.compose(t.ctx, screen);
        const region_ = &e.term.region;
        const grew = if (region_.anchor) |a| screen.rows > a.screen else false;
        if (grew and !page.full) {
            // A taller terminal may have pulled older shell history back
            // on screen. `2J` lets terminals that save it do so.
            try e.clearScreenAt(screen);
        } else {
            // Clearing from the home cell makes some terminals save the
            // whole screen, one copy per step of a drag. Clear the first
            // row alone, then everything below it.
            try e.w.writeAll("\x1b[H\x1b[K\x1b[B\x1b[J\x1b[H");
            region_.reset();
            region_.anchorAt(screen.rows, screen.rows);
            e.screen_dirty = false;
            e.drawn_cols = screen.cols;
            e.drawn_rows = screen.rows;
        }
        // Erasing text isn't supposed to touch images, but the rows
        // are being laid out again anyway and a resent logo is small
        // beside the transcript, so don't trust every terminal here.
        e.icon_sent = null;
        e.detail_icon_sent = null;
        try e.w.writeAll(page.bytes);
        e.committed(page.rows);
    }

    /// The size to write permanent rows at, clearing first if the screen
    /// changed under the anchor or a resize is still pending. Reflow can
    /// move the insertion point even with nothing live, so a new width
    /// clears too; a presenter that already drew at that width recorded
    /// it, and this stays quiet.
    pub fn syncedScreen(e: *Editor) !Size {
        const current = terminal.size();
        if (e.screen_dirty or e.anchorStale(current) or
            (e.term.region.anchor != null and e.drawn_cols != 0 and e.drawn_cols != current.cols))
            try e.resized(current);
        return current;
    }

    /// Rows a transcript page has to leave for the frame below it. The
    /// frame can include sky, which is only there because rows are spare.
    pub fn reservedRows(e: *const Editor) usize {
        return @max(1, if (e.modalActive() or e.body_rows == 0) e.frame.rows else e.body_rows);
    }

    /// Whether something tall, now gone, scrolled the transcript away and
    /// left a gap worth repainting. Repainted rows reach scrollback twice,
    /// so a menu or a few draft rows closing leaves things alone.
    fn gapped(e: *const Editor, screen: Size) bool {
        return e.gappedFor(screen, e.reservedRows());
    }

    pub fn gappedFor(e: *const Editor, screen: Size, content: usize) bool {
        if (e.panel_origin != null) return !e.overlayFrame();
        if (e.modalActive()) return false;
        if (e.transcript == null or e.splashActive()) return false;
        const region_ = &e.term.region;
        const least = @max(8, screen.rows / 4);
        return region_.displaced >= least and region_.padding(content) >= least;
    }

    fn anchorStale(e: *const Editor, current: Size) bool {
        const a = e.term.region.anchor orelse return false;
        return a.screen != @max(1, current.rows);
    }

    /// Permanent rows just written outside the region, and the blank-row
    /// case of the same bookkeeping. Everything that touches the writer
    /// directly goes through one of these or the anchor drifts.
    pub fn committed(e: *Editor, rows: usize) void {
        e.term.region.advance(rows);
    }

    pub fn blankLine(e: *Editor) !void {
        try e.w.writeByte('\n');
        e.committed(1);
        if (e.transcript) |t| try t.blank(t.ctx);
    }

    /// The array must outlive the editor.
    /// Borrow completions and enable Ctrl-G search on an empty draft.
    pub fn setChoices(e: *Editor, choices: []const Choice) void {
        e.palette.open = false;
        e.choices = choices;
        e.choice = 0;
        e.menu_navigated = false;
    }

    pub fn remember(e: *Editor, line: []const u8) !void {
        defer e.at = e.history.items.len; // the draft follows whatever history now holds
        if (e.history.items.len > 0 and std.mem.eql(u8, e.history.items[e.history.items.len - 1], line)) return;
        try e.history.ensureUnusedCapacity(e.gpa, 1);
        e.history.appendAssumeCapacity(try e.copyHistory(line));
    }

    fn copyHistory(e: *Editor, line: []const u8) ![]const u8 {
        if (line.len > @TypeOf(e.short_history).item_size) return e.gpa.dupe(u8, line);
        const slot = try e.short_history.create(e.gpa);
        @memcpy(slot[0..line.len], line);
        return slot[0..line.len];
    }

    fn freeHistoryLine(e: *Editor, line: []const u8) void {
        if (line.len > @TypeOf(e.short_history).item_size) return e.gpa.free(line);
        e.short_history.destroy(@ptrCast(@alignCast(@constCast(line.ptr))));
    }

    pub fn deinitHistory(e: *Editor) void {
        for (e.history.items) |line| e.freeHistoryLine(line);
        e.history.deinit(e.gpa);
        e.short_history.deinit(e.gpa);
    }

    /// Record a Ctrl-C that arrived as a signal while the caller was
    /// working, so the next prompt treats another tap as the second one
    /// instead of losing the first at the boundary.
    pub fn noteCtrlC(e: *Editor) void {
        e.ctrl_c_at = session.milliseconds();
    }

    /// Reads one submitted input, which may contain newlines. The result is
    /// valid until the next call; null means the terminal closed or
    /// a second Ctrl-C arrived within the window. The first Ctrl-C abandons
    /// the current draft and starts a fresh prompt.
    ///
    /// A draft `pollInput` typed during output isn't cleared here, and
    /// neither is a region the caller presented it in: this picks both up
    /// where they stand, so the composer under a turn becomes the prompt
    /// after it without a redraw in between. Submitting clears the draft
    /// instead, into storage of its own.
    pub fn readLine(e: *Editor) !?[]const u8 {
        try e.term.start();
        defer e.term.stop();
        return e.awaitLine();
    }

    fn awaitLine(e: *Editor) !?[]const u8 {
        while (true) {
            // Queued before any waiting command, so they go first. A modal
            // keeps the keyboard and the screen until it closes.
            if (e.later.items.len > 0 and e.queued != .eof and !e.modalActive()) return try e.takeLater();
            var action: ?Action = e.queued;
            e.queued = null;
            if (action == null) {
                if (!e.modalActive()) try e.unfenceInput();
                e.refillDeferred();
                // `pollInput` may have handed a modal the key that woke
                // the caller, and no other key has to follow it.
                if (!e.term.woken) {
                    // One draw per burst of input, not per pasted byte. Resize
                    // wakes the same wait; it doesn't need a key or a timer.
                    const mouse_wait = try e.term.mouseWait();
                    if (!e.term.buffered()) try e.draw(false);
                    var timeout: i32 = if (e.modal) |modal|
                        if (modal.active(modal.ctx) and modal.polling(modal.ctx)) modal_poll_ms else e.idleInterval()
                    else
                        e.idleInterval();
                    if (mouse_wait) |left| {
                        if (timeout < 0 or timeout > left) timeout = left;
                    }
                    // A modal keeps the screen, so the caller hears afterwards.
                    e.term.wake = if (e.modalActive()) -1 else e.wake;
                    action = try e.applyEvent(try e.term.next(timeout));
                }
                if (e.term.woken) {
                    e.term.woken = false;
                    try e.term.region.erase(e.w);
                    try e.w.flush();
                    return "";
                }
            }
            switch (action orelse continue) {
                .none => {},
                .eof => {
                    try e.term.region.erase(e.w);
                    try e.w.flush();
                    return null;
                },
                .submit => {
                    e.ctrl_c_at = null;
                    return try e.takeLine();
                },
                .cancel => {
                    // Redraw in place: only submitted drafts belong in scrollback.
                    e.resetDraft();
                    if (e.secondCtrlC()) {
                        try e.term.region.erase(e.w);
                        return null;
                    }
                },
            }
        }
    }

    const Action = enum { none, submit, cancel, eof };

    /// Leave the submitted input in scrollback and hand it over in storage
    /// of its own, with the draft already clear for whatever comes next.
    fn takeLine(e: *Editor) ![]const u8 {
        try e.leave();
        e.submitted.clearRetainingCapacity();
        try e.submitted.appendSlice(e.gpa, e.text.items);
        e.resetDraft();
        return e.submitted.items;
    }

    /// The task being drafted in queue mode, null for other drafts.
    pub fn queueing(e: *const Editor) ?[]const u8 {
        return if (e.queue_mode) std.mem.trim(u8, e.text.items, " \t\n") else null;
    }

    /// Trade a leading `->` for queue mode, with the blanks after it.
    fn enterQueue(e: *Editor) void {
        const c = e.chrome orelse return;
        if (c.queue_style == null) return;
        var end: usize = 0;
        if (std.mem.startsWith(u8, e.text.items, "->")) {
            e.queue_mode = true;
            end = 2;
        } else if (!e.queue_mode or std.mem.trim(u8, e.text.items, " ").len > 0) return;
        while (end < e.text.items.len and e.text.items[end] == ' ') end += 1;
        e.text.replaceRangeAssumeCapacity(0, end, &.{});
        e.cursor -|= end;
    }

    /// Deleting backwards from the start of the draft deletes the mode.
    fn leaveQueue(e: *Editor) bool {
        if (!e.queue_mode or e.cursor > 0) return false;
        e.queue_mode = false;
        return true;
    }

    /// `takeLine` for the oldest queued prompt. The draft being typed, or
    /// a command waiting in it, stays as it was.
    fn takeLater(e: *Editor) ![]const u8 {
        e.submitted.clearRetainingCapacity();
        try e.submitted.appendSlice(e.gpa, e.later.items[0]);
        e.gpa.free(e.later.orderedRemove(0));
        const cursor = e.cursor;
        std.mem.swap(std.ArrayList(u8), &e.text, &e.submitted);
        defer e.cursor = cursor;
        defer std.mem.swap(std.ArrayList(u8), &e.text, &e.submitted);
        try e.leave();
        return e.text.items; // `submitted` again once the swap is undone
    }

    /// Forget guidance and queued prompts a stopped turn won't send,
    /// keeping them in history for Up. False when there were none.
    pub fn dropPending(e: *Editor) !bool {
        if (e.pending.items.len == 0 and e.later.items.len == 0) return false;
        e.pending.clearRetainingCapacity();
        while (e.later.items.len > 0) {
            try e.remember(e.later.items[0]);
            e.gpa.free(e.later.orderedRemove(0));
        }
        return true;
    }

    fn resetDraft(e: *Editor) void {
        e.palette.open = false;
        e.queue_mode = false;
        e.text.clearRetainingCapacity();
        e.draft.clearRetainingCapacity();
        e.cursor = 0;
        e.draft_cursor = 0;
        e.choice = 0;
        e.menu_navigated = false;
        e.menu_dismissed = false;
        e.view_start = 0;
        e.at = e.history.items.len;
    }

    /// One decoded event against the draft, wherever it arrived. Completion
    /// spends an Enter here, so a queued Enter means a submit and nothing
    /// else. Returns the action that ends a prompt, if the event was one.
    fn applyEvent(e: *Editor, event: Event) !?Action {
        switch (event) {
            // Never input: not to the draft, and not to a modal either.
            .focus => |on| {
                e.term.focused = on;
                if (!on) _ = e.panelMouse(null);
                if (!on and e.pressed != null) {
                    try e.clearSelection();
                    e.pressed = null;
                }
                if (!on and e.term.link_pointer) try e.point(null, false, null);
                if (!on) if (e.snow) |*snow| snow.leave();
                return null;
            },
            .background => |rgb| {
                e.term.background = rgb;
                return null;
            },
            .mouse => |m| {
                try e.handleMouse(m);
                return null;
            },
            .key, .paste => {
                _ = e.panelMouse(null);
                const dismiss = e.selection != null and event == .key and event.key.code == .escape;
                try e.clearSelection();
                if (dismiss) return null;
                e.pressed = null;
                if (e.term.link_pointer) try e.point(null, false, null);
                try e.scrollTranscript(.live);
                try e.term.reclaimMouse();
            },
            else => {},
        }
        if (e.modal) |modal| if (modal.active(modal.ctx)) {
            switch (event) {
                .resize => {
                    e.screen_dirty = true;
                    e.clearPressed();
                },
                .eof => return .eof,
                else => try modal.event(modal.ctx, event),
            }
            return null;
        };
        if (e.palette.open and (event == .key or event == .paste)) {
            try e.palette.handle(e, event);
            return null;
        }
        switch (event) {
            .resize => {
                e.screen_dirty = true;
                e.clearPressed();
            },
            .eof => return .eof,
            .paste => |text| {
                e.notice = null;
                // Some terminals send an empty paste when the clipboard
                // holds only a picture.
                if (text.len > 0) try e.insertPasted(text) else try e.pasteImage();
            },
            .key => |key| {
                e.notice = null;
                const action = try e.handleKey(key);
                if (action == .submit and try e.completeChoiceFor(true)) return null;
                // A key that was typed, or split across pastes, is whole now.
                if (action == .submit) try e.hideSecrets();
                // A command queued behind a turn waits, except side commands
                // the modal explicitly claims via `queue_submit`.
                const waits = e.queue_mode and e.accept != null;
                if (action == .submit) if (e.modal) |modal| {
                    const claim = if (waits) modal.queue_submit else modal.submit;
                    if (claim) |fn_ptr| if (try fn_ptr(modal.ctx, e.text.items)) {
                        e.ctrl_c_at = null;
                        e.resetDraft();
                        return null;
                    };
                };
                if (action != .none) return action;
            },
            else => {},
        }
        return null;
    }

    /// True when the drain stops: a prompt-ending action is queued for
    /// `readLine`, with every byte after it left undecoded.
    fn polledAction(e: *Editor, action: Action) !bool {
        if (action == .submit) if (e.accept) |accept| {
            if (e.queueing()) |task| {
                if (task.len == 0) return false; // still waiting for the task
                // A command waits for the turn anyway, behind these.
                if (accept(task)) {
                    const copy = try e.gpa.dupe(u8, task);
                    errdefer e.gpa.free(copy);
                    try e.later.append(e.gpa, copy);
                    e.ctrl_c_at = null;
                    e.resetDraft();
                    return false;
                }
                e.queued = action;
                return true;
            }
            const text = std.mem.trim(u8, e.text.items, " \t\n");
            if (text.len == 0 or accept(text)) {
                if (text.len != 0) {
                    try e.remember(e.text.items);
                    try e.pending.append(e.gpa, e.history.items[e.history.items.len - 1]);
                }
                e.ctrl_c_at = null;
                e.resetDraft();
                return false;
            }
        };
        e.queued = action;
        return true;
    }

    /// Drain without blocking. An accepted Enter starts a fresh draft in
    /// the same burst. Other prompt-ending actions stay with `readLine`,
    /// along with all bytes after them. In output mode Ctrl-C signals.
    pub fn modalActive(e: *const Editor) bool {
        return e.palette.open or (if (e.modal) |modal| modal.active(modal.ctx) else false);
    }

    pub fn overlayFrame(e: *const Editor) bool {
        return e.frame_placement != .bottom;
    }

    pub fn panelCursor(e: *const Editor, cursor: Position) Position {
        return .{ .row = e.panel_origin.? + cursor.row, .col = cursor.col };
    }

    fn splashActive(e: *const Editor) bool {
        if (e.modalActive()) return false;
        return if (e.splash) |splash| splash.active(splash.ctx) else false;
    }

    /// Whether the footer animation may run: there is chrome for it to
    /// rewrite, something is showing that chrome's footer, and the
    /// terminal hasn't said nobody is looking. Focus starts unknown and
    /// terminals without reporting never resolve it, so only an explicit
    /// loss pauses anything, as does a held transcript view or a
    /// selection the draw won't paint over. The detail itself isn't
    /// required here, because an update may be what puts it there; only
    /// the idle timer waits for it.
    fn footerAnimationDue(e: *const Editor) bool {
        if (e.footer_animation == null or e.term.focused == false or e.notice != null or e.holdingView() or e.selection != null or e.modalActive()) return false;
        const c = e.chrome orelse return false;
        // Bash mode takes the detail's place, and a borderless prompt
        // gives its one footer row to the work in progress.
        if (c.shell_style != null and std.mem.startsWith(u8, e.text.items, "!")) return false;
        return c.border != .none or e.status == null;
    }

    fn updateFooterAnimation(e: *Editor) !void {
        if (!e.footerAnimationDue()) return;
        const animation = e.footer_animation.?;
        try animation.update(animation.ctx, &e.chrome.?, session.milliseconds());
    }

    fn idleInterval(e: *const Editor) i32 {
        var splash = if (e.splashActive() and e.splash.?.interval_ms > 0) e.splash.?.interval_ms else -1;
        var panel_shown = false;
        if (!e.modalActive()) if (e.idle_panel) |panel| {
            const next = panel.interval(panel.ctx);
            if (next > 0) {
                panel_shown = true;
                splash = if (splash < 0) next else @min(splash, next);
            }
        };
        // The panel owns the screen while it's up, so the footer under
        // it earns no wakeups of its own.
        if (!panel_shown and e.footerAnimationDue()) {
            const next = e.footer_animation.?.interval_ms;
            const c = e.chrome.?;
            if (next > 0 and (c.footer_detail.len > 0 or c.footer_detail_icon != null))
                splash = if (splash < 0) next else @min(splash, next);
        }
        if (e.pet) |*pet| if (pet.field != null) {
            const next = pet.interval(session.milliseconds());
            splash = if (splash < 0) next else @min(splash, next);
        };
        if (e.snow) |*snow| if (snow.field != null) {
            const next = snow.interval(session.milliseconds());
            return if (splash < 0) next else @min(splash, next);
        };
        return splash;
    }

    /// Set aside everything typed before this modal could be seen: the
    /// undecoded bytes after the queued action, then whatever the kernel
    /// already holds. Without this, `/new\rnext task\r` typed during work
    /// would answer a question that hadn't appeared yet.
    fn fenceInput(e: *Editor) !void {
        e.fenced = true;
        // Buffered bytes precede any deferred remainder they were split
        // from, so they go back in at the read offset, not the end.
        try e.deferred.insertSlice(e.gpa, e.deferred_at, e.term.bytes[e.term.head..e.term.tail]);
        e.term.head = 0;
        e.term.tail = 0;
        // Focus is about now, not about the prompt these are kept for.
        defer if (@import("tui/focus.zig").take(&e.deferred, e.deferred_at)) |on| {
            e.term.focused = on;
        };
        while (true) {
            var fds = [_]posix.pollfd{.{ .fd = e.input_fd, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, 0) == 0 or fds[0].revents & posix.POLL.IN == 0) return;
            var buf: [4096]u8 = undefined;
            const n = posix.read(e.input_fd, &buf) catch return;
            if (n == 0) return;
            try e.deferred.appendSlice(e.gpa, buf[0..n]);
        }
    }

    /// The modal is done. Bytes it didn't consume were typed after the
    /// fenced ones, so they join the end of the same queue.
    fn unfenceInput(e: *Editor) !void {
        if (!e.fenced) return;
        e.fenced = false;
        try e.deferred.appendSlice(e.gpa, e.term.bytes[e.term.head..e.term.tail]);
        e.term.head = 0;
        e.term.tail = 0;
    }

    /// Move the next chunk of deferred typeahead into the session buffer.
    /// Deferred bytes always precede the kernel, however much there is.
    fn refillDeferred(e: *Editor) void {
        if (e.fenced or e.term.buffered() or e.deferred_at >= e.deferred.items.len) return;
        const n = @min(e.term.bytes.len, e.deferred.items.len - e.deferred_at);
        @memcpy(e.term.bytes[0..n], e.deferred.items[e.deferred_at..][0..n]);
        e.term.head = 0;
        e.term.tail = n;
        e.deferred_at += n;
        if (e.deferred_at == e.deferred.items.len) {
            e.deferred.clearRetainingCapacity();
            e.deferred_at = 0;
        }
    }

    /// True when input belongs to `readLine` again, with any fence lifted.
    fn modalStopped(e: *Editor) !bool {
        if (e.queued == null or e.modalActive()) return false;
        try e.unfenceInput();
        return true;
    }

    pub fn pollInput(e: *Editor) !void {
        // A queued command stops the draft, but a modal that arrived after
        // it — a script's question — still needs the keyboard. The command
        // stays queued for `readLine`, everything typed before the modal
        // appeared is fenced off for the prompts after it, and input stops
        // again the moment the modal closes.
        if (e.queued != null and e.queued != .eof and e.modalActive() and !e.fenced)
            try e.fenceInput();
        if (!e.modalActive()) try e.unfenceInput();
        if (try e.modalStopped()) {
            // Nothing reads input until `readLine`, and pointer reports
            // could fill the tty's queue ahead of what's typed.
            e.term.pauseMouse();
            e.clearPressed();
            return;
        }
        _ = try e.term.mouseWait();
        e.expirePressed();
        if (e.modal) |modal| if (modal.active(modal.ctx) and modal.polling(modal.ctx))
            try modal.event(modal.ctx, .timeout);
        while (true) {
            e.refillDeferred();
            while (e.term.buffered()) {
                if (try e.modalStopped()) return;
                const b = e.term.bytes[e.term.head];
                e.term.head += 1;
                if (try e.term.decoder.feed(e.gpa, b)) |event| {
                    e.term.escape_at = null;
                    if (try e.applyEvent(event)) |action|
                        if (try e.polledAction(action)) return;
                }
            }
            // A lone Esc expires here too, not only in the blocking
            // prompt: during output the animation frames call back often
            // enough, and Esc has to close a modal or menu while work runs.
            if (e.term.decoder.pendingEscape()) {
                const now = session.milliseconds();
                if (e.term.escape_at == null) {
                    e.term.escape_at = now;
                } else if (now - e.term.escape_at.? >= 50) {
                    e.term.escape_at = null;
                    if (e.term.decoder.expire()) |event|
                        if (try e.applyEvent(event)) |action|
                            if (try e.polledAction(action)) return;
                }
            } else e.term.escape_at = null;
            if (try e.modalStopped()) return;
            if (e.deferred_at < e.deferred.items.len and !e.fenced) continue;
            var fds = [_]posix.pollfd{.{ .fd = e.input_fd, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, 0) == 0) return;
            if (fds[0].revents & posix.POLL.IN == 0) {
                e.queued = .eof; // hung up or errored, with nothing left to read
                return;
            }
            e.term.head = 0;
            e.term.tail = posix.read(e.input_fd, &e.term.bytes) catch |err| switch (err) {
                error.InputOutput => {
                    e.queued = .eof;
                    return;
                },
                else => |other| return other,
            };
            if (e.term.tail == 0) {
                e.queued = .eof;
                return;
            }
        }
    }

    /// A composed draft waiting in the editor's canvas.
    pub const Draft = struct { rows: usize, cursor: Position, status_shown: bool = false };

    pub const IdlePanel = struct {
        ctx: *anyopaque,
        /// Draw even without a timer when the app has static content.
        visible: ?*const fn (*anyopaque) bool = null,
        interval: *const fn (*anyopaque) i32,
        draw: *const fn (*anyopaque, Size) anyerror!void,
        /// Return true to consume the event. Null cancels any active drag.
        mouse: ?*const fn (*anyopaque, ?Mouse) bool = null,
    };

    /// Compose the draft for a terminal `screen.cols` wide, in at most
    /// `screen.rows` rows, so a caller can stack its own live rows above
    /// the composer and still keep the lot on screen. `writeDraft` emits
    /// it; the cursor is relative to the draft's first row.
    pub fn composeDraft(e: *Editor, screen: Size) !Draft {
        try e.updateFooterAnimation();
        try e.sendIcons();
        e.drawn_cols = screen.cols;
        e.drawn_rows = 0;
        const cursor = try e.render(screen, false);
        return .{ .rows = e.frame.rows, .cursor = cursor, .status_shown = e.status_shown };
    }

    pub fn writeDraft(e: *const Editor, w: *Writer) !void {
        try e.frame.write(w);
    }

    /// The region the prompt draws in. A caller presenting the composer
    /// under its own output presents in this one, or `readLine` couldn't
    /// take the frame over where it stands.
    pub fn region(e: *Editor) *Region {
        return &e.term.region;
    }

    /// Every spelling the decoder knows lands here once, so legacy CSI,
    /// kitty keys and raw controls can't drift apart.
    fn handleKey(e: *Editor, key: Key) !Action {
        const modified = key.ctrl or key.alt or key.shift;
        switch (key.code) {
            .enter => if (modified) try e.insert("\n") else return .submit,
            .tab => if (key.shift) {
                // The menu keeps the key while it's up; otherwise the
                // draft stays exactly as it is and the level moves.
                if (!e.moveChoice(true)) e.runCycle(false);
            } else if (!try e.completeChoice()) try e.insert("\t"),
            .backspace => if (e.leaveQueue()) {
                // The hidden arrow deletes like text: only a word delete
                // takes both characters. Not `insert`, which could find a
                // new arrow in what follows.
                if (!key.ctrl and !key.alt) {
                    try e.text.insert(e.gpa, 0, '-');
                    e.cursor = 1;
                }
            } else e.remove(if (key.ctrl or key.alt) e.wordStart() else e.before(e.cursor), e.cursor),
            // With no menu to close, Esc stops the work in progress.
            .escape => {
                if (e.menuCount() == 0) if (e.interrupt) |stop| stop();
                e.menu_dismissed = true;
            },
            .up => try e.vertical(true, modified),
            .down => try e.vertical(false, modified),
            .left => e.cursor = if (modified) e.wordStart() else e.before(e.cursor),
            .right => e.cursor = if (modified) e.wordEnd() else e.after(e.cursor),
            .home => e.cursor = if (modified) 0 else e.lineStart(),
            .end => e.cursor = if (modified) e.text.items.len else e.lineEnd(),
            .delete => e.remove(e.cursor, if (modified) e.wordEnd() else e.after(e.cursor)),
            .page_up => try e.recall(0),
            .page_down => try e.recall(e.history.items.len),
            .character => {
                if (key.ctrl) switch (key.char) {
                    'c' => return .cancel,
                    'g' => if (!key.alt and e.text.items.len == 0 and e.choices.len != 0) {
                        e.palette.open = true;
                        e.palette.selected = 0;
                        e.palette.query.text.clearRetainingCapacity();
                        e.palette.query.cursor = 0;
                    },
                    'a' => e.cursor = e.lineStart(),
                    'e' => e.cursor = e.lineEnd(),
                    'u' => if (!e.leaveQueue()) e.remove(e.lineStart(), e.cursor),
                    'k' => e.remove(e.cursor, e.lineEnd()),
                    'w' => if (!e.leaveQueue()) e.remove(e.wordStart(), e.cursor),
                    'p' => try e.vertical(true, false),
                    'n' => try e.vertical(false, false),
                    'l' => try e.clearScreen(),
                    'v' => try e.pasteImage(),
                    'j' => try e.insert("\n"),
                    else => {},
                } else if (key.alt) switch (key.char) {
                    'b' => e.cursor = e.wordStart(),
                    'f' => e.cursor = e.wordEnd(),
                    'd' => e.remove(e.cursor, e.wordEnd()),
                    '<' => try e.recall(0),
                    '>' => try e.recall(e.history.items.len),
                    't' => e.runCycle(false),
                    'T' => e.runCycle(true),
                    // Windows Terminal keeps Ctrl-V for itself.
                    'v' => if (platform.is_windows) try e.pasteImage(),
                    else => {},
                } else {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(key.char, &buf) catch return .none;
                    try e.insert(buf[0..n]);
                }
            },
            else => {},
        }
        return .none;
    }

    fn runCycle(e: *Editor, back: bool) void {
        const cycle = e.cycle orelse return;
        if (cycle.run(cycle.ctx, back)) |notice| {
            e.notice = notice;
            e.notice_bad = false;
        }
    }

    fn secondCtrlC(e: *Editor) bool {
        return e.secondCtrlCAt(session.milliseconds());
    }
    fn secondCtrlCAt(e: *Editor, now: i64) bool {
        if (e.ctrl_c_at) |t| if (now - t < 2000) return true;
        e.ctrl_c_at = now;
        return false;
    }

    fn pasteImage(e: *Editor) !void {
        const images = e.images orelse return;
        switch (images.paste(images.ctx)) {
            .marker => |marker| try e.insert(marker),
            .problem => |problem| {
                e.notice = problem;
                e.notice_bad = true;
            },
        }
    }

    fn insertPasted(e: *Editor, text: []const u8) !void {
        const secrets = e.secrets orelse return e.insert(text);
        const hidden = try secrets.run(secrets.ctx, e.gpa, text) orelse return e.insert(text);
        defer e.gpa.free(hidden);
        try e.insert(hidden);
        e.notice = "Secret hidden from the model · scripts can still use it";
        e.notice_bad = false;
    }

    fn hideSecrets(e: *Editor) !void {
        const secrets = e.secrets orelse return;
        const hidden = try secrets.run(secrets.ctx, e.gpa, e.text.items) orelse return;
        defer e.gpa.free(hidden);
        std.crypto.secureZero(u8, e.text.items);
        e.text.clearRetainingCapacity();
        try e.text.appendSlice(e.gpa, hidden);
        e.cursor = e.text.items.len;
    }

    /// The draft moves, wraps and deletes by these: a glyph, or a whole
    /// marker, since part of one no longer names a picture or a secret.
    fn unit(text: []const u8) struct { len: usize, width: usize } {
        const marker = markerLen(text);
        if (marker > 0) return .{ .len = marker, .width = markerWidth(text) };
        const glyph = terminal.glyph(text);
        return .{ .len = glyph.len, .width = glyph.width };
    }

    /// Draws one row of the draft, or only measures it without a view.
    fn drawRow(view: ?View, x: usize, y: usize, text: []const u8) !usize {
        var col = x;
        var from: usize = 0;
        while (from < text.len) {
            var to = from;
            var marker: usize = 0;
            while (to < text.len) : (to += 1) {
                marker = markerLen(text[to..]);
                if (marker > 0) break;
            }
            if (view) |v| {
                _ = try v.text(col, y, text[from..to], .{});
                if (marker > 0) {
                    const at = col + textWidth(text[from..to]);
                    if (secretMarker(text[to..]) > 0) {
                        _ = try v.text(at, y, secret_icon, .{});
                        _ = try v.text(at + secret_icon_width, y, secretLabel(text[to..]), .{ .fg = .yellow });
                    } else _ = try v.text(at, y, image_icon, .{});
                }
            }
            col += textWidth(text[from..to]) + if (marker > 0) markerWidth(text[to..]) else 0;
            from = to + marker;
        }
        return col - x;
    }

    fn draftWidth(text: []const u8) usize {
        return drawRow(null, 0, 0, text) catch unreachable; // nothing drawn, nothing to fail
    }

    /// Start of a marker ending at `end`.
    fn markerBefore(e: *const Editor, end: usize) ?usize {
        const start = std.mem.findScalarLast(u8, e.text.items[0..end], '[') orelse return null;
        const len = markerLen(e.text.items[start..]);
        return if (len > 0 and start + len == end) start else null;
    }

    /// An edit can complete a marker around the cursor, which then belongs
    /// after it.
    fn leaveMarker(e: *Editor) void {
        const start = std.mem.findScalarLast(u8, e.text.items[0..e.cursor], '[') orelse return;
        e.cursor = @max(e.cursor, start + markerLen(e.text.items[start..]));
    }

    fn insert(e: *Editor, bytes: []const u8) !void {
        try e.text.insertSlice(e.gpa, e.cursor, bytes);
        e.cursor += bytes.len;
        e.leaveMarker();
        e.enterQueue();
        e.choice = 0;
        e.menu_navigated = false;
        e.menu_dismissed = false;
    }

    fn remove(e: *Editor, from: usize, to: usize) void {
        e.text.replaceRangeAssumeCapacity(from, to - from, &.{});
        e.cursor = from;
        e.leaveMarker();
        e.choice = 0;
        e.menu_navigated = false;
        e.menu_dismissed = false;
    }

    fn exactChoice(e: *const Editor, text: []const u8) bool {
        for (e.choices) |choice| {
            if (std.mem.eql(u8, choice.text, text)) return true;
        }
        return false;
    }

    fn choiceMatches(choice_text: []const u8, text: []const u8, nested_only: bool) bool {
        if (nested_only) {
            return choice_text.len > text.len and
                std.mem.startsWith(u8, choice_text, text) and
                choice_text[text.len] == ' ' and
                std.mem.findScalarPos(u8, choice_text, text.len + 1, ' ') == null;
        }
        if (std.mem.findScalar(u8, text, ' ') != null) {
            if (!std.mem.startsWith(u8, choice_text, text) or choice_text.len == text.len) return false;
            return std.mem.findScalarPos(u8, choice_text, text.len, ' ') == null;
        }
        return std.mem.findScalar(u8, choice_text, ' ') == null and std.mem.startsWith(u8, choice_text, text);
    }

    /// True when the menu is showing nested subcommands without an active
    /// selection yet, so Enter submits the draft while Tab or arrows pick one.
    fn menuPassive(e: *const Editor) bool {
        if (e.menu_navigated or e.menu_dismissed) return false;
        if (e.paths.names.items.len != 0) return false;
        const text = e.text.items;
        if (text.len == 0 or e.cursor != text.len) return false;
        if (std.mem.findAny(u8, text, "\t\n") != null) return false;
        return std.mem.endsWith(u8, text, " ") or e.exactChoice(text);
    }

    fn menuCount(e: *Editor) usize {
        const text = e.text.items;
        if (e.menu_dismissed) return 0;
        if (e.path_io) |io| {
            const token = @import("tui/paths.zig").tokenAt(text, e.cursor);
            e.paths.refresh(e.gpa, io, token);
            if (token.len != 0) return e.paths.names.items.len;
        }
        if (text.len == 0 or e.cursor != text.len) return 0;
        if (std.mem.findAny(u8, text, "\t\n") != null) return 0;
        const nested_only = e.exactChoice(text);
        var count: usize = 0;
        for (e.choices) |choice| {
            if (choiceMatches(choice.text, text, nested_only)) count += 1;
        }
        return count;
    }

    fn choiceAt(e: *Editor, index: usize) Choice {
        if (e.paths.names.items.len != 0) return .{ .text = e.paths.names.items[index], .description = "" };
        const nested_only = e.exactChoice(e.text.items);
        var seen: usize = 0;
        for (e.choices) |choice| {
            if (!choiceMatches(choice.text, e.text.items, nested_only)) continue;
            if (seen == index) return choice;
            seen += 1;
        }
        unreachable;
    }

    fn moveChoice(e: *Editor, up: bool) bool {
        const count = e.menuCount();
        if (count == 0) return false;
        if (e.menuPassive()) {
            e.menu_navigated = true;
            e.choice = if (up) count - 1 else 0;
            return true;
        }
        e.choice = @min(e.choice, count - 1);
        e.choice = if (up) (e.choice + count - 1) % count else (e.choice + 1) % count;
        return true;
    }

    fn completeChoice(e: *Editor) !bool {
        return e.completeChoiceFor(false);
    }

    fn completeChoiceFor(e: *Editor, from_submit: bool) !bool {
        if (from_submit and e.menuPassive()) return false;
        const count = e.menuCount();
        if (count == 0) return false;
        const choice = e.choiceAt(@min(e.choice, count - 1));
        if (e.paths.names.items.len != 0) {
            try e.insert(choice.text[e.paths.prefix_len..]);
            // A file may itself prefix another file (build.zig and
            // build.zig.zon). Enter after picking it should submit.
            e.menu_dismissed = !std.mem.endsWith(u8, choice.text, "/");
            return true;
        }
        e.text.clearRetainingCapacity();
        try e.text.appendSlice(e.gpa, choice.text);
        e.cursor = e.text.items.len;
        e.choice = 0;
        e.menu_navigated = false;
        return true;
    }

    /// Completion first, then the wrapped or multiline draft, then history.
    /// A modified arrow skips straight to history.
    fn vertical(e: *Editor, up: bool, modified: bool) !void {
        if (!modified and e.moveChoice(up)) return;
        if (up) {
            if (modified or !try e.moveLine(true)) try e.recall(e.at -| 1);
        } else if (modified or !try e.moveLine(false)) {
            try e.recall(@min(e.at + 1, e.history.items.len));
        }
    }

    /// Keeps what's on screen before history replaces it: the draft with its
    /// cursor, or edits made to a recalled entry.
    fn stash(e: *Editor) !void {
        if (e.at == e.history.items.len) {
            e.draft.clearRetainingCapacity();
            try e.draft.appendSlice(e.gpa, e.text.items);
            e.draft_cursor = e.cursor;
        } else if (!std.mem.eql(u8, e.history.items[e.at], e.text.items)) {
            const copy = try e.copyHistory(e.text.items);
            e.freeHistoryLine(e.history.items[e.at]);
            e.history.items[e.at] = copy;
        }
    }

    fn recall(e: *Editor, index: usize) !void {
        if (index == e.at) return;
        try e.stash();
        e.at = index;
        e.text.clearRetainingCapacity();
        if (index < e.history.items.len) {
            try e.text.appendSlice(e.gpa, e.history.items[index]);
            e.cursor = e.text.items.len;
        } else {
            try e.text.appendSlice(e.gpa, e.draft.items);
            e.cursor = @min(e.draft_cursor, e.text.items.len);
        }
        e.choice = 0;
        e.menu_navigated = false;
        e.menu_dismissed = false;
    }

    fn before(e: *Editor, i: usize) usize {
        if (i == 0) return 0;
        const start = if (std.mem.findScalarLast(u8, e.text.items[0..i], '\n')) |at| at + 1 else 0;
        if (i == start) return i - 1;
        var p = start;
        var previous = start;
        while (p < i) {
            previous = p;
            p += unit(e.text.items[p..]).len;
        }
        return previous;
    }

    fn after(e: *Editor, i: usize) usize {
        if (i >= e.text.items.len) return e.text.items.len;
        return i + unit(e.text.items[i..]).len;
    }

    fn lineStart(e: *Editor) usize {
        return if (std.mem.findScalarLast(u8, e.text.items[0..e.cursor], '\n')) |i| i + 1 else 0;
    }

    fn lineEnd(e: *Editor) usize {
        return std.mem.findScalarPos(u8, e.text.items, e.cursor, '\n') orelse e.text.items.len;
    }

    fn wordStart(e: *Editor) usize {
        const s = e.text.items;
        var p = e.cursor;
        while (p > 0 and std.ascii.isWhitespace(s[p - 1])) p -= 1;
        if (e.markerBefore(p)) |start| return start;
        while (p > 0 and !std.ascii.isWhitespace(s[p - 1]) and e.markerBefore(p) == null) p -= 1;
        return p;
    }

    fn wordEnd(e: *Editor) usize {
        const s = e.text.items;
        var p = e.cursor;
        while (p < s.len and std.ascii.isWhitespace(s[p])) p += 1;
        const marker = markerLen(s[p..]);
        if (marker > 0) return p + marker;
        while (p < s.len and !std.ascii.isWhitespace(s[p]) and markerLen(s[p..]) == 0) p += 1;
        return p;
    }

    /// Moves to the same column on the neighbouring visual row (once the
    /// draft has been laid out) or logical line. False when there isn't
    /// one, which is history's turn.
    fn moveLine(e: *Editor, up: bool) !bool {
        if (e.layout_cols > 0) {
            try e.layout(e.layout_cols, e.layout_indent);
            const at = e.cursorAt();
            const target_idx = if (up)
                (if (at.row == 0) return false else at.row - 1)
            else
                (if (at.row + 1 >= e.rows.items.len) return false else at.row + 1);
            const target = e.rows.items[target_idx];
            // A cursor at a soft-wrap boundary snaps back down to the row
            // below in `cursorAt`, so keep it before the boundary.
            const soft_wrap = target_idx + 1 < e.rows.items.len and
                e.rows.items[target_idx + 1].start == target.end;
            var i = target.start;
            var col = target.indent;
            while (i < target.end) {
                const glyph = unit(e.text.items[i..]);
                if (col + glyph.width > at.col) break;
                if (soft_wrap and i + glyph.len >= target.end) break;
                col += glyph.width;
                i += glyph.len;
            }
            e.cursor = i;
            return true;
        }
        const start = e.lineStart();
        const end = e.lineEnd();
        var target_start: usize = undefined;
        var target_end: usize = undefined;
        if (up) {
            if (start == 0) return false;
            target_end = start - 1;
            target_start = if (std.mem.findScalarLast(u8, e.text.items[0..target_end], '\n')) |i| i + 1 else 0;
        } else {
            if (end == e.text.items.len) return false;
            target_start = end + 1;
            target_end = std.mem.findScalarPos(u8, e.text.items, target_start, '\n') orelse e.text.items.len;
        }
        const wanted = draftWidth(e.text.items[start..e.cursor]);
        var i = target_start;
        var col: usize = 0;
        while (i < target_end) {
            const glyph = unit(e.text.items[i..]);
            if (col + glyph.width > wanted) break;
            col += glyph.width;
            i += glyph.len;
        }
        e.cursor = i;
        return true;
    }

    /// Draws the finished input in full, then puts the cursor below it, so
    /// a prompt taller than the screen still reaches scrollback intact.
    /// The full draw carries no padding: the region collapses onto the
    /// transcript and `present` erases the shrinkage, so the gap that held
    /// the composer at the bottom never becomes scrollback's. Advancing
    /// by the prompt after `present` grew the span for tall content lands
    /// the same as counting from the span the prompt started with.
    fn leave(e: *Editor) !void {
        if (e.splash) |splash| try splash.commit(splash.ctx);
        e.cursor = e.text.items.len;
        try e.draw(true);
        try e.w.writeByte('\n');
        try e.w.flush();
        e.committed(e.frame.rows);
        e.term.region.reset();
        if (e.transcript) |t| try t.prompt(t.ctx, e.text.items);
        e.view_start = 0;
    }

    /// Wraps the draft into rows of `usable` cells, a width the caller
    /// keeps a cursor column short of the edge, so the cursor position
    /// never depends on how the terminal handles its last column.
    ///
    /// A word that won't fit moves whole to the next row, like `drawText`:
    /// only a word longer than a row of its own breaks by cells. Wrapped
    /// rows keep `indent`, so the draft shares one gutter with its prompt
    /// and explicit newlines; a row drops it only when the glyph starting
    /// that row is too wide to fit beside it. Rows stay contiguous slices
    /// of the draft, split only at newlines, and that's what keeps
    /// `cursorAt` exact. Blanks before a moved word trail the row above.
    /// One blank that lands exactly on the edge hides in that row too,
    /// since the canvas clips it and the cursors on either side still land
    /// on the edge and on the next row; further blanks start the next row,
    /// where they stay countable. A cursor at a wrap point belongs to the
    /// row below, and one on a newline to the end of its row.
    fn layout(e: *Editor, usable: usize, indent: usize) !void {
        e.layout_cols = usable;
        e.layout_indent = indent;
        e.rows.clearRetainingCapacity();
        const s = e.text.items;
        var start: usize = 0;
        var row_indent = indent;
        var col = indent;
        var i: usize = 0;
        // Where the word being scanned began, if blanks in this row came
        // before it. Rescanning that word after a move is the only repeat.
        var break_at: ?usize = null;
        var after_blank = false;
        while (i < s.len) {
            if (s[i] == '\n') {
                try e.rows.append(e.gpa, .{ .start = start, .end = i, .indent = row_indent });
                i += 1;
                start = i;
                row_indent = indent;
                col = indent;
                break_at = null;
                after_blank = false;
                continue;
            }
            const glyph = unit(s[i..]);
            const blank = s[i] == ' ' or s[i] == '\t';
            if (!blank and after_blank and i > start) break_at = i;
            if (col + glyph.width > usable and col > 0) {
                var end = i; // a long word, or a wide glyph, breaks by cells
                if (blank and col == usable) {
                    end = i + glyph.len; // hidden past the edge, see above
                } else if (!blank) {
                    if (break_at) |word| end = word;
                }
                if (end == start) {
                    // Nothing fits beside the prompt, so this row alone
                    // gives up the gutter instead of wrapping forever.
                    row_indent = 0;
                    col = 0;
                    continue;
                }
                try e.rows.append(e.gpa, .{ .start = start, .end = end, .indent = row_indent });
                start = end;
                i = end;
                row_indent = indent;
                col = indent;
                break_at = null;
                after_blank = false;
                continue;
            }
            col += glyph.width;
            i += glyph.len;
            after_blank = blank;
        }
        try e.rows.append(e.gpa, .{ .start = start, .end = s.len, .indent = row_indent });
    }

    fn cursorAt(e: *Editor) struct { row: usize, col: usize } {
        for (e.rows.items, 0..) |row, i| {
            const last = i + 1 == e.rows.items.len;
            // A gap before the next row is the newline this row ends on.
            // Without one the rows share the position, and a wrap point —
            // a newline after a hidden blank included — belongs below.
            if (e.cursor < row.end or (e.cursor == row.end and (last or e.rows.items[i + 1].start > e.cursor))) {
                return .{ .row = i, .col = row.indent + draftWidth(e.text.items[row.start..e.cursor]) };
            }
        }
        unreachable; // every cursor position belongs to a row
    }

    /// A panel borrows the whole region without scrolling permanent rows
    /// into history. Split the transcript around the panel, reserving
    /// the last rows for live output the caller is about to append.
    pub fn beginPanel(e: *Editor, screen: Size, live: usize) !*Writer {
        const r = e.region();
        const height = @max(1, screen.rows);
        if (e.panel_origin == null or r.anchor == null or r.anchor.?.span != height) {
            try e.w.writeAll("\x1b[H");
            r.reset();
            r.anchorAt(height, height);
        }
        const w = r.begin();
        const room = height -| live -| e.frame.rows;
        const origin = e.frame_placement.origin(height -| live, e.frame.rows);
        e.panel_origin = origin;
        var page: Transcript.Page = .{ .bytes = "", .rows = 0, .full = false };
        if (room > 0) if (e.transcript) |t| if (t.snapshot) |snapshot| {
            page = (try snapshot(t.ctx, screen, room, null, null)).page;
        };
        // Snapshot rows end in newlines. Keep the latest rows below the
        // panel when the transcript is shorter than the available space.
        const below = room - origin;
        const above_rows = page.rows -| below;
        var lines = std.mem.splitScalar(u8, page.bytes, '\n');
        for (0..above_rows) |_| {
            try w.writeAll(lines.next().?);
            try w.writeByte('\n');
        }
        try w.splatByteAll('\n', origin - above_rows);
        try e.writeDraft(w);
        if (page.rows > above_rows) {
            try w.writeByte('\n');
            const rest = lines.rest();
            try w.writeAll(std.mem.cutSuffix(u8, rest, "\n") orelse rest);
        }
        try w.splatByteAll('\n', (below -| page.rows) + @intFromBool(live > 0));
        return w;
    }

    fn draw(e: *Editor, full: bool) !void {
        const screen = terminal.size();
        // Terminal reflow makes the old rows unreachable by counting, so a
        // resize starts cleanly instead of leaving fragments behind. The
        // size checks cover a resize between output handing the composer
        // over and the input loop starting to hear about them again,
        // height included and even with nothing live: a span counted for
        // the old screen would pad for rows that aren't there.
        if (e.screen_dirty or e.anchorStale(screen) or
            (e.term.region.height > 0 and ((e.drawn_cols != 0 and e.drawn_cols != screen.cols) or
                (e.drawn_rows != 0 and e.drawn_rows != screen.rows))))
            try e.resized(screen);
        if (!full and (e.holdingView() or e.selection != null)) return;
        if (e.transcript_pending) try e.scrollTranscript(.live);
        e.drawn_cols = screen.cols;
        e.drawn_rows = screen.rows;
        if (!full and !e.modalActive()) if (e.idle_panel) |panel| {
            if (panel.interval(panel.ctx) > 0 or (panel.visible != null and panel.visible.?(panel.ctx))) return panel.draw(panel.ctx, screen);
        };
        // After a resize, which may have cleared the images away, and
        // only for a screen that's about to show the composer.
        if (!full) {
            try e.updateFooterAnimation();
            try e.sendIcons();
        }
        var cursor = try e.renderFrame(screen, full, !full);
        // Check after `renderFrame` updates `body_rows`, so shrinking a
        // tall draft repaints on this frame instead of padding the freed
        // rows until the next redraw.
        if (!full and e.gapped(screen)) {
            try e.resized(screen);
            try e.sendIcons();
            cursor = try e.renderFrame(screen, full, !full);
        }
        // Padding above the composer, inside the region, holds its last
        // row at the bottom. Differential presentation retransmits only
        // rows that changed, so a draft growing into the gap costs the
        // composer rows it was going to rewrite anyway. The full draw
        // that leaves scrollback carries none.
        if (!full and e.overlayFrame()) {
            _ = try e.beginPanel(screen, 0);
            return e.term.region.present(e.w, e.panelCursor(cursor));
        }
        const pad = if (full) 0 else e.term.region.padding(e.frame.rows);
        const w = e.term.region.begin();
        for (0..pad) |_| try w.writeByte('\n');
        try e.frame.write(w);
        try e.term.region.present(e.w, .{ .row = cursor.row + pad, .col = cursor.col });
    }

    /// Each icon's setup, once per generation. The bytes don't move
    /// the cursor, so they can go out between frames on the same
    /// writer; the frame that first carries the cells flushes them
    /// together.
    pub fn sendIcons(e: *Editor) !void {
        const c = e.chrome orelse return;
        try e.sendIcon(c.footer_icon, &e.icon_sent);
        try e.sendIcon(c.footer_detail_icon, &e.detail_icon_sent);
    }

    fn sendIcon(e: *Editor, shown: ?Icon, sent: *?u64) !void {
        const icon = shown orelse {
            sent.* = null;
            return;
        };
        if (icon.setup.len == 0 or sent.* == icon.generation) return;
        try e.w.writeAll(icon.setup);
        sent.* = icon.generation;
    }

    /// Composes the rows that fit the screen, keeping the cursor among
    /// them, and returns where the cursor goes. Drawing more rows than the
    /// screen holds would leave the top of the prompt unreachable, since
    /// the terminal clamps cursor-up at its edge, so the draft's viewport
    /// gives way to the frame, menu and footer; `full` ignores the limit
    /// and drops the chrome, because nothing needs to come back up.
    fn render(e: *Editor, screen: Size, full: bool) !Position {
        return e.renderFrame(screen, full, false);
    }

    fn renderFrame(e: *Editor, screen: Size, full: bool, idle: bool) !Position {
        var snow_drawn = false;
        defer if (!snow_drawn) if (e.snow) |*snow| snow.hide();
        var pet_drawn = false;
        defer if (!pet_drawn) if (e.pet) |*pet| pet.hide();
        e.status_shown = false;
        e.pulse_shown = false;
        const screen_rows = @max(1, screen.rows);
        const cols = screen.usable();
        // Resolve once per frame. Mouse events use the final, displayed origin.
        e.frame_placement = .bottom;
        const panel_rows = screen_rows - @min(4, screen_rows -| 10);
        if (!full) if (e.modal) |modal| if (modal.active(modal.ctx)) {
            e.frame_placement = modal.placement(modal.ctx);
            return modal.render(modal.ctx, &e.frame, .{ .cols = cols, .rows = if (e.overlayFrame()) panel_rows else screen_rows });
        };
        if (!full and e.palette.open) {
            e.frame_placement = e.palette.placement;
            return e.palette.draw(e, cols, if (e.overlayFrame()) panel_rows else screen_rows);
        }
        // The splash takes the top rows only while the composer still
        // has a working screen under it. A short terminal or a draft
        // that needs the room gets the ordinary prompt instead.
        var splash_rows: usize = if (!full and e.splashActive()) e.splash.?.rows(e.splash.?.ctx, cols) else 0;
        if (screen_rows -| splash_rows < 5) splash_rows = 0;
        const body_rows = screen_rows - splash_rows;
        const matches = if (full) 0 else e.menuCount();
        if (matches > 0) e.choice = @min(e.choice, matches - 1);

        // Chrome only when the screen can hold it alongside a menu row, if
        // one is due. Typing `/` on a screen too short for both falls back
        // to the plain prompt rather than hiding the choices it completes.
        var chrome: ?Chrome = null;
        var edge: usize = 0; // one cell of frame, none when plain or borderless
        var footer_rows: usize = 0;
        var queue_rows: usize = 0;
        if (!full) if (e.chrome) |c| {
            const border: usize = if (c.border == .none) 0 else 1;
            const wants_footer = c.footer_left.len > 0 or c.footer_detail.len > 0 or c.footer_right.len > 0 or e.status != null;
            const keep_idle_footer = e.status != null or e.notice != null or responsive.Layout.ofSize(.{ .cols = cols, .rows = screen_rows }).show_idle_footer;
            const footer: usize = if (wants_footer and keep_idle_footer) 1 else 0;
            const menu_need: usize = @intFromBool(matches > 0);
            if (cols -| border * 4 >= 8 and body_rows >= border * 2 + footer + menu_need + 1 and (keep_idle_footer or body_rows >= border * 2 + menu_need + 2)) {
                chrome = c;
                if (c.shell_style) |style| if (std.mem.startsWith(u8, e.text.items, "!")) {
                    chrome.?.border_style = style;
                    chrome.?.footer_left = "Bash mode";
                    chrome.?.footer_icon = null;
                    chrome.?.footer_detail = "";
                    chrome.?.footer_detail_icon = null;
                    chrome.?.footer_note = "";
                };
                if (e.queueing() != null) chrome.?.border_style = c.queue_style.?;
                edge = border;
                footer_rows = footer;
                // Waiting tasks sit above the frame, in what the screen
                // can spare after the draft and the output over it.
                const spare = body_rows - (border * 2 + footer + menu_need + 1);
                if (c.queue_style != null) queue_rows = @min(@min(e.later.items.len, 3), @min(spare, body_rows / 4));
            }
        };
        // A framed row also pads a cell inside each border. The right one
        // is the cursor's, so it never sits on the frame itself.
        const draft_cols = cols - edge * 4;
        const wanted = if (e.prompt.width > 0) e.prompt.width else textWidth(e.prompt.text);
        // A prompt that leaves no room to type isn't worth drawing.
        const indent = if (wanted < draft_cols) wanted else 0;
        const saved_cols = e.layout_cols;
        const saved_indent = e.layout_indent;
        try e.layout(draft_cols, indent);
        if (full) {
            e.layout_cols = saved_cols;
            e.layout_indent = saved_indent;
        }
        const at = e.cursorAt();
        const menu_rows = if (matches == 0) 0 else @min(@min(matches, 5), body_rows - queue_rows - edge * 2 - footer_rows - 1);
        const draft_rows = body_rows - queue_rows - edge * 2 - menu_rows - footer_rows;

        var first: usize = 0;
        var end = e.rows.items.len;
        if (!full and end > draft_rows) {
            if (at.row < e.view_start) e.view_start = at.row;
            if (at.row >= e.view_start + draft_rows) e.view_start = at.row - draft_rows + 1;
            e.view_start = @min(e.view_start, end - draft_rows);
            first = e.view_start;
            end = first + draft_rows;
        } else e.view_start = 0;

        const visible = end - first;
        const composer_rows = edge * 2 + visible + menu_rows + footer_rows;
        // A splash frame spans the screen, with the gap between it and
        // the composer inside the region. Differential presentation
        // then retransmits only the rows the animation changed.
        const body = queue_rows + composer_rows;
        if (!full) e.body_rows = body;
        const sky_ok = idle and edge > 0 and queue_rows == 0 and cols >= 18 and screen_rows >= 7 and e.term.region.anchor != null;
        const snow_ok = sky_ok and e.snow != null;
        // He needs his own rows, and leaves at least as many to read.
        const pet_ok = sky_ok and e.pet != null and screen_rows >= body + pet_effect.rows * 2;
        // Use space the region would already fill with padding. On a full
        // screen let the ledge have two rows, but never hide the draft.
        const spare = @min(screen_rows -| body, @max(if (pet_ok) pet_effect.rows else 2, e.term.region.padding(body)));
        const total = if (splash_rows > 0) screen_rows else body + if (snow_ok) spare else if (pet_ok) pet_effect.rows else 0;
        const top = total - body;
        const whole = try e.frame.begin(.{ .cols = cols, .rows = total });
        const sky = whole.sub(0, 0, cols, top);
        const now = if (splash_rows > 0 or snow_ok or pet_ok) session.milliseconds() else 0;
        if (snow_ok and top > 0) {
            try e.snow.?.draw(sky, screen_rows - total, now);
            snow_drawn = true;
        }
        if (splash_rows > 0) {
            const header = if (e.snow != null) sky else sky.sub(0, 0, cols, splash_rows);
            try e.splash.?.draw(e.splash.?.ctx, header, now);
        }
        if (pet_ok and top >= pet_effect.rows) {
            try e.pet.?.draw(sky, screen_rows - total, now);
            pet_drawn = true;
        }
        // A ball dragged across the title stays under the pointer.
        if (snow_drawn) try e.snow.?.drawBall(sky);
        if (queue_rows > 0) try e.drawQueue(whole.sub(edge * 2, top, cols - edge * 2, queue_rows), chrome.?.queue_style.?);
        const view = whole.sub(0, top + queue_rows, cols, composer_rows);
        const queue_draft = chrome != null and e.queueing() != null;
        const draft = if (chrome) |c| area: {
            const interior = try (Panel{ .border = c.border, .style = c.border_style }).draw(view.sub(0, 0, cols, edge * 2 + visible));
            var titled: usize = 0;
            if (edge > 0 and e.status != null) {
                const status = e.status.?;
                const title = view.sub(2, 0, cols - 4, 1);
                const queue = if (queue_draft and cols >= 36) " Queue · " else " ";
                var lead = try title.text(0, 0, queue, c.border_style);
                if (status.mark) |mark| if (title.cols >= lead + 12) {
                    try mark.drawHeld(title.sub(lead, 0, 2, 1), .{ .cols = 2, .rows = 1 });
                    lead += 2;
                };
                const metrics = textWidth(status.metrics);
                const reserve = if (metrics > 0 and title.cols >= lead + metrics + 10) metrics + 2 else 0;
                const used = try drawPreview(title.sub(lead, 0, title.cols - lead - reserve - 1, 1), status.text[status.spinner_bytes..], .{ .bold = true });
                titled = lead + used;
                if (reserve > 0) {
                    _ = try title.text(titled, 0, "  ", .{});
                    _ = try title.text(titled + 2, 0, status.metrics, c.footer_style);
                    titled += reserve;
                }
                _ = try title.text(titled, 0, " ", .{});
                titled += 1;
                e.status_shown = true;
            } else if (queue_draft and edge > 0) {
                const running = e.accept != null or e.status != null;
                titled = try drawPreview(view.sub(2, 0, cols - 4, 1), if (running) " Queue · runs after this turn " else " Queue · starts right away ", c.border_style);
            }
            if (edge > 0) {
                const project = if (cols > titled + 5) try drawProject(view.sub(titled + 3, 0, cols - titled - 5, 1), c, e.status == null or responsive.Layout.of(cols).show_branch_when_busy) else 0;
                const meter = try drawBottomEdge(view.sub(0, edge + visible, cols, 1), e.context, e.progress, c);
                if (e.status) |status| {
                    pulse(view.sub(0, 0, cols, visible + 2), status.tick, titled, project, meter);
                    e.pulse_shown = true;
                }
            }
            break :area interior.sub(edge, 0, draft_cols, visible);
        } else view.sub(0, 0, cols, visible);
        for (e.rows.items[first..end], first..) |row, i| {
            const y = i - first;
            // The first row may have dropped the gutter for a wide glyph.
            if (i == 0 and row.indent > 0) _ = try draft.text(0, y, e.prompt.text, if (queue_draft) chrome.?.border_style else e.prompt.style);
            // The canvas makes a tab one cell, as the layout counted it.
            _ = try drawRow(draft, row.indent, y, e.text.items[row.start..row.end]);
        }
        if (full) if (e.chrome) |c| {
            for (e.rows.items[first..end], first..) |row, i| {
                if (row.indent > 0) _ = try draft.text(0, i - first, prompt_rail, c.border_style);
            }
        };
        if (chrome) |c| {
            if (e.text.items.len == 0 and c.placeholder.len > 0) {
                _ = try drawPreview(draft.sub(indent, 0, draft_cols - indent, 1), if (queue_draft) "Queue a task…" else c.placeholder, c.placeholder_style);
            }
        }
        // The chevron sits under the prompt, past the frame and its pad.
        if (menu_rows > 0) try e.drawMenu(view.sub(edge * 2, edge * 2 + visible, cols - edge * 2, menu_rows), matches);
        if (footer_rows > 0) {
            const c = chrome.?;
            const footer = view.sub(0, edge * 2 + visible + menu_rows, cols, 1);
            if (e.notice) |notice| {
                e.status_shown = e.status != null;
                try drawStatus(footer, .{ .text = notice }, "", if (e.notice_bad) .{ .fg = .yellow } else .{ .fg = .cyan }, c.footer_style, 28);
            } else if (edge == 0 and e.status != null) {
                const status = e.status.?;
                e.status_shown = true;
                // The spinner and the tool rows carry the colour; a
                // whole sentence of cyan in the footer just glows.
                try drawStatus(footer, status, c.footer_right, .{}, c.footer_style, 28);
            } else if (c.footer_detail.len > 0) {
                try drawFooterDetail(footer, c);
            } else {
                // The icon takes its cells off the left, and what's left
                // keeps the old rules: metrics whole, shortcuts yielding
                // to them, and the left side clipping first.
                var rest = footer;
                if (c.footer_icon) |icon| if (try drawIcon(footer, icon)) |used| {
                    rest = footer.sub(used, 0, footer.cols - used, 1);
                };
                if (c.footer_note.len > 0 or e.status != null) {
                    // A model name can clip further than a command can,
                    // so a paused goal survives a split pane.
                    const note = pickFooterNote(rest.cols, c, 2, @min(12, textWidth(c.footer_left)));
                    try drawStatus(rest, .{ .text = c.footer_left, .metrics = note }, c.footer_right, c.footer_style, c.footer_style, 12);
                } else {
                    // statusBar clips the left side first, so its summary survives.
                    try statusBar(rest, c.footer_left, c.footer_right, c.footer_style);
                }
            }
        }
        return .{ .row = top + queue_rows + edge + at.row - first, .col = edge * 2 + at.col };
    }

    /// The next tasks, one row each; the last row counts what's left over.
    fn drawQueue(e: *const Editor, view: View, style: Style) !void {
        for (0..view.rows) |y| {
            const left = e.later.items.len - y;
            var buf: [48]u8 = undefined;
            if (y + 1 == view.rows and left > 1) {
                _ = try drawPreview(view.sub(0, y, view.cols, 1), std.fmt.bufPrint(&buf, "+{d} {s}queued", .{ left, if (y > 0) "more " else "" }) catch unreachable, style);
                return;
            }
            const used = try drawPreview(view.sub(0, y, view.cols, 1), std.fmt.bufPrint(&buf, "→ {d}  ", .{y + 1}) catch unreachable, style);
            const task = e.later.items[y];
            const line = task[0 .. std.mem.findScalar(u8, task, '\n') orelse task.len];
            const shown = try withImageIcons(e.gpa, line);
            defer e.gpa.free(shown);
            if (view.cols > used) _ = try drawPreview(view.sub(used, y, view.cols - used, 1), shown, .{});
        }
    }

    fn drawMenu(e: *Editor, view: View, matches: usize) !void {
        const passive = e.menuPassive();
        const first = @min(e.choice -| (view.rows - 1), matches - view.rows);
        var name_width: usize = 0;
        for (0..matches) |i| name_width = @max(name_width, textWidth(menuLabel(e.text.items, e.choiceAt(i).text)));
        for (0..view.rows) |y| {
            const i = first + y;
            var item = e.choiceAt(i);
            item.text = menuLabel(e.text.items, item.text);
            try drawChoice(view, y, item, name_width, !passive and i == e.choice);
        }
    }
};

fn menuLabel(text: []const u8, choice_text: []const u8) []const u8 {
    if (std.mem.findScalarLast(u8, text, ' ')) |space| {
        if (std.mem.startsWith(u8, choice_text, text[0 .. space + 1])) return choice_text[space + 1 ..];
    } else if (choice_text.len > text.len and std.mem.startsWith(u8, choice_text, text) and choice_text[text.len] == ' ') {
        return choice_text[text.len + 1 ..];
    }
    return choice_text;
}

fn drawChoice(view: View, y: usize, choice: Choice, name_width: usize, selected: bool) !void {
    const style: Style = if (selected) .{ .fg = .cyan, .bold = true } else .{};
    if (view.cols == 1) {
        _ = try view.text(0, y, if (selected) "›" else " ", style);
        return;
    }
    _ = try view.text(0, y, if (selected) "› " else "  ", style);
    const name_limit = @min(name_width, view.cols - 2);
    _ = try drawPreview(view.sub(2, y, name_limit, 1), choice.text, style);
    const used = 2 + name_limit + 2;
    // Only an unselected description recedes; names stay legible.
    if (view.cols > used) _ = try drawPreview(view.sub(used, y, view.cols - used, 1), choice.description, if (selected) .{} else .{ .dim = true });
}

const CommandPalette = struct {
    placement: Modal.Placement = .top,
    open: bool = false,
    query: TextInput = .{},
    matches: std.ArrayList(Choice) = .empty,
    selected: usize = 0,
    page: usize = 1,

    fn results(p: *const CommandPalette, e: *const Editor) []const Choice {
        return if (p.query.text.items.len == 0) e.choices else p.matches.items;
    }

    fn mouse(p: *CommandPalette, e: *Editor, m: Mouse) void {
        const rows = p.results(e);
        if (m.row == 0 or m.row > p.page or rows.len == 0) return;
        switch (m.button) {
            .left => {
                const index = (p.selected -| (p.page - 1)) + m.row - 1;
                if (index < rows.len) p.selected = index;
            },
            .wheel_up, .wheel_down => _ = navigate(&p.selected, rows.len, p.page, false, .{ .code = if (m.button == .wheel_up) .up else .down }),
            else => {},
        }
    }

    fn handle(p: *CommandPalette, e: *Editor, event: Event) !void {
        if (event == .key) {
            const key = event.key;
            const rows = p.results(e);
            if (key.code == .escape or (key.ctrl and key.char == 'c')) {
                p.open = false;
                return;
            }
            if (key.code == .enter) {
                if (rows.len == 0) return;
                try e.insert(rows[p.selected].text);
                p.open = false;
                return;
            }
            if (navigate(&p.selected, rows.len, p.page, true, key)) return;
        }
        if (!try p.query.handle(e.gpa, event)) return;
        p.selected = 0;
        p.matches.clearRetainingCapacity();
        const query = p.query.text.items;
        if (query.len == 0) return;
        for (e.choices) |choice| {
            if (std.ascii.findIgnoreCase(choice.text, query) != null or
                std.ascii.findIgnoreCase(choice.description, query) != null)
                try p.matches.append(e.gpa, choice);
        }
    }

    fn draw(p: *CommandPalette, e: *Editor, cols: usize, height: usize) !Position {
        const rows = p.results(e);
        const footer: usize = @intFromBool(height >= 4);
        p.page = @min(8, height - 1 - footer, @max(1, rows.len));
        const view = try e.frame.begin(.{ .cols = cols, .rows = 1 + p.page + footer });
        const label = if (cols >= 20) "Commands: " else if (cols >= 4) "> " else "";
        _ = try view.text(0, 0, label, .{ .bold = true, .fg = .cyan });
        const col = try p.query.draw(view.sub(label.len, 0, cols - label.len, 1), .{});
        if (footer != 0) _ = try drawPreview(view.sub(0, 1 + p.page, cols, 1), "↑↓ select   Enter insert   Esc cancel", .{ .dim = true });
        if (p.page != 0) {
            if (rows.len == 0) {
                _ = try drawPreview(view.sub(0, 1, cols, 1), "No matching commands", .{ .dim = true });
            } else {
                const first = p.selected -| (p.page - 1);
                var width: usize = 0;
                for (rows) |row| width = @max(width, textWidth(row.text));
                for (rows[first..][0..p.page], 0..) |row, i|
                    try drawChoice(view, 1 + i, row, width, first + i == p.selected);
            }
        }
        return .{ .row = 0, .col = label.len + col };
    }
};

/// Count only exposed border cells. Otherwise the light disappears behind
/// a long command or a full meter for nearly half a lap on a narrow screen.
fn pulse(view: View, tick: usize, titled: usize, project: usize, meter: Meter) void {
    const w = view.cols - 1;
    const h = view.rows - 1;
    const perimeter = 2 * (w + h);
    const length = perimeter - titled - project - meter.label - meter.filled;
    const lap = 1920 / Status.tick_ms;
    const head = (tick % lap) * length / lap;
    for (0..length / 5) |i| {
        var d = (head + length - i) % length;
        // Map the visible distance back onto the clockwise perimeter.
        if (d >= 2) d += titled;
        if (d >= w - 1 - project) d += project;
        if (d >= w + h + 2) d += meter.label;
        if (d >= 2 * w + h - meter.filled) d += meter.filled;
        const x = if (d < w) d else if (d < w + h) w else 2 * w + h -| d;
        const y = if (d < w) 0 else if (d < w + h) d - w else if (d <= 2 * w + h) h else perimeter - d;
        const style: Style = if (i < length / 20) .{ .fg = .white, .bold = true } else if (i < length / 8) .{ .fg = .cyan, .bold = true } else .{ .fg = .cyan };
        view.paint(x, y, 1, style);
    }
}

/// The project at the right end of `view`, a blank on each side. A path
/// too long for it keeps its end, which is the part that names the project.
fn drawProject(view: View, c: Chrome, show_branch: bool) !usize {
    if (c.project.len == 0 or view.cols < 8) return 0;
    const room = view.cols - 2;
    const separator = " · ";
    var path = c.project;
    var width = textWidth(path);
    const branch = if (show_branch and c.branch.len > 0) textWidth(separator) + textWidth(c.branch) else 0;
    const with_branch = branch > 0 and width + branch <= room;
    const clipped = width > room;
    var i: usize = 0;
    while (width + @intFromBool(clipped) > room) {
        const g = terminal.nextVisible(path, &i) orelse return 0;
        width -= g.width;
    }
    path = path[i..];
    const total = width + @intFromBool(clipped) + (if (with_branch) branch else 0);
    var x = view.cols - total - 2;
    _ = try view.text(x, 0, " ", .{});
    x += 1;
    if (clipped) {
        _ = try view.text(x, 0, "…", c.footer_style);
        x += 1;
    }
    _ = try drawPreview(view.sub(x, 0, width, 1), path, c.footer_style);
    x += width;
    if (with_branch) {
        _ = try view.text(x, 0, separator, c.footer_style);
        x += textWidth(separator);
        _ = try drawPreview(view.sub(x, 0, branch - textWidth(separator), 1), c.branch, c.footer_style);
        x += branch - textWidth(separator);
    }
    _ = try view.text(x, 0, " ", .{});
    return total + 2;
}

const Meter = struct { filled: usize = 0, label: usize = 0 };

/// The frame's bottom edge as a progress line: a heavy run for the
/// finished share, the frame's own dashes for the rest, then the count
/// and percentage set into the right end the way the project sits in the
/// top. The label is outside the track rather than over it, so 100%
/// really reaches the label, and rounded cells never let a started list
/// look untouched or an unfinished one look full. A narrow frame drops
/// the count before it gives up a readable track.
/// The bottom edge carries two readings between its corners. The
/// context fills it first, heavy dashes in the frame's colour, and the
/// frame's own thin dashes are what's left — the whole width is the
/// track, so it reads at any terminal size and costs no row. Rounded
/// cells never let a started context look untouched or one with room
/// left look full. Task progress goes over it in cyan, then the last
/// context cell goes back on as a tick where the task label doesn't
/// sit: a list two thirds done shouldn't swallow a context a third
/// full, and the tick is where that context ends.
fn drawBottomEdge(view: View, context: ?Editor.Fill, tasks: ?Editor.Progress, c: Chrome) !Meter {
    var meter: Meter = .{};
    var style = c.border_style;
    style.bold = true;
    style.dim = false;
    // A heavy frame already draws the thick dash, so its fill goes solid.
    const glyph = if (c.border == .heavy) "█" else "━";
    if (context) |fill| if (fill.total > 0 and fill.used > 0 and view.cols > 2) {
        const track = view.cols - 2;
        const used = @min(fill.used, fill.total);
        var cells: usize = @intFromFloat(@round(@as(f64, @floatFromInt(track)) *
            @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(fill.total))));
        cells = @max(cells, 1);
        if (fill.used < fill.total) cells = @min(cells, track - 1);
        for (0..cells) |i| _ = try view.text(1 + i, 0, glyph, style);
        meter.filled = cells;
    };
    const p = tasks orelse return meter;
    const task_meter = (try drawProgress(view, p, c.border)) orelse return meter;
    const label_x = view.cols - 2 - task_meter.label;
    if (meter.filled > 0 and meter.filled < label_x) {
        _ = try view.text(meter.filled, 0, glyph, style);
    }
    meter.label = task_meter.label;
    meter.filled = @min(label_x - 1, @max(meter.filled, task_meter.filled));
    return meter;
}

fn drawProgress(view: View, p: Editor.Progress, border: Border) !?Meter {
    if (p.total == 0) return null;
    const done = @min(p.done, p.total);
    const percent = (done * 100 + p.total / 2) / p.total;
    var buf: [32]u8 = undefined;
    var label = std.fmt.bufPrint(&buf, " {d}/{d} · {d}% ", .{ done, p.total, percent }) catch return null;
    if (view.cols < textWidth(label) + 7)
        label = std.fmt.bufPrint(&buf, " {d}% ", .{percent}) catch return null;
    if (view.cols < textWidth(label) + 5) return null;
    const label_x = view.cols - 2 - textWidth(label);
    const track = label_x - 1;
    var fill = (track * done + p.total / 2) / p.total;
    if (done > 0) fill = @max(fill, 1);
    if (done < p.total) fill = @min(fill, track - 1);
    const style: Style = .{ .fg = if (done == p.total) .green else .cyan, .bold = true };
    // A heavy frame already draws the thick dash, so its fill goes solid.
    const glyph = if (border == .heavy) "█" else "━";
    for (0..fill) |i| _ = try view.text(1 + i, 0, glyph, style);
    _ = try view.text(label_x, 0, label, .{ .fg = style.fg });
    return .{ .filled = fill, .label = view.cols - 2 - label_x };
}

fn iconWidth(icon: ?Icon) usize {
    var width: usize = 0;
    for ((icon orelse return 0).spans) |span| width += textWidth(span.text);
    return width;
}

/// An icon's cells where the view starts, plus the blank after them.
fn drawIconCells(view: View, icon: Icon) !usize {
    var x: usize = 0;
    for (icon.spans) |span| x += try view.text(x, 0, span.text, span.style);
    return x + 1;
}

/// The icon at the footer's left edge plus a blank, or null where it
/// would leave the text too little room to say anything readable. The
/// text identifies the session either way, so the icon goes first.
fn drawIcon(view: View, icon: Icon) !?usize {
    const width = iconWidth(icon);
    if (width == 0 or view.cols < width + 1 + 20) return null;
    return try drawIconCells(view, icon);
}

/// The footer with a detail: the left icon, the left side, then
/// ` · `, the detail's icon, the detail, and the note, with the
/// right side at the far edge when it can stay. The detail and note
/// keep their cells whole and the left side clips into what's left,
/// since a long name loses less to an ellipsis than a short fact
/// would. The icons are decoration on words that carry the same
/// facts, so they only draw where 20 cells of text survive them and
/// the left side still reads — 12 cells, as in `drawStatus` — and
/// the pair goes together rather than one of them outliving the
/// other. The right side needs that same readable left side beside
/// it. Shorter than that, the note yields only where it can't sit
/// whole beside the detail, and the detail itself clips last.
/// Picks the richest `footer_note` variant allowed by the active width tier
/// that still leaves `readable` cells for the left side. Falls back to the
/// only populated variant when shorter forms aren't supplied.
fn pickFooterNote(cols: usize, c: Chrome, base_cost: usize, readable: usize) []const u8 {
    const tier = responsive.Tier.of(cols);
    const candidates: [3][]const u8 = switch (tier) {
        .wide => .{ c.footer_note, c.footer_note_compact, c.footer_note_minimal },
        .narrow => .{ c.footer_note_compact, c.footer_note_minimal, c.footer_note },
        .tiny => .{ c.footer_note_minimal, c.footer_note_compact, c.footer_note },
    };
    const have_alt = c.footer_note_compact.len > 0 or c.footer_note_minimal.len > 0;
    if (!have_alt) return c.footer_note;
    for (candidates) |cand| {
        if (cand.len == 0) continue;
        if (base_cost + textWidth(cand) + readable <= cols) return cand;
    }
    return "";
}

fn drawFooterDetail(view: View, c: Chrome) !void {
    const left = textWidth(c.footer_left);
    const detail = textWidth(c.footer_detail);
    const readable = @min(12, left);
    const chosen_note = pickFooterNote(view.cols, c, (if (left > 0) @as(usize, 3) else 0) + detail + 2, readable);
    const note = textWidth(chosen_note);
    const shortcuts = textWidth(c.footer_right);
    // The note as a whole, gap included, where the detail leaves it room.
    const note_cost = if (note > 0 and detail + 2 + note <= view.cols) note + 2 else 0;
    const kept = (if (left > 0) @as(usize, 3) else 0) + detail + note_cost; // separator included
    const left_icon = iconWidth(c.footer_icon);
    const detail_icon = iconWidth(c.footer_detail_icon);
    const icons = (if (left_icon > 0) left_icon + 1 else 0) + (if (detail_icon > 0) detail_icon + 1 else 0);
    const show_icons = icons > 0 and view.cols >= icons + 20 and view.cols >= icons + kept + readable;
    const reserved = kept + if (show_icons) icons else 0;
    const keep_right = shortcuts > 0 and view.cols >= reserved + 2 + shortcuts + readable;
    const room = view.cols -| reserved -| (if (keep_right) shortcuts + 2 else 0);

    var x: usize = 0;
    if (show_icons and left_icon > 0) if (c.footer_icon) |icon| {
        x += try drawIconCells(view, icon);
    };
    if (room > 0 and left > 0) {
        x += try drawPreview(view.sub(x, 0, room, 1), c.footer_left, c.footer_style);
        x += try view.text(x, 0, " · ", c.footer_style);
    }
    // No room for the left side means no separator either: the detail
    // doesn't lean on a name that isn't there.
    if (show_icons and detail_icon > 0) if (c.footer_detail_icon) |icon| {
        x += try drawIconCells(view.sub(x, 0, view.cols -| x, 1), icon);
    };
    x += try drawPreview(view.sub(x, 0, view.cols -| x, 1), c.footer_detail, c.footer_style);
    if (note_cost > 0 and x + note_cost <= view.cols)
        _ = try view.text(x + 2, 0, chosen_note, c.footer_style);
    if (keep_right) _ = try drawPreview(view.sub(view.cols - shortcuts, 0, shortcuts, 1), c.footer_right, c.footer_style);
}

/// The phase first, then its metrics whole, then the right side. A long
/// command clips with an ellipsis rather than eating the numbers after
/// it, and on a narrow footer the right side goes before either does.
/// `readable` is what the text needs to stay worth reading beside it: a
/// command wants more of it than a model name does.
fn drawStatus(view: View, status: Status, right: []const u8, text_style: Style, style: Style, readable: usize) !void {
    const line = status.text[0 .. std.mem.findScalar(u8, status.text, '\n') orelse status.text.len];
    const metrics = textWidth(status.metrics);
    const shortcuts = textWidth(right);
    // Room for readable text beside the right side, or no right side.
    const keep_right = shortcuts > 0 and view.cols >= shortcuts + metrics + readable;
    const reserved = (if (metrics > 0) metrics + 2 else 0) + (if (keep_right) shortcuts + 2 else 0);
    const used = try drawPreview(view.sub(0, 0, view.cols -| reserved, 1), line, text_style);
    if (metrics > 0 and used + 2 + metrics <= view.cols)
        _ = try view.text(used + 2, 0, status.metrics, style);
    if (keep_right) _ = try drawPreview(view.sub(view.cols - shortcuts, 0, shortcuts, 1), right, style);
}

fn testEditor(w: *Writer) Editor {
    return .{
        .gpa = std.testing.allocator,
        .w = w,
        .prompt = .{ .text = "> " },
        .term = .{ .gpa = std.testing.allocator, .w = w, .original = undefined, .options = .{}, .region = .init(std.testing.allocator) },
        .frame = Canvas.init(std.testing.allocator),
    };
}

test "Ctrl-V inserts an image marker that Backspace removes whole" {
    const Fake = struct {
        fn paste(ctx: *anyopaque) ImageSource.Result {
            const ok: *bool = @ptrCast(@alignCast(ctx));
            return if (ok.*) .{ .marker = "[Image 0123456789abcdef.png]" } else .{ .problem = "nothing there" };
        }
    };
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    var ok = true;
    e.images = .{ .ctx = &ok, .paste = Fake.paste };
    try setText(&e, "see ");
    _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = 'v', .ctrl = true } });
    try std.testing.expectEqualStrings("see [Image 0123456789abcdef.png]", e.text.items);
    // It shows as an icon, and the cursor crosses it in one step.
    try std.testing.expectEqual(@as(usize, 8), (try e.render(.{ .cols = 20, .rows = 5 }, false)).col);
    try std.testing.expectEqual(@as(usize, 1), e.frame.rows);
    var shown: Writer.Allocating = .init(std.testing.allocator);
    defer shown.deinit();
    try e.frame.write(&shown.writer);
    try std.testing.expectEqual(@as(usize, 2), textWidth(image_icon));
    try std.testing.expect(std.mem.endsWith(u8, shown.written(), "see \u{f03e}")); // trailing blanks trim
    for ([_]bool{ false, true }) |ctrl| {
        _ = try e.applyEvent(.{ .key = .{ .code = .left, .ctrl = ctrl } });
        try std.testing.expectEqual(@as(usize, 4), e.cursor);
        _ = try e.applyEvent(.{ .key = .{ .code = .right, .ctrl = ctrl } });
        try std.testing.expectEqual(e.text.items.len, e.cursor);
    }
    _ = try e.applyEvent(.{ .key = .{ .code = .backspace } });
    try std.testing.expectEqualStrings("see ", e.text.items);
    ok = false;
    _ = try e.applyEvent(.{ .paste = "" });
    try std.testing.expectEqualStrings("nothing there", e.notice.?);
    _ = try e.applyEvent(.{ .key = .{ .code = .left } });
    try std.testing.expect(e.notice == null);
}

test "a secret shows as a lock, whether it's pasted or typed, and deletes whole" {
    const marker = "[Secret API key, hidden; scripts can use $SECRET_7F3A2C]";
    const Fake = struct {
        fn run(_: *anyopaque, gpa: Allocator, text: []const u8) anyerror!?[]u8 {
            if (std.mem.find(u8, text, "hunter2") == null) return null;
            return try std.mem.replaceOwned(u8, gpa, text, "hunter2", marker);
        }
    };
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    var ctx: u8 = 0;
    e.secrets = .{ .ctx = &ctx, .run = Fake.run };
    try setText(&e, "use ");
    _ = try e.applyEvent(.{ .paste = "hunter2" });
    try std.testing.expectEqualStrings("use " ++ marker, e.text.items);
    try std.testing.expect(e.notice != null and !e.notice_bad);
    try std.testing.expectEqual(@as(usize, secret_icon_width), textWidth(secret_icon));
    _ = try e.render(.{ .cols = 60, .rows = 5 }, false);
    const shown = try frameText(&e);
    defer std.testing.allocator.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "🔒") != null and std.mem.find(u8, shown, "API key") != null and std.mem.find(u8, shown, "SECRET_") == null);
    _ = try e.applyEvent(.{ .key = .{ .code = .left } });
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    _ = try e.applyEvent(.{ .key = .{ .code = .right } });
    _ = try e.applyEvent(.{ .key = .{ .code = .backspace } });
    try std.testing.expectEqualStrings("use ", e.text.items);
    for ("hunter2") |c| _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = c } });
    try std.testing.expectEqual(Editor.Action.submit, (try e.applyEvent(.{ .key = .{ .code = .enter } })).?);
    try std.testing.expectEqualStrings("use " ++ marker, e.text.items);
    for ([_][]const u8{ "[Secret ]", "[Secret x, hidden; scripts can use $SECRET_7f3a2c]", "[Secret x, hidden; scripts can use $HOME]", "[Secret" }) |text|
        try std.testing.expectEqual(0, secretMarker(text));
}

test "Shift-Tab cycles a setting, and the completion menu keeps it while it's up" {
    const Fake = struct {
        steps: i32 = 0,
        fn run(ctx: *anyopaque, back: bool) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.steps += if (back) -1 else 1;
            return "Thinking: high";
        }
    };
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    var fake: Fake = .{};
    e.cycle = .{ .ctx = &fake, .run = Fake.run };
    e.setChoices(&.{ .{ .text = "/model", .description = "" }, .{ .text = "/mode", .description = "" } });
    // A draft with no menu up: the level moves and the text doesn't.
    try setText(&e, "fix the parser");
    _ = try e.applyEvent(.{ .key = .{ .code = .tab, .shift = true } });
    try std.testing.expectEqual(@as(i32, 1), fake.steps);
    try std.testing.expectEqualStrings("fix the parser", e.text.items);
    try std.testing.expectEqualStrings("Thinking: high", e.notice.?);
    _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = 't', .alt = true } });
    _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = 'T', .alt = true } });
    try std.testing.expectEqual(@as(i32, 1), fake.steps);
    // With completions showing, Shift-Tab still moves the choice, and
    // Alt-T is the way to reach the level without dismissing them.
    try setText(&e, "/mo");
    _ = try e.applyEvent(.{ .key = .{ .code = .tab, .shift = true } });
    try std.testing.expectEqual(@as(i32, 1), fake.steps);
    try std.testing.expectEqual(@as(usize, 1), e.choice);
    _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = 't', .alt = true } });
    try std.testing.expectEqual(@as(i32, 2), fake.steps);
}

/// Drive the real decoder and key handling, one byte at a time.
fn feed(e: *Editor, bytes: []const u8) !Editor.Action {
    var action: Editor.Action = .none;
    for (bytes) |b| if (try e.term.decoder.feed(e.gpa, b)) |event| switch (event) {
        .key => |key| action = try e.handleKey(key),
        .paste => |text| try e.insert(text),
        else => {},
    };
    return action;
}

fn setText(e: *Editor, text: []const u8) !void {
    e.text.clearRetainingCapacity();
    try e.text.appendSlice(e.gpa, text);
    e.cursor = text.len;
    e.view_start = 0;
    e.choice = 0;
    e.menu_navigated = false;
    e.menu_dismissed = false;
}

fn expectCursor(e: *Editor, at: usize, row: usize, col: usize) !void {
    e.cursor = at;
    try std.testing.expectEqual(row, e.cursorAt().row);
    try std.testing.expectEqual(col, e.cursorAt().col);
}

fn frameText(e: *Editor) ![]u8 {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try e.frame.write(&out.writer);
    return std.testing.allocator.dupe(u8, out.written());
}

test "transcript wheel bursts stop before reversals, keys and split reports" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    const up = "\x1b[<64;5;8M";
    const down = "\x1b[<65;5;8M";
    const input = up ++ up ++ down ++ down ++ "x\x1b[<64;";
    const first: Mouse = .{ .action = .press, .button = .wheel_up, .col = 4, .row = 7 };
    var moved = first;
    moved.row += 1;
    @memcpy(e.term.bytes[0..input.len], input);
    e.term.tail = input.len;
    // The first press has already been decoded by the caller.
    try std.testing.expectEqual(1, (try e.wheelBurst(moved)).up);
    try std.testing.expectEqual(3, (try e.wheelBurst(first)).up);
    try std.testing.expectEqual(2 * up.len, e.term.head);
    e.term.head += down.len;
    try std.testing.expectEqual(2, (try e.wheelBurst(.{ .action = .press, .button = .wheel_down, .col = 4, .row = 7 })).down);
    try std.testing.expectEqualStrings("x\x1b[<64;", e.term.bytes[e.term.head..e.term.tail]);
    e.term.head += 1;
    try std.testing.expectEqual(1, (try e.wheelBurst(first)).up);
    try std.testing.expectEqualStrings("\x1b[<64;", e.term.bytes[e.term.head..e.term.tail]);
}

test "the pointer reaches permanent rows, and scrolling or dragging lends it back" {
    const testing = std.testing;
    const Fake = struct {
        last: ?Transcript.Pointer = null,
        fn compose(_: *anyopaque, _: Size) anyerror!Transcript.Page {
            return .{ .bytes = "", .rows = 0, .full = false };
        }
        fn prompt(_: *anyopaque, _: []const u8) anyerror!void {}
        fn blank(_: *anyopaque) anyerror!void {}
        fn forget(_: *anyopaque) void {}
        fn pointer(ctx: *anyopaque, _: Size, p: Transcript.Pointer) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = p;
        }
    };
    var buf: [4096]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    var fake: Fake = .{};
    e.transcript = .{ .ctx = &fake, .compose = Fake.compose, .prompt = Fake.prompt, .blank = Fake.blank, .forget = Fake.forget, .pointer = Fake.pointer };
    e.mouse(true);
    try e.term.enableMouse();
    const rows = terminal.size().rows;
    e.term.region.anchorAt(rows, 4);

    // The row touching the composer, then the composer itself.
    _ = try e.applyEvent(.{ .mouse = .{ .button = .none, .action = .motion, .col = 0, .row = rows - 5 } });
    try testing.expectEqual(Transcript.Pointer{ .above = 1, .visible = rows - 4, .hover_col = 0 }, fake.last.?);
    _ = try e.applyEvent(.{ .mouse = .{ .button = .none, .action = .motion, .col = 0, .row = rows - 4 } });
    try testing.expectEqual(null, fake.last.?.above);
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 3, .row = 0 } });
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .release, .col = 4, .row = 0 } });
    try testing.expect(fake.last.?.click and fake.last.?.above.? == rows - 4);
    try testing.expect(fake.last.?.click_col == null);
    for ([_]Mouse.Action{ .press, .release }) |action| {
        _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = action, .ctrl = true, .col = 4, .row = 0 } });
    }
    try testing.expectEqual(@as(?usize, 4), fake.last.?.click_col);

    _ = try e.applyEvent(.{ .mouse = .{ .button = .wheel_up, .action = .press, .col = 0, .row = 0 } });
    try testing.expect(!e.term.mouse_on and fake.last.?.above == null);
    try e.term.enableMouse(); // a turn starting doesn't take it back
    try testing.expect(!e.term.mouse_on);
    try testing.expect((try e.term.mouseWait()).? <= 1000);
    e.term.mouse_due = 0;
    try testing.expect(try e.term.mouseWait() == null and e.term.mouse_on);
    e.term.lendMouse(1000);
    _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = 'x' } });
    try testing.expect(e.term.mouse_on);
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 0, .row = 1 } });
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .motion, .col = 0, .row = 2 } });
    try testing.expect(!e.term.mouse_on);
    try e.term.reclaimMouse();
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 1, .row = 1 } });
    try testing.expect(e.holdingView());
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .motion, .col = 5, .row = 1 } });
    try testing.expect(e.term.mouse_lent and e.holdingView());
    _ = try e.applyEvent(.{ .key = .{ .code = .character, .char = 120 } });
    try testing.expect(!e.holdingView());
}

test "a lost mouse release stops holding the view after press_hold_ms, resize, or mouse off" {
    const testing = std.testing;
    const linux = @import("platform").linux;
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    e.input_fd = fds[0];
    e.mouse(true);

    // Timeout releases a bare press once press_hold_ms elapses.
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 1, .row = 1 } });
    try testing.expect(e.holdingView() and e.pressed == 1);
    try e.pollInput();
    try testing.expect(e.holdingView() and e.pressed == 1);
    e.pressed_at -= press_hold_ms;
    try e.pollInput();
    try testing.expect(!e.holdingView() and e.pressed == null and e.pressed_col == null);

    // Resize clears a stale press whose row coordinates are invalidated.
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 2, .row = 3 } });
    try testing.expect(e.holdingView());
    _ = try e.applyEvent(.{ .resize = .{ .cols = 80, .rows = 24 } });
    try testing.expect(!e.holdingView() and e.pressed == null);

    // Disabling mouse reporting clears a press that can never receive a release.
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 2, .row = 3 } });
    try testing.expect(e.holdingView());
    e.mouse(false);
    try testing.expect(!e.holdingView() and e.pressed == null);

    // An active drag keeps holding and keeps its press anchor.
    e.mouse(true);
    _ = try e.applyEvent(.{ .mouse = .{ .button = .left, .action = .press, .col = 2, .row = 1 } });
    e.selection = try @import("tui/selection.zig").init(testing.allocator, .{ .cols = 10, .rows = 2 }, .{ .row = 1, .col = 2 }, 1, 0, "abc", "def");
    defer e.discardSelection();
    e.pressed_at -= press_hold_ms;
    try e.pollInput();
    try testing.expect(e.holdingView() and e.pressed == 1);
    _ = try e.applyEvent(.{ .resize = .{ .cols = 80, .rows = 24 } });
    try testing.expect(e.holdingView() and e.pressed == 1);
}

test "recalled prompts can move between pooled and large storage" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.remember("first");
    const first = e.history.items[0];
    try e.remember("");
    try e.recall(1);
    try e.text.appendNTimes(e.gpa, 97, 257);
    try e.recall(0);
    try std.testing.expectEqual(257, e.history.items[1].len);
    try e.recall(1);
    e.text.shrinkRetainingCapacity(256);
    try e.recall(0);
    try std.testing.expectEqual(256, e.history.items[1].len);
    try std.testing.expectEqualStrings("first", first);
}

test "history keeps the draft, its cursor, and edits to recalled entries" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.remember("old prompt");
    try e.text.appendSlice(e.gpa, "half typed");
    e.cursor = 4;
    e.at = 1;

    try e.recall(0);
    try std.testing.expectEqualStrings("old prompt", e.text.items);
    try e.insert("!");
    try e.recall(1);
    try std.testing.expectEqualStrings("half typed", e.text.items);
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    try e.recall(0);
    try std.testing.expectEqualStrings("old prompt!", e.text.items);
    // PageUp/PageDown and Alt-</> land on the same two ends.
    try std.testing.expectEqual(Editor.Action.none, try feed(&e, "\x1b[6~"));
    try std.testing.expectEqualStrings("half typed", e.text.items);
}

test "arrows move within a multiline draft before reaching history" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.remember("earlier");
    try e.text.appendSlice(e.gpa, "abcd\nx\nwxyz");
    e.at = 1;
    e.cursor = e.text.items.len; // end of the third line

    _ = try feed(&e, "\x1b[A");
    try std.testing.expectEqual(@as(usize, 6), e.cursor); // clamped to "x"
    _ = try feed(&e, "\x1b[A");
    try std.testing.expectEqual(@as(usize, 1), e.cursor); // same column above
    _ = try feed(&e, "\x1b[A");
    try std.testing.expectEqualStrings("earlier", e.text.items); // now history
    _ = try feed(&e, "\x1b[B");
    try std.testing.expectEqualStrings("abcd\nx\nwxyz", e.text.items);
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
}

test "arrows move across soft-wrapped rows before reaching history" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.remember("earlier");
    try e.remember("later");
    try setText(&e, "aaa bbbbb ccc");
    e.at = e.history.items.len;
    e.cursor = e.text.items.len;

    // Gutter 2 in 9 columns: "aaa " (0..4), "bbbbb " (4..10), "ccc" (10..13).
    try e.layout(9, 2);
    try expectCursor(&e, 13, 2, 5);
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 7, 1, 5);
    _ = try feed(&e, "\x1b[A");
    // Clamped to trailing space before the soft-wrap boundary.
    try expectCursor(&e, 3, 0, 5);
    _ = try feed(&e, "\x1b[A");
    try std.testing.expectEqualStrings("later", e.text.items);
    // Down returns to the draft and steps back through the wrapped rows.
    _ = try feed(&e, "\x1b[B");
    try std.testing.expectEqualStrings("aaa bbbbb ccc", e.text.items);
    try expectCursor(&e, 3, 0, 5);
    _ = try feed(&e, "\x1b[B");
    try expectCursor(&e, 7, 1, 5);
    _ = try feed(&e, "\x1b[B");
    try expectCursor(&e, 13, 2, 5);

    // Ctrl-P/N follow the same visual rows; modified arrows jump to history.
    _ = try feed(&e, "\x10"); // Ctrl-P
    try expectCursor(&e, 7, 1, 5);
    _ = try feed(&e, "\x0e"); // Ctrl-N
    try expectCursor(&e, 13, 2, 5);
    _ = try feed(&e, "\x1b[1;2A"); // Shift-Up
    try std.testing.expectEqualStrings("later", e.text.items);
    _ = try feed(&e, "\x1b[1;2B"); // Shift-Down
    try std.testing.expectEqualStrings("aaa bbbbb ccc", e.text.items);

    // Editing without redrawing still re-wraps before moving vertically.
    try e.insert(" dddd");
    try std.testing.expectEqual(@as(usize, 18), e.cursor);
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 13, 2, 5); // "ccc" ends before soft-wrap at 14

    // Hard newline mixed with soft wrap: "aaaa " / "bbbb" / "cc".
    try setText(&e, "aaaa bbbb\ncc");
    e.cursor = e.text.items.len;
    try e.layout(6, 0);
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 7, 1, 2);
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 2, 0, 2);
    _ = try feed(&e, "\x1b[B");
    try expectCursor(&e, 7, 1, 2);
    _ = try feed(&e, "\x1b[B");
    try expectCursor(&e, 12, 2, 2);

    // Long word broken by cells stays off the soft-wrap boundary going up.
    try setText(&e, "abcdefghij");
    e.cursor = e.text.items.len;
    try e.layout(5, 0);
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 4, 0, 4);
    e.cursor = 8; // "fgh|ij" (row 1, col 3)
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 3, 0, 3);
    _ = try feed(&e, "\x1b[B");
    try expectCursor(&e, 8, 1, 3);

    // Wide glyph row that drops its gutter aligns by rendered column.
    try setText(&e, "a界b");
    e.cursor = e.text.items.len;
    try e.layout(3, 2);
    _ = try feed(&e, "\x1b[A");
    try expectCursor(&e, 0, 0, 2);
    _ = try feed(&e, "\x1b[B");
    try expectCursor(&e, 4, 1, 2);

    // Full scrollback render keeps the framed layout width.
    _ = try e.render(.{ .cols = 20, .rows = 10 }, false);
    try std.testing.expectEqual(@as(usize, 19), e.layout_cols);
    e.chrome = .{};
    _ = try e.render(.{ .cols = 20, .rows = 10 }, false);
    try std.testing.expectEqual(@as(usize, 15), e.layout_cols);
    _ = try e.render(.{ .cols = 20, .rows = 10 }, true);
    try std.testing.expectEqual(@as(usize, 15), e.layout_cols);

    // Recalling a wrapped prompt steps through its rows before older history.
    try e.remember("one two three four");
    try setText(&e, "");
    e.at = e.history.items.len;
    try e.layout(8, 2);
    _ = try feed(&e, "\x1b[A"); // recalls "one two three four" at end
    try std.testing.expectEqualStrings("one two three four", e.text.items);
    // Verify `moveLine` re-lays out on its own after recall without redrawing.
    try std.testing.expectEqual(@as(usize, 18), e.cursor);
    _ = try feed(&e, "\x1b[A");
    const row_after_up = e.cursor;
    try std.testing.expect(row_after_up < 18);
    try std.testing.expectEqualStrings("one two three four", e.text.items);
    try e.layout(8, 2);
    const end_row = e.rows.items.len - 1;
    try std.testing.expect(end_row >= 2);
    try std.testing.expectEqual(end_row - 1, e.cursorAt().row);
    while (e.cursorAt().row > 0) _ = try feed(&e, "\x1b[A");
    _ = try feed(&e, "\x1b[A");
    try std.testing.expectEqualStrings("later", e.text.items);
}

test "left and right cross soft wraps, hidden edge spaces, newlines, glyphs and markers" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();

    // Soft-wrapped rows with gutter: every Right steps strictly forward
    // in (row, col) and every Left reverses the exact same sequence.
    try setText(&e, "aaa bbbbb ccc");
    try e.layout(9, 2);
    e.cursor = 0;
    var positions: [14]usize = undefined;
    var rows: [14]usize = undefined;
    var cols: [14]usize = undefined;
    positions[0] = e.cursor;
    rows[0] = e.cursorAt().row;
    cols[0] = e.cursorAt().col;
    for (1..positions.len) |i| {
        _ = try feed(&e, "\x1b[C");
        positions[i] = e.cursor;
        rows[i] = e.cursorAt().row;
        cols[i] = e.cursorAt().col;
        try std.testing.expect(positions[i] > positions[i - 1]);
        try std.testing.expect(rows[i] > rows[i - 1] or (rows[i] == rows[i - 1] and cols[i] > cols[i - 1]));
    }
    try std.testing.expectEqual(e.text.items.len, e.cursor);
    _ = try feed(&e, "\x1b[C"); // clamped at end
    try std.testing.expectEqual(e.text.items.len, e.cursor);
    var k: usize = positions.len - 1;
    while (k > 0) {
        k -= 1;
        _ = try feed(&e, "\x1b[D");
        try std.testing.expectEqual(positions[k], e.cursor);
        try std.testing.expectEqual(rows[k], e.cursorAt().row);
        try std.testing.expectEqual(cols[k], e.cursorAt().col);
    }
    _ = try feed(&e, "\x1b[D"); // clamped at start
    try std.testing.expectEqual(@as(usize, 0), e.cursor);

    // Hidden space on the exact wrap edge stays navigable both ways.
    try setText(&e, "abcde fgh");
    try e.layout(5, 0);
    e.cursor = 4;
    _ = try feed(&e, "\x1b[C");
    try expectCursor(&e, 5, 0, 5); // before the hidden space
    _ = try feed(&e, "\x1b[C");
    try expectCursor(&e, 6, 1, 0); // start of next row
    _ = try feed(&e, "\x1b[D");
    try expectCursor(&e, 5, 0, 5);
    _ = try feed(&e, "\x1b[D");
    try expectCursor(&e, 4, 0, 4);

    // Hard newline and wide glyph at a wrap point.
    try setText(&e, "ab\ncd");
    try e.layout(10, 0);
    e.cursor = 2;
    _ = try feed(&e, "\x1b[C");
    try expectCursor(&e, 3, 1, 0);
    _ = try feed(&e, "\x1b[D");
    try expectCursor(&e, 2, 0, 2);

    try setText(&e, "abcde界x");
    try e.layout(6, 0);
    e.cursor = 4;
    _ = try feed(&e, "\x1b[C");
    try expectCursor(&e, 5, 1, 0);
    _ = try feed(&e, "\x1b[C");
    try expectCursor(&e, 8, 1, 2);
    _ = try feed(&e, "\x1b[D");
    try expectCursor(&e, 5, 1, 0);
    _ = try feed(&e, "\x1b[D");
    try expectCursor(&e, 4, 0, 4);

    // SS3 and kitty arrows move identically, and word-jump crosses
    // soft wraps and treats image/secret markers as atomic words.
    const img = "[Image 0123456789abcdef.png]";
    const secret = "[Secret API key, hidden; scripts can use $SECRET_7F3A2C]";
    try setText(&e, "a " ++ img ++ " " ++ secret ++ " b");
    e.cursor = 0;
    _ = try feed(&e, "\x1bOC"); // SS3 Right
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
    _ = try feed(&e, "\x1b[57418u"); // kitty Right
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
    _ = try feed(&e, "\x1b[57418u"); // jumps whole image marker
    try std.testing.expectEqual(@as(usize, 2 + img.len), e.cursor);
    _ = try feed(&e, "\x1bOD"); // SS3 Left back over whole image marker
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
    _ = try feed(&e, "\x1b[1;5C"); // Ctrl-Right over image marker
    try std.testing.expectEqual(@as(usize, 2 + img.len), e.cursor);
    _ = try feed(&e, "\x1b[1;5C"); // Ctrl-Right over secret marker
    try std.testing.expectEqual(@as(usize, 3 + img.len + secret.len), e.cursor);
    _ = try feed(&e, "\x1b[1;5D"); // Ctrl-Left back over secret marker
    try std.testing.expectEqual(@as(usize, 3 + img.len), e.cursor);
    _ = try feed(&e, "\x1b[1;5D"); // Ctrl-Left back over image marker
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
}

test "modified arrows and Alt keys work by word" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.text.appendSlice(e.gpa, "one two three");
    e.cursor = e.text.items.len;

    _ = try feed(&e, "\x1b[1;5D"); // Ctrl-Left; the ; used to discard the 1
    try std.testing.expectEqual(@as(usize, 8), e.cursor);
    _ = try feed(&e, "\x1bb"); // Alt-b
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    _ = try feed(&e, "\x1b[3;5~"); // Ctrl-Delete
    try std.testing.expectEqualStrings("one  three", e.text.items);
    _ = try feed(&e, "\x1bd"); // Alt-d
    try std.testing.expectEqualStrings("one ", e.text.items);
    _ = try feed(&e, "\x1b[Z"); // Shift-Tab does nothing, and eats nothing after it
    try std.testing.expectEqualStrings("one ", e.text.items);
}

test "shift-enter inserts a newline while plain kitty enter submits" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.text.appendSlice(e.gpa, "ab");
    e.cursor = 1;
    try std.testing.expectEqual(Editor.Action.none, try feed(&e, "\x1b[13;2u"));
    try std.testing.expectEqualStrings("a\nb", e.text.items);
    try std.testing.expectEqual(Editor.Action.submit, try feed(&e, "\x1b[13u"));
}

test "Ctrl-C taps across a second boundary exit; Ctrl-D does nothing" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    // 2ms apart, but a whole-second clock reads these as 1s apart.
    try std.testing.expect(!e.secondCtrlCAt(999));
    try std.testing.expect(e.secondCtrlCAt(1001));
    e.ctrl_c_at = 0;
    try std.testing.expect(!e.secondCtrlCAt(10_000));
    try std.testing.expectEqual(Editor.Action.cancel, try feed(&e, "\x03"));

    try std.testing.expectEqual(Editor.Action.none, try feed(&e, "\x04"));
    try std.testing.expectEqualStrings("", e.text.items);
    try e.insert("abc");
    e.cursor = 1;
    try std.testing.expectEqual(Editor.Action.none, try feed(&e, "\x04"));
    try std.testing.expectEqualStrings("abc", e.text.items);
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
    e.cursor = e.text.items.len;
    // Bracketed paste reaches the draft sanitized, through the decoder.
    _ = try feed(&e, "\x1b[200~\r\nx\x1b[31m\x1b[201~");
    try std.testing.expectEqualStrings("abc\nx[31m", e.text.items);
}

test "layout wraps narrow screens and places the cursor on the right row" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    try e.text.appendSlice(e.gpa, "abcdef\n界x");

    try e.layout(5, 2); // prompt plus three columns, then a wrap
    try std.testing.expectEqual(@as(usize, 3), e.rows.items.len);
    try std.testing.expectEqual(Editor.Row{ .start = 0, .end = 3, .indent = 2 }, e.rows.items[0]);
    try std.testing.expectEqual(Editor.Row{ .start = 3, .end = 6, .indent = 2 }, e.rows.items[1]);
    try std.testing.expectEqual(Editor.Row{ .start = 7, .end = 11, .indent = 2 }, e.rows.items[2]);

    e.cursor = 3; // a wrap point belongs below, in the prompt's gutter
    try std.testing.expectEqual(@as(usize, 1), e.cursorAt().row);
    try std.testing.expectEqual(@as(usize, 2), e.cursorAt().col);
    e.cursor = 6; // a newline ends its own row
    try std.testing.expectEqual(@as(usize, 1), e.cursorAt().row);
    try std.testing.expectEqual(@as(usize, 5), e.cursorAt().col);
    e.cursor = e.text.items.len; // wide character counted twice
    try std.testing.expectEqual(@as(usize, 2), e.cursorAt().row);
    try std.testing.expectEqual(@as(usize, 5), e.cursorAt().col);

    // Taller than any screen is fine at layout time; draw() windows it.
    e.text.clearRetainingCapacity();
    for (0..100) |_| try e.text.appendSlice(e.gpa, "line\n");
    try e.layout(9, 2);
    try std.testing.expectEqual(@as(usize, 101), e.rows.items.len);
    e.cursor = 0;
    try std.testing.expectEqual(@as(usize, 0), e.cursorAt().row);
}

test "layout moves whole words and keeps every cursor exact" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    const Row = Editor.Row;

    // The second word had started on the first row, so it moves whole
    // and leaves its space (and any leading blanks) trailing above.
    try setText(&e, "aaa bbbbb");
    try e.layout(7, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 4, .indent = 0 }, .{ .start = 4, .end = 9, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 3, 0, 3); // on the trailing space
    try expectCursor(&e, 4, 1, 0); // the wrap point belongs below
    try setText(&e, "  aaa bbb");
    try e.layout(6, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 6, .indent = 0 }, .{ .start = 6, .end = 9, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 2, 0, 2);

    // Wrapped rows share the prompt's gutter, whether a word moved, a
    // long word breaks by cells, or a blank hid on the edge.
    try setText(&e, "aaa bbb");
    try e.layout(7, 2);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 4, .indent = 2 }, .{ .start = 4, .end = 7, .indent = 2 } }, e.rows.items);
    try expectCursor(&e, 3, 0, 5);
    try expectCursor(&e, 4, 1, 2);
    try expectCursor(&e, 7, 1, 5);
    try setText(&e, "aa bbbbbbbbb");
    try e.layout(7, 2);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 3, .indent = 2 }, .{ .start = 3, .end = 8, .indent = 2 }, .{ .start = 8, .end = 12, .indent = 2 } }, e.rows.items);
    try expectCursor(&e, 8, 2, 2);
    try setText(&e, "abcde f");
    try e.layout(7, 2);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 6, .indent = 2 }, .{ .start = 6, .end = 7, .indent = 2 } }, e.rows.items);
    try expectCursor(&e, 5, 0, 7);
    try expectCursor(&e, 6, 1, 2);

    // A prompt leaving one cell can't hold a wide glyph beside it. That
    // row gives up the gutter rather than wrapping forever.
    try setText(&e, "a界b");
    try e.layout(3, 2);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 1, .indent = 2 }, .{ .start = 1, .end = 5, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 1, 1, 0);
    try expectCursor(&e, 4, 1, 2);
    try expectCursor(&e, 5, 1, 3);

    // A word longer than a row starts fresh, then breaks by cells.
    try setText(&e, "aa bbbbbbbbb");
    try e.layout(5, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 3, .indent = 0 }, .{ .start = 3, .end = 8, .indent = 0 }, .{ .start = 8, .end = 12, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 8, 2, 0);

    // One space on the exact edge hides there instead of indenting the
    // next word; blanks beyond that one move down where they stay visible.
    try setText(&e, "abcde fgh");
    try e.layout(5, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 6, .indent = 0 }, .{ .start = 6, .end = 9, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 5, 0, 5); // before the hidden space, on the edge
    try expectCursor(&e, 6, 1, 0);
    try setText(&e, "ab    cd");
    try e.layout(4, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 5, .indent = 0 }, .{ .start = 5, .end = 8, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 4, 0, 4); // the hidden third space
    try expectCursor(&e, 5, 1, 0); // the fourth, moved below
    try expectCursor(&e, 6, 1, 1);

    // A tab is one blank cell, and it breaks a word just like a space.
    try setText(&e, "aa\tbbbbb");
    try e.layout(6, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 3, .indent = 0 }, .{ .start = 3, .end = 8, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 2, 0, 2);
    try expectCursor(&e, 3, 1, 0);

    // Wide glyphs move with their word, or wrap whole when there's no
    // word break; either way no cursor lands inside one.
    try setText(&e, "abcd 界界");
    try e.layout(7, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 5, .indent = 0 }, .{ .start = 5, .end = 11, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 4, 0, 4);
    try expectCursor(&e, 5, 1, 0);
    try expectCursor(&e, 8, 1, 2);
    try expectCursor(&e, 11, 1, 4);
    try setText(&e, "abcde界x");
    try e.layout(6, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 5, .indent = 0 }, .{ .start = 5, .end = 9, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 5, 1, 0);
    try expectCursor(&e, 8, 1, 2);

    // A newline ends its own row, even the empty one a hidden blank left,
    // and the next line takes the prompt's indent again.
    try setText(&e, "abcde \nx");
    try e.layout(5, 0);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 6, .indent = 0 }, .{ .start = 6, .end = 6, .indent = 0 }, .{ .start = 7, .end = 8, .indent = 0 } }, e.rows.items);
    try expectCursor(&e, 5, 0, 5);
    try expectCursor(&e, 6, 1, 0); // on the newline, not past the edge
    try expectCursor(&e, 7, 2, 0);
    try setText(&e, "aa bbb\ncc");
    try e.layout(6, 2);
    try std.testing.expectEqualSlices(Row, &.{ .{ .start = 0, .end = 3, .indent = 2 }, .{ .start = 3, .end = 6, .indent = 2 }, .{ .start = 7, .end = 9, .indent = 2 } }, e.rows.items);
    try expectCursor(&e, 6, 1, 5);
    try expectCursor(&e, 7, 2, 2);
    try expectCursor(&e, 9, 2, 4);
}

test "the frame names the project, dropping the branch then the path's start" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.chrome = .{ .project = "~/dev/orbit", .branch = "main", .border_style = .{}, .footer_style = .{} };
    for ([_]struct { usize, []const u8 }{
        .{ 31, "╭──────── ~/dev/orbit · main ─╮" },
        .{ 21, "╭───── ~/dev/orbit ─╮" },
        .{ 16, "" }, // clipped, checked by shape below
    }) |case| {
        _ = try e.render(.{ .cols = case[0] + 1, .rows = 10 }, false);
        const text = try frameText(&e);
        defer std.testing.allocator.free(text);
        const top = text[0..std.mem.findScalar(u8, text, '\n').?];
        try std.testing.expectEqual(case[0], textWidth(top));
        if (case[0] > 16) {
            try std.testing.expectEqualStrings(case[1], top);
        } else {
            try std.testing.expect(std.mem.find(u8, top, "…") != null);
            try std.testing.expect(std.mem.find(u8, top, "/orbit ─╮") != null);
        }
    }
}

test "the frame's bottom edge carries progress from 0% to 100% at no height" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.chrome = .{ .placeholder = "ask", .border_style = .{}, .footer_style = .{} };
    const screen = Size{ .cols = 21, .rows = 10 }; // 20 usable
    for ([_]struct { ?Editor.Progress, []const u8 }{
        .{ null, "╰──────────────────╯" },
        .{ .{ .done = 0, .total = 3 }, "╰───────\x1b[36m 0/3 · 0% \x1b[0m─╯" },
        .{ .{ .done = 2, .total = 3 }, "╰\x1b[1;36m━━━━\x1b[0m──\x1b[36m 2/3 · 67% \x1b[0m─╯" },
        .{ .{ .done = 3, .total = 3 }, "╰\x1b[1;32m━━━━━\x1b[0m\x1b[32m 3/3 · 100% \x1b[0m─╯" },
    }) |case| {
        e.progress = case[0];
        _ = try e.render(screen, false);
        // The line is the edge itself, so the composer never grows for it.
        try std.testing.expectEqual(@as(usize, 3), e.frame.rows);
        const text = try frameText(&e);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case[1], text[std.mem.findScalarLast(u8, text, '\n').? + 1 ..]);
    }
    // A frame too narrow for the count keeps the percentage, and nine
    // tenths rounded into four cells still leaves one unfilled.
    e.progress = .{ .done = 11, .total = 12 };
    _ = try e.render(.{ .cols = 13, .rows = 10 }, false);
    const narrow = try frameText(&e);
    defer std.testing.allocator.free(narrow);
    try std.testing.expectEqualStrings("╰\x1b[1;36m━━━\x1b[0m─\x1b[36m 92% \x1b[0m─╯", narrow[std.mem.findScalarLast(u8, narrow, '\n').? + 1 ..]);
    // Scrollback keeps the plain submitted prompt, progress and all gone.
    _ = try e.render(screen, true);
    const sent = try frameText(&e);
    defer std.testing.allocator.free(sent);
    try std.testing.expect(std.mem.find(u8, sent, "%") == null);
}

test "chrome frames the draft, with the menu and footer below it" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.chrome = .{ .placeholder = "ask", .footer_left = "model", .footer_right = "help", .border_style = .{}, .footer_style = .{} };
    const screen = Size{ .cols = 21, .rows = 10 }; // 20 usable, 16 to type in

    // A border and a pad cell on each side put the prompt at column 2, and
    // the empty draft's cursor sits on the italic placeholder.
    try std.testing.expectEqual(Position{ .row = 1, .col = 4 }, try e.render(screen, false));
    try std.testing.expectEqual(@as(usize, 20), e.frame.cols);
    try std.testing.expectEqual(@as(usize, 4), e.frame.rows);
    const empty = try frameText(&e);
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings(
        "╭──────────────────╮\n" ++
            "│ > \x1b[3mask\x1b[0m            │\n" ++
            "╰──────────────────╯\n" ++
            "model           help",
        empty,
    );

    // The frame grows with the draft, and typing takes the placeholder away.
    try setText(&e, "one\ntwo\nthree");
    try std.testing.expectEqual(Position{ .row = 3, .col = 9 }, try e.render(screen, false));
    try std.testing.expectEqual(@as(usize, 6), e.frame.rows);
    const grown = try frameText(&e);
    defer std.testing.allocator.free(grown);
    try std.testing.expect(std.mem.find(u8, grown, "ask") == null);

    // A wrapped row keeps the prompt's gutter inside the frame.
    try setText(&e, "aaaaaaaa bbbbbbbb cccc");
    try std.testing.expectEqual(Position{ .row = 2, .col = 17 }, try e.render(screen, false));
    try std.testing.expectEqual(@as(usize, 5), e.frame.rows);
    const wrapped = try frameText(&e);
    defer std.testing.allocator.free(wrapped);
    try std.testing.expect(std.mem.find(u8, wrapped, "│   bbbbbbbb cccc") != null);

    // A row filled to the edge keeps its cursor inside the frame: the
    // trailing space hides, and the blank row below holds the end.
    try setText(&e, "aaaaaaaaaaaaaa ");
    try std.testing.expectEqual(Position{ .row = 2, .col = 4 }, try e.render(screen, false));
    try std.testing.expectEqual(@as(usize, 5), e.frame.rows);
    e.cursor = 14;
    try std.testing.expectEqual(Position{ .row = 1, .col = 18 }, try e.render(screen, false));

    // Choices go under the frame, and the footer stays last.
    e.setChoices(&.{
        .{ .text = "/new", .description = "Start fresh" },
        .{ .text = "/help", .description = "List commands" },
    });
    try setText(&e, "/");
    try std.testing.expectEqual(Position{ .row = 1, .col = 5 }, try e.render(screen, false));
    try std.testing.expectEqual(@as(usize, 6), e.frame.rows);
    const menu = try frameText(&e);
    defer std.testing.allocator.free(menu);
    try std.testing.expect(std.mem.find(u8, menu, "╰").? < std.mem.find(u8, menu, "/new").?);
    try std.testing.expect(std.mem.find(u8, menu, "/new").? < std.mem.find(u8, menu, "model").?);
    // The chevron aligns with the prompt. Only the unselected description
    // is dim; both names, and the selected description, stay legible.
    try std.testing.expect(std.mem.find(u8, menu, "\n  \x1b[1;36m› /new\x1b[0m   Start fr…") != null);
    try std.testing.expect(std.mem.find(u8, menu, "\n    /help  \x1b[2mList com…\x1b[0m") != null);

    // Borderless chrome still gets its placeholder, and an empty footer
    // costs no row. No chrome at all is the plain prompt.
    e.chrome = .{ .placeholder = "ask", .border = .none, .placeholder_style = .{ .fg = .red } };
    try setText(&e, "");
    try std.testing.expectEqual(Position{ .row = 0, .col = 2 }, try e.render(screen, false));
    try std.testing.expectEqual(@as(usize, 1), e.frame.rows);
    const borderless = try frameText(&e);
    defer std.testing.allocator.free(borderless);
    try std.testing.expect(std.mem.find(u8, borderless, "\x1b[31mask\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, borderless, "╭") == null);
    e.chrome = null;
    try std.testing.expectEqual(Position{ .row = 0, .col = 2 }, try e.render(screen, false));
    const plain = try frameText(&e);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings(">", plain); // trailing blanks trim

    // The bare menu keeps column 0, with the same styles as the framed one.
    try setText(&e, "/");
    try std.testing.expectEqual(Position{ .row = 0, .col = 3 }, try e.render(screen, false));
    const bare_menu = try frameText(&e);
    defer std.testing.allocator.free(bare_menu);
    try std.testing.expect(std.mem.find(u8, bare_menu, "\n\x1b[1;36m› /new\x1b[0m   Start fresh") != null);
    try std.testing.expect(std.mem.find(u8, bare_menu, "\n  /help  \x1b[2mList comma…\x1b[0m") != null);
}

test "chrome shrinks the draft to fit, falls back when tiny, and leaves scrollback plain" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.chrome = .{ .placeholder = "ask", .footer_left = "model", .footer_right = "help", .border_style = .{}, .footer_style = .{} };
    const lines = "line\nline\nline\nline\nline\nline\nline\nline\nline\nline\nline\nlast";

    // Twelve draft rows on an eight-row screen: five stay visible inside
    // the frame, around the cursor at either end.
    try setText(&e, lines);
    try std.testing.expectEqual(Position{ .row = 5, .col = 8 }, try e.render(.{ .cols = 21, .rows = 8 }, false));
    try std.testing.expectEqual(@as(usize, 20), e.frame.cols);
    try std.testing.expectEqual(@as(usize, 8), e.frame.rows);
    e.cursor = 0;
    try std.testing.expectEqual(Position{ .row = 1, .col = 4 }, try e.render(.{ .cols = 21, .rows = 8 }, false));
    try std.testing.expectEqual(@as(usize, 8), e.frame.rows);

    // A menu takes its rows from the draft too, never from the footer.
    const long = "/" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaa";
    e.setChoices(&.{
        .{ .text = long ++ "1", .description = "one" },
        .{ .text = long ++ "2", .description = "two" },
        .{ .text = long ++ "3", .description = "three" },
    });
    try setText(&e, long); // five guttered rows, two of them visible
    try std.testing.expectEqual(Position{ .row = 2, .col = 8 }, try e.render(.{ .cols = 21, .rows = 8 }, false));
    try std.testing.expectEqual(@as(usize, 8), e.frame.rows);
    const crowded = try frameText(&e);
    defer std.testing.allocator.free(crowded);
    try std.testing.expect(std.mem.find(u8, crowded, "›") != null);
    try std.testing.expect(std.mem.find(u8, crowded, "help") != null);

    // The footer's left side clips first, so its summary survives.
    e.chrome.?.footer_left = "a very long provider and model name";
    try setText(&e, "");
    _ = try e.render(.{ .cols = 17, .rows = 10 }, false);
    const narrow = try frameText(&e);
    defer std.testing.allocator.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "… help") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "model name") == null);
    e.chrome.?.footer_left = "model";

    // Too narrow to type eight cells in, or too short for the frame, is
    // the plain prompt. Four rows can't frame a menu either, so typing
    // `/` there keeps the choices visible instead of the chrome.
    try std.testing.expectEqual(Position{ .row = 0, .col = 2 }, try e.render(.{ .cols = 10, .rows = 10 }, false));
    try std.testing.expectEqual(@as(usize, 1), e.frame.rows);
    try std.testing.expectEqual(Position{ .row = 0, .col = 2 }, try e.render(.{ .cols = 21, .rows = 3 }, false));
    try std.testing.expectEqual(@as(usize, 1), e.frame.rows);
    // A prompt that would consume the screen gives way entirely, and one
    // leaving a single cell gives way to a wide glyph on its row.
    try setText(&e, "abcd");
    try std.testing.expectEqual(Position{ .row = 1, .col = 2 }, try e.render(.{ .cols = 3, .rows = 10 }, false));
    try std.testing.expectEqual(@as(usize, 2), e.frame.rows);
    try setText(&e, "界");
    try std.testing.expectEqual(Position{ .row = 0, .col = 2 }, try e.render(.{ .cols = 4, .rows = 10 }, false));
    const wide = try frameText(&e);
    defer std.testing.allocator.free(wide);
    try std.testing.expectEqualStrings("界", wide);
    e.setChoices(&.{
        .{ .text = "/new", .description = "Start fresh" },
        .{ .text = "/help", .description = "List commands" },
    });
    try setText(&e, "/");
    try std.testing.expectEqual(Position{ .row = 0, .col = 3 }, try e.render(.{ .cols = 21, .rows = 4 }, false));
    try std.testing.expectEqual(@as(usize, 3), e.frame.rows);
    // One more row frames it again, with the menu clipped to fit.
    try std.testing.expectEqual(Position{ .row = 1, .col = 5 }, try e.render(.{ .cols = 21, .rows = 5 }, false));
    try std.testing.expectEqual(@as(usize, 5), e.frame.rows);

    // Scrollback gets every row of the plain prompt at the capped width,
    // with no frame, menu, placeholder or footer left behind.
    try setText(&e, lines);
    try std.testing.expectEqual(Position{ .row = 11, .col = 6 }, try e.render(.{ .cols = 21, .rows = 8 }, true));
    try std.testing.expectEqual(@as(usize, 20), e.frame.cols);
    try std.testing.expectEqual(@as(usize, 12), e.frame.rows);
    const left = try frameText(&e);
    defer std.testing.allocator.free(left);
    try std.testing.expect(std.mem.find(u8, left, "╭") == null);
    try std.testing.expect(std.mem.find(u8, left, "model") == null);
    try setText(&e, "/");
    _ = try e.render(.{ .cols = 21, .rows = 10 }, true);
    try std.testing.expectEqual(@as(usize, 1), e.frame.rows);
    const submitted = try frameText(&e);
    defer std.testing.allocator.free(submitted);
    try std.testing.expectEqualStrings("▎ /", submitted);
    try setText(&e, "aaaaaaaa bbbbbbbb cccc");
    try std.testing.expectEqual(Position{ .row = 1, .col = 6 }, try e.render(.{ .cols = 21, .rows = 10 }, true));
    const wrapped = try frameText(&e);
    defer std.testing.allocator.free(wrapped);
    // Every row keeps the rail, so a wrapped prompt stays one block
    // without a background behind any of it.
    try std.testing.expectEqualStrings("▎ aaaaaaaa bbbbbbbb\n▎ cccc", wrapped);
}

test "a footer icon sends its setup once and stays during work and yields to Bash and width" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    const cells = "\u{10eeee}\u{305}\u{305}\u{10eeee}\u{305}\u{30d}";
    e.chrome = .{
        .footer_left = "Claude Opus 5.6",
        .footer_icon = .{ .spans = &.{.{ .text = cells, .style = .{ .fg = .{ .rgb = .{ 1, 2, 3 } } } }}, .setup = "SETUP", .generation = 1 },
        .footer_note = "up 1k",
        .footer_right = "help",
        .border_style = .{},
        .footer_style = .{},
        .shell_style = .{ .fg = .red },
    };
    const screen = Size{ .cols = 61, .rows = 10 };

    // The cells carry the image ID as their colour, with the metrics
    // still whole after the name. Composing again resends nothing.
    _ = try e.composeDraft(screen);
    try std.testing.expectEqualStrings("SETUP", out.written());
    const idle = try frameText(&e);
    defer std.testing.allocator.free(idle);
    try std.testing.expect(std.mem.find(u8, idle, "\x1b[38;2;1;2;3m" ++ cells ++ "\x1b[0m Claude Opus 5.6  up 1k") != null);
    try std.testing.expect(std.mem.endsWith(u8, idle, "help"));
    _ = try e.composeDraft(screen);
    try std.testing.expectEqualStrings("SETUP", out.written());

    // Work in progress and Bash mode own the footer outright.
    e.status = .{ .text = "thinking" };
    _ = try e.composeDraft(screen);
    const busy = try frameText(&e);
    defer std.testing.allocator.free(busy);
    try std.testing.expect(std.mem.find(u8, busy, "thinking") != null);
    try std.testing.expect(std.mem.find(u8, busy, cells) != null);
    e.status.?.tick = 16;
    _ = try e.composeDraft(screen);
    const moved = try frameText(&e);
    defer std.testing.allocator.free(moved);
    try std.testing.expect(!std.mem.eql(u8, busy, moved));
    try std.testing.expect(std.mem.find(u8, moved, "Claude Opus 5.6") != null);
    e.status = null;
    try setText(&e, "!ls");
    _ = try e.composeDraft(screen);
    const bash = try frameText(&e);
    defer std.testing.allocator.free(bash);
    try std.testing.expect(std.mem.find(u8, bash, "Bash mode") != null);
    try std.testing.expect(std.mem.find(u8, bash, cells) == null);

    // A narrow footer drops the icon before any text, and a clear —
    // which deletes the terminal's images — earns one resend.
    try setText(&e, "");
    e.chrome.?.footer_note = "";
    _ = try e.composeDraft(.{ .cols = 21, .rows = 10 });
    const narrow = try frameText(&e);
    defer std.testing.allocator.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, cells) == null);
    try std.testing.expect(std.mem.find(u8, narrow, "help") != null);
    try e.clearScreenAt(screen);
    _ = try e.composeDraft(screen);
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "SETUP"));
    e.chrome.?.footer_icon.?.generation = 2;
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "SETUP"));
}

test "a footer detail keeps its icon and words while the name clips, and Bash takes both" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    const logo = "\u{10eeee}\u{305}\u{305}\u{10eeee}\u{305}\u{30d}";
    const body = "\u{10eeee}\u{305}\u{30d}\u{10eeee}\u{305}\u{305}";
    e.chrome = .{
        .footer_left = "Claude Opus 5.6",
        .footer_icon = .{ .spans = &.{.{ .text = logo, .style = .{ .fg = .{ .rgb = .{ 1, 2, 3 } } } }}, .setup = "LOGO;", .generation = 1 },
        .footer_detail = "medium",
        .footer_detail_icon = .{ .spans = &.{.{ .text = body, .style = .{ .fg = .{ .rgb = .{ 4, 5, 6 } } } }}, .setup = "BODY;", .generation = 1 },
        .footer_note = "up 1k",
        .footer_right = "help",
        .border_style = .{},
        .footer_style = .{},
        .shell_style = .{ .fg = .red },
    };
    const screen = Size{ .cols = 61, .rows = 10 };

    // Logo, name, separator, body, level, metrics, then the shortcuts
    // at the far edge. Both setups go out once, however often the
    // draft composes.
    _ = try e.composeDraft(screen);
    _ = try e.composeDraft(screen);
    try std.testing.expectEqualStrings("LOGO;BODY;", out.written());
    const idle = try frameText(&e);
    defer std.testing.allocator.free(idle);
    try std.testing.expect(std.mem.find(u8, idle, "\x1b[38;2;1;2;3m" ++ logo ++ "\x1b[0m Claude Opus 5.6 · " ++
        "\x1b[38;2;4;5;6m" ++ body ++ "\x1b[0m medium  up 1k") != null);
    try std.testing.expect(std.mem.endsWith(u8, idle, "help"));

    // At 30 cells the icons go together and the shortcuts with them,
    // because the detail and note whole would otherwise leave the
    // name unreadable. The name clips; the facts don't.
    _ = try e.composeDraft(.{ .cols = 31, .rows = 10 });
    const narrow = try frameText(&e);
    defer std.testing.allocator.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, logo) == null);
    try std.testing.expect(std.mem.find(u8, narrow, body) == null);
    try std.testing.expect(std.mem.find(u8, narrow, "help") == null);
    try std.testing.expect(std.mem.find(u8, narrow, "Claude Opus 5… · medium  up 1k") != null);

    // Bash mode and a notice own the footer, detail and icons alike.
    try setText(&e, "!ls");
    _ = try e.composeDraft(screen);
    const bash = try frameText(&e);
    defer std.testing.allocator.free(bash);
    try std.testing.expect(std.mem.find(u8, bash, "Bash mode") != null);
    try std.testing.expect(std.mem.find(u8, bash, "medium") == null);
    try std.testing.expect(std.mem.find(u8, bash, logo) == null);
    try std.testing.expect(std.mem.find(u8, bash, body) == null);
    try setText(&e, "");
    e.notice = "nope";
    _ = try e.composeDraft(screen);
    const notice = try frameText(&e);
    defer std.testing.allocator.free(notice);
    try std.testing.expect(std.mem.find(u8, notice, "medium") == null);
    try std.testing.expect(std.mem.find(u8, notice, body) == null);
    e.notice = null;

    // The generations are independent: a new level resends its body
    // alone, and a clear — which deletes both images — earns one
    // resend of each.
    e.chrome.?.footer_detail_icon.?.generation = 2;
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "LOGO;"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "BODY;"));
    try e.clearScreenAt(screen);
    _ = try e.composeDraft(screen);
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "LOGO;"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "BODY;"));

    // Either icon is optional: a provider without a logo still gets
    // its body, and the words stand on their own without one.
    e.chrome.?.footer_icon = null;
    _ = try e.composeDraft(screen);
    const bare = try frameText(&e);
    defer std.testing.allocator.free(bare);
    try std.testing.expect(std.mem.find(u8, bare, "Claude Opus 5.6 · \x1b[38;2;4;5;6m" ++ body ++ "\x1b[0m medium") != null);
    e.chrome.?.footer_detail_icon = null;
    _ = try e.composeDraft(screen);
    const words = try frameText(&e);
    defer std.testing.allocator.free(words);
    try std.testing.expect(std.mem.find(u8, words, "Claude Opus 5.6 · medium  up 1k") != null);
}

test "a footer animation wakes the idle prompt and updates before its setup goes out" {
    const Fake = struct {
        calls: usize = 0,
        at: i64 = 0,
        open: bool = false,
        panel: bool = false,
        panel_draws: usize = 0,

        fn self(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn update(ctx: *anyopaque, chrome: *Chrome, now: i64) anyerror!void {
            const fake = self(ctx);
            fake.calls += 1;
            fake.at = now;
            // A new generation every time, so setup bytes in the output
            // can only mean the update ran before they were sent.
            chrome.footer_detail_icon = .{
                .spans = &.{.{ .text = "@@", .style = .{} }},
                .setup = "FRAME;",
                .generation = fake.calls,
            };
        }
        fn submit(_: *anyopaque, _: []const u8) anyerror!bool {
            return false;
        }
        fn active(ctx: *anyopaque) bool {
            return self(ctx).open;
        }
        fn polling(_: *anyopaque) bool {
            return false;
        }
        fn event(_: *anyopaque, _: Event) anyerror!void {}
        fn render(_: *anyopaque, _: *Canvas, _: Size) anyerror!Position {
            return .{ .row = 0, .col = 0 };
        }
        fn interval(ctx: *anyopaque) i32 {
            return if (self(ctx).panel) 1000 else 0;
        }
        fn panelDraw(ctx: *anyopaque, _: Size) anyerror!void {
            self(ctx).panel_draws += 1;
        }
    };
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    var fake: Fake = .{};
    e.chrome = .{
        .footer_left = "model",
        .footer_detail = "medium",
        .footer_right = "help",
        .border_style = .{},
        .footer_style = .{},
        .shell_style = .{ .fg = .red },
    };
    e.modal = .{ .ctx = &fake, .submit = Fake.submit, .active = Fake.active, .polling = Fake.polling, .event = Fake.event, .render = Fake.render };
    e.idle_panel = .{ .ctx = &fake, .interval = Fake.interval, .draw = Fake.panelDraw };
    const screen = Size{ .cols = 61, .rows = 10 };

    // No animation, no wakeups. The default interval applies once a
    // detail or its icon is there, and only then.
    try std.testing.expectEqual(-1, e.idleInterval());
    e.footer_animation = .{ .ctx = &fake, .update = Fake.update };
    try std.testing.expectEqual(160, e.idleInterval());
    e.chrome.?.footer_detail = "";
    try std.testing.expectEqual(-1, e.idleInterval());
    e.chrome.?.footer_detail_icon = .{ .spans = &.{.{ .text = "@@", .style = .{} }} };
    try std.testing.expectEqual(160, e.idleInterval());
    e.chrome.?.footer_detail = "medium";
    e.chrome.?.footer_detail_icon = null;
    e.footer_animation.?.interval_ms = 0;
    try std.testing.expectEqual(-1, e.idleInterval());
    e.footer_animation.?.interval_ms = 160;

    // Work in progress composes the draft and the idle prompt draws it;
    // both run the update first, so each new setup travels with the
    // frame that first carries its cells.
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(fake.at > 0);
    try std.testing.expectEqualStrings("FRAME;", out.written());
    const composed = try frameText(&e);
    defer std.testing.allocator.free(composed);
    try std.testing.expect(std.mem.find(u8, composed, "@@ medium") != null);
    out.clearRetainingCapacity();
    try e.draw(false);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(std.mem.find(u8, out.written(), "FRAME;") != null);

    // A modal and a reported focus loss pause both the timer and the
    // updates; focus nobody reported doesn't.
    fake.open = true;
    try std.testing.expectEqual(-1, e.idleInterval());
    _ = try e.composeDraft(screen);
    try e.draw(false);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    fake.open = false;
    e.palette.open = true;
    try std.testing.expectEqual(-1, e.idleInterval());
    e.palette.open = false;
    e.browsing = true;
    try std.testing.expectEqual(-1, e.idleInterval());
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    e.browsing = false;
    e.term.focused = false;
    try std.testing.expectEqual(-1, e.idleInterval());
    _ = try e.composeDraft(screen);
    try e.draw(false);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    e.term.focused = null;
    try std.testing.expectEqual(160, e.idleInterval());

    // So do the footers that replace the detail, and the panel that
    // replaces the composer at the idle prompt — though a draft
    // composed under output still shows the footer, panel or not.
    e.notice = "nope";
    try std.testing.expectEqual(-1, e.idleInterval());
    _ = try e.composeDraft(screen);
    e.notice = null;
    try setText(&e, "!ls");
    try std.testing.expectEqual(-1, e.idleInterval());
    _ = try e.composeDraft(screen);
    try setText(&e, "");
    fake.panel = true;
    try std.testing.expectEqual(1000, e.idleInterval());
    try e.draw(false);
    try std.testing.expectEqual(@as(usize, 1), fake.panel_draws);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    _ = try e.composeDraft(screen);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    fake.panel = false;
    e.footer_animation.?.interval_ms = 40;
    try std.testing.expectEqual(40, e.idleInterval());
}

test "the context fills the frame's bottom edge and keeps its tick under tasks" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.chrome = .{ .border_style = .{ .fg = .magenta }, .footer_style = .{} };
    const screen = Size{ .cols = 41, .rows = 10 }; // 40 usable, 38 to fill

    // No limit known is a plain edge. A third full is heavy dashes in
    // the frame's colour, with no label and no row spent on it.
    _ = try e.render(screen, false);
    const plain = try frameText(&e);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "━") == null);
    e.context = .{ .used = 68_000, .total = 200_000 };
    _ = try e.render(screen, false);
    try std.testing.expectEqual(@as(usize, 3), e.frame.rows);
    const idle = try frameText(&e);
    defer std.testing.allocator.free(idle);
    const edge = idle[std.mem.findScalarLast(u8, idle, '\n').? + 1 ..];
    try std.testing.expectEqual(@as(usize, 13), std.mem.count(u8, edge, "━"));
    try std.testing.expect(std.mem.find(u8, edge, "\x1b[1;35m") != null);
    try std.testing.expect(std.mem.find(u8, edge, "%") == null);

    // Anything present shows a cell, room left never looks full, and
    // an estimate past the limit simply fills the edge.
    for ([_]struct { Editor.Fill, usize }{
        .{ .{ .used = 500, .total = 200_000 }, 1 },
        .{ .{ .used = 199_900, .total = 200_000 }, 37 },
        .{ .{ .used = 250_000, .total = 200_000 }, 38 },
    }) |case| {
        e.context = case[0];
        _ = try e.render(screen, false);
        const text = try frameText(&e);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqual(case[1], std.mem.count(u8, text, "━"));
    }

    // Tasks draw over it in cyan. When they're further along than the
    // context, the context's last cell stays as a frame-coloured tick
    // inside their run; when it isn't, its fill runs on past them.
    e.context = .{ .used = 68_000, .total = 200_000 };
    e.progress = .{ .done = 2, .total = 3 };
    _ = try e.render(screen, false);
    const busy = try frameText(&e);
    defer std.testing.allocator.free(busy);
    try std.testing.expect(std.mem.find(u8, busy, "2/3 · 67%") != null);
    try std.testing.expect(std.mem.find(u8, busy, "\x1b[1;36m") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, busy, "\x1b[1;35m━"));
    e.context = .{ .used = 170_000, .total = 200_000 };
    _ = try e.render(screen, false);
    const fuller = try frameText(&e);
    defer std.testing.allocator.free(fuller);
    try std.testing.expect(std.mem.count(u8, fuller, "━") > std.mem.count(u8, busy, "━"));

    // Scrollback keeps the plain submitted prompt.
    _ = try e.render(screen, true);
    const sent = try frameText(&e);
    defer std.testing.allocator.free(sent);
    try std.testing.expect(std.mem.find(u8, sent, "━") == null);
}

test "the busy pulse stays visible without painting labels or meters" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    // Title 2..22 and project 30..38 on top; fill 1..16 and label
    // 28..38 below. Five of the 29 exposed cells carry the light, at
    // every point of the lap.
    for (0..1920 / Status.tick_ms) |tick| {
        const view = try c.begin(.{ .cols = 40, .rows = 3 });
        _ = try (Panel{ .border = .rounded }).draw(view);
        pulse(view, tick, 20, 8, .{ .filled = 15, .label = 10 });
        var lit: usize = 0;
        for (c.cells.items, 0..) |cell, i| if (cell.style.fg != .default) {
            lit += 1;
            const x = i % 40;
            const y = i / 40;
            try std.testing.expect(!(y == 0 and ((x >= 2 and x < 22) or (x >= 30 and x < 38))));
            try std.testing.expect(!(y == 2 and ((x >= 1 and x < 16) or (x >= 28 and x < 38))));
        };
        try std.testing.expectEqual(@as(usize, 5), lit);
    }
}

test "completion filters spellings and closes on an exact command" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.setChoices(&.{
        .{ .text = "/new", .description = "Start fresh" },
        .{ .text = "/help", .description = "List commands" },
        .{ .text = "./new", .description = "Start fresh" },
    });
    try e.text.appendSlice(e.gpa, "/");
    e.cursor = 1;
    try std.testing.expectEqual(@as(usize, 2), e.menuCount());
    try std.testing.expect(e.moveChoice(false));
    try std.testing.expect(try e.completeChoice());
    try std.testing.expectEqualStrings("/help", e.text.items);
    try std.testing.expectEqual(@as(usize, 0), e.menuCount()); // Enter now submits
    e.remove(0, e.text.items.len);
    try e.insert("/tmp/file");
    try std.testing.expectEqual(@as(usize, 0), e.menuCount());
    try e.remember("same");
    try e.remember("same");
    try std.testing.expectEqual(@as(usize, 1), e.history.items.len);
}

test "nested subcommands show passively on exact command or space without blocking Enter" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    e.setChoices(&.{
        .{ .text = "/autoresearch", .description = "Improve metrics by experiments" },
        .{ .text = "/help", .description = "List commands" },
        .{ .text = "/autoresearch pause", .description = "Wait for the current turn, then pause" },
        .{ .text = "/autoresearch resume", .description = "Continue the paused autoresearch" },
        .{ .text = "/autoresearch clear", .description = "Drop the active autoresearch" },
    });

    // Top-level typing does not list nested subcommands.
    try setText(&e, "/");
    try std.testing.expectEqual(@as(usize, 2), e.menuCount());
    try std.testing.expect(!e.menuPassive());

    // Exact match shows direct subcommands passively, labeled without parent prefix.
    try setText(&e, "/autoresearch");
    try std.testing.expectEqual(@as(usize, 3), e.menuCount());
    try std.testing.expect(e.menuPassive());
    _ = try e.render(.{ .cols = 50, .rows = 8 }, false);
    const exact_frame = try frameText(&e);
    defer std.testing.allocator.free(exact_frame);
    try std.testing.expect(std.mem.find(u8, exact_frame, "  pause   ") != null);
    try std.testing.expect(std.mem.find(u8, exact_frame, "› pause") == null);
    try std.testing.expect(std.mem.find(u8, exact_frame, "/autoresearch pause") == null);
    try std.testing.expectEqual(Editor.Action.submit, (try e.applyEvent(.{ .key = .{ .code = .enter } })).?);

    // Trailing space keeps the passive list open and still lets Enter submit.
    try setText(&e, "/autoresearch ");
    try std.testing.expectEqual(@as(usize, 3), e.menuCount());
    try std.testing.expect(e.menuPassive());
    try std.testing.expectEqual(Editor.Action.submit, (try e.applyEvent(.{ .key = .{ .code = .enter } })).?);

    // First Down highlights index 0 so Enter completes it.
    try std.testing.expect((try e.applyEvent(.{ .key = .{ .code = .down } })) == null);
    try std.testing.expect(!e.menuPassive());
    try std.testing.expectEqual(@as(usize, 0), e.choice);
    try std.testing.expect((try e.applyEvent(.{ .key = .{ .code = .enter } })) == null);
    try std.testing.expectEqualStrings("/autoresearch pause", e.text.items);
    try std.testing.expectEqual(@as(usize, 0), e.menuCount());
    try std.testing.expectEqual(Editor.Action.submit, (try e.applyEvent(.{ .key = .{ .code = .enter } })).?);

    // Tab completes immediately from the passive menu.
    try setText(&e, "/autoresearch");
    try std.testing.expect((try e.applyEvent(.{ .key = .{ .code = .tab } })) == null);
    try std.testing.expectEqualStrings("/autoresearch pause", e.text.items);

    // Typing a subcommand prefix activates filtering and completion; free text closes the menu.
    try setText(&e, "/autoresearch r");
    try std.testing.expectEqual(@as(usize, 1), e.menuCount());
    try std.testing.expect(!e.menuPassive());
    try std.testing.expect((try e.applyEvent(.{ .key = .{ .code = .enter } })) == null);
    try std.testing.expectEqualStrings("/autoresearch resume", e.text.items);

    try setText(&e, "/autoresearch make fast");
    try std.testing.expectEqual(@as(usize, 0), e.menuCount());
    try setText(&e, "/autoresearch clear the warnings");
    try std.testing.expectEqual(@as(usize, 0), e.menuCount());

    // Exact command with no nested subcommands closes the menu.
    try setText(&e, "/help");
    try std.testing.expectEqual(@as(usize, 0), e.menuCount());
}

test "clusters move and clip as terminal cells" {
    var buf: [128]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    const family = "👨‍👩‍👧‍👦";
    try e.text.appendSlice(e.gpa, "e\u{301}" ++ family ++ "🇫🇮1️⃣");
    try std.testing.expectEqual(@as(usize, 7), textWidth(e.text.items));
    e.cursor = e.text.items.len;
    e.cursor = e.before(e.cursor);
    e.cursor = e.before(e.cursor);
    try std.testing.expectEqual(family.len + 3, e.cursor);
    try std.testing.expectEqual(family.len + 3, e.after(3));

    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try preview(&out.writer, "abc\x1b", 3);
    try out.writer.writeByte('|');
    try preview(&out.writer, "界界界", 5);
    try out.writer.writeByte('|');
    try preview(&out.writer, "abcdef", 4);
    try out.writer.writeByte('|');
    try preview(&out.writer, "a\tb\tc", 5); // tabs keep words apart, one cell each
    try std.testing.expectEqualStrings("abc|界界…|abc…|a b c", out.written());
}

test "a region retransmits only changed rows and erases shrinkage" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var region = Region.init(std.testing.allocator);
    defer region.deinit();
    try region.begin().writeAll("same\nold\nmenu");
    try region.present(&out.writer, .{ .row = 1, .col = 3 });
    out.writer.end = 0;
    try region.begin().writeAll("same\nnew");
    try region.present(&out.writer, .{ .row = 1, .col = 3 });
    try std.testing.expect(std.mem.find(u8, out.written(), "same") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b[Knew") != null);
    // EL after a row would erase a full-width row's last pending-wrap cell.
    try std.testing.expect(std.mem.find(u8, out.written(), "new\x1b[K") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b[J") != null);
    out.writer.end = 0;
    try region.begin().writeAll("same\nnew");
    try region.present(&out.writer, .{ .row = 1, .col = 3 });
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "typeahead drafts the next prompt and queues one submit at a time" {
    const linux = @import("platform").linux;
    var buf: [4096]u8 = undefined;
    var w = Writer.fixed(&buf);
    var e = testEditor(&w);
    defer e.freeAllocations();
    var fds: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    e.input_fd = fds[0];

    // The submitted line outlives the draft it came from: a turn runs on
    // the one while typeahead fills the other.
    try setText(&e, "first prompt");
    const line = try e.takeLine();
    try std.testing.expectEqualStrings("", e.text.items);
    var bytes: []const u8 = "next one";
    _ = linux.write(fds[1], bytes.ptr, bytes.len);
    try e.pollInput();
    try std.testing.expectEqualStrings("first prompt", line);
    try std.testing.expectEqualStrings("next one", e.text.items);
    try std.testing.expect(e.queued == null);

    // The drain stops at the queued Enter. What followed it belongs to
    // the prompt after, byte for byte.
    bytes = "\rlater still\r";
    _ = linux.write(fds[1], bytes.ptr, bytes.len);
    try e.pollInput();
    try std.testing.expectEqual(Editor.Action.submit, e.queued.?);
    try std.testing.expectEqualStrings("next one", e.text.items);
    e.queued = null; // what readLine does with it
    try std.testing.expectEqualStrings("next one", try e.takeLine());
    try e.pollInput();
    try std.testing.expectEqualStrings("later still", e.text.items);
    try std.testing.expectEqual(Editor.Action.submit, e.queued.?);
    e.queued = null;
    _ = try e.takeLine();

    // An Enter that completes a command isn't a submit, queued or not.
    e.setChoices(&.{.{ .text = "/help", .description = "List commands" }});
    bytes = "/he\r";
    _ = linux.write(fds[1], bytes.ptr, bytes.len);
    try e.pollInput();
    try std.testing.expectEqualStrings("/help", e.text.items);
    try std.testing.expect(e.queued == null);
    bytes = "\r";
    _ = linux.write(fds[1], bytes.ptr, bytes.len);
    try e.pollInput();
    try std.testing.expectEqual(Editor.Action.submit, e.queued.?);
}

test "an arrow prefix queues a draft for after the turn and shows it" {
    const testing = std.testing;
    const linux = @import("platform").linux;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    e.chrome = .{ .placeholder = "ask", .footer_left = "model", .queue_style = .{ .bold = true } };
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    e.input_fd = fds[0];
    const helpers = struct {
        fn accept(text: []const u8) bool {
            return text[0] != '/';
        }
        fn send(ed: *Editor, fd: posix.fd_t, bytes: []const u8) !void {
            _ = linux.write(fd, bytes.ptr, bytes.len);
            try ed.pollInput();
        }
        fn shows(ed: *Editor, rows: usize, text: []const u8) !bool {
            _ = try ed.render(.{ .cols = 60, .rows = rows }, false);
            var frame: Writer.Allocating = .init(testing.allocator);
            defer frame.deinit();
            try ed.frame.write(&frame.writer);
            return std.mem.find(u8, frame.written(), text) != null;
        }
    };

    // With nothing running it's an ordinary prompt without the arrow.
    try e.insert("-> now");
    try testing.expectEqualStrings("now", e.text.items);
    try testing.expect(try helpers.shows(&e, 24, "Queue · starts right away"));
    // No arrow is left in the composer, typed or drawn.
    try testing.expect(!try helpers.shows(&e, 24, "->"));
    try testing.expect(!try helpers.shows(&e, 24, "→"));
    try testing.expectEqualStrings("now", try e.takeLine());

    e.accept = helpers.accept;
    try helpers.send(&e, fds[1], "-> one");
    try testing.expect(try helpers.shows(&e, 24, "Queue · runs after this turn"));
    // An empty one waits for its task; Right only moves the cursor.
    try helpers.send(&e, fds[1], "\x1b[C\r->\r");
    try testing.expectEqual(@as(usize, 1), e.later.items.len);
    try testing.expectEqualStrings("", e.text.items);
    try testing.expect(e.queue_mode);
    try testing.expect(try helpers.shows(&e, 24, "Queue a task…"));
    // Backspace edits the task first, then leaves the mode.
    try helpers.send(&e, fds[1], " x\x7f");
    try testing.expect(e.queue_mode);
    try helpers.send(&e, fds[1], "\x7f");
    try testing.expect(!e.queue_mode);
    try testing.expect(!try helpers.shows(&e, 24, "Queue ·"));
    // The arrow comes apart a character at a time, and goes back together.
    try testing.expectEqualStrings("-", e.text.items);
    try testing.expect(try helpers.shows(&e, 24, "> -"));
    try helpers.send(&e, fds[1], ">");
    try testing.expect(e.queue_mode);
    try testing.expectEqualStrings("", e.text.items);
    try helpers.send(&e, fds[1], "\x7f\x7f");
    try testing.expectEqualStrings("", e.text.items);
    // Leaving keeps the text, which can go back in.
    try helpers.send(&e, fds[1], "->keep\x1b[H\x7f");
    try testing.expect(!e.queue_mode);
    try testing.expectEqualStrings("-keep", e.text.items);
    try testing.expectEqual(@as(usize, 1), e.cursor);
    try helpers.send(&e, fds[1], "\x7f");
    try testing.expectEqualStrings("keep", e.text.items);
    try helpers.send(&e, fds[1], "->");
    try testing.expect(e.queue_mode);
    try testing.expectEqualStrings("keep", e.text.items);
    try helpers.send(&e, fds[1], "\x1b[3~\x1b[3~\x1b[3~\x1b[3~");
    try testing.expect(e.queue_mode);
    try helpers.send(&e, fds[1], "two\nmore\r->three\r->four\r");
    try testing.expectEqual(@as(usize, 0), e.pending.items.len);
    try testing.expect(try helpers.shows(&e, 24, "→ 1"));
    try testing.expect(try helpers.shows(&e, 24, "one"));
    try testing.expect(try helpers.shows(&e, 24, "+2 more queued"));
    try testing.expect(!try helpers.shows(&e, 4, "one"));
    // The cursor sits in the draft below the list, inside the frame.
    try testing.expectEqual(@as(usize, 4), (try e.render(.{ .cols = 60, .rows = 24 }, false)).row);

    // A command waits as a command, behind the prompts already queued.
    try helpers.send(&e, fds[1], "-> /new\r");
    try testing.expectEqual(Editor.Action.submit, e.queued.?);
    try testing.expectEqualStrings("one", try e.takeLater());
    try testing.expectEqualStrings("/new", e.text.items);
    try testing.expect(e.queue_mode);
    try testing.expect(try e.dropPending());
    try testing.expectEqualStrings("four", e.history.items[e.history.items.len - 1]);
    try testing.expectEqualStrings("/new", try e.takeLine());

    // A side command claimed by `queue_submit` clears the draft without
    // setting `e.queued`, leaving queued prompts and the active turn alone.
    const SideModal = struct {
        claimed: usize = 0,
        fn submit(_: *anyopaque, _: []const u8) anyerror!bool {
            return false;
        }
        fn queueSubmit(ctx: *anyopaque, text: []const u8) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const trimmed = std.mem.trim(u8, text, " \t\n");
            if (std.mem.eql(u8, trimmed, "./usage")) {
                self.claimed += 1;
                return true;
            }
            return false;
        }
        fn active(_: *anyopaque) bool {
            return false;
        }
        fn polling(_: *anyopaque) bool {
            return false;
        }
        fn event(_: *anyopaque, _: Event) anyerror!void {}
        fn render(_: *anyopaque, _: *Canvas, _: Size) anyerror!Position {
            return .{ .row = 0, .col = 0 };
        }
    };
    var side: SideModal = .{};
    e.modal = .{
        .ctx = &side,
        .submit = SideModal.submit,
        .queue_submit = SideModal.queueSubmit,
        .active = SideModal.active,
        .polling = SideModal.polling,
        .event = SideModal.event,
        .render = SideModal.render,
    };
    e.queued = null;
    e.resetDraft();
    try helpers.send(&e, fds[1], "-> first task\r");
    try helpers.send(&e, fds[1], "-> ./usage\r");
    try testing.expectEqual(@as(usize, 1), side.claimed);
    try testing.expect(e.queued == null);
    try testing.expect(!e.queue_mode);
    try testing.expectEqualStrings("", e.text.items);
    try testing.expectEqual(@as(usize, 1), e.later.items.len);
    try testing.expectEqualStrings("first task", e.later.items[0]);
    try helpers.send(&e, fds[1], "-> /new\r");
    try testing.expectEqual(@as(usize, 1), side.claimed);
    try testing.expectEqual(Editor.Action.submit, e.queued.?);
    try testing.expectEqualStrings("/new", e.text.items);
    e.modal = null;
}

fn paletteInput(e: *Editor, bytes: []const u8) !void {
    for (bytes) |byte| if (try e.term.decoder.feed(e.gpa, byte)) |event| {
        try std.testing.expect(try e.applyEvent(event) == null);
    };
}

test "Ctrl-G filters choices and inserts without submitting or replacing a draft" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    try paletteInput(&e, "\x07");
    try testing.expect(!e.modalActive());
    e.setChoices(&.{
        .{ .text = "/model", .description = "Select provider" },
        .{ .text = "/help", .description = "List commands" },
        .{ .text = "/extra", .description = "Plugin model tools" },
    });
    try paletteInput(&e, "\x07MoDeL\x1b[B");
    try testing.expect(e.modalActive());
    _ = try e.render(.{ .cols = 60, .rows = 8 }, false);
    const frame = try frameText(&e);
    defer testing.allocator.free(frame);
    try testing.expect(std.mem.containsAtLeast(u8, frame, 1, "/model"));
    try testing.expect(std.mem.containsAtLeast(u8, frame, 1, "Plugin model tools"));
    try testing.expect(!std.mem.containsAtLeast(u8, frame, 1, "/help"));
    try paletteInput(&e, "\r\x07");
    try testing.expect(!e.modalActive());
    try testing.expectEqualStrings("/extra", e.text.items);
    try testing.expectEqual(e.text.items.len, e.cursor);
    try testing.expectEqual(Editor.Action.submit, (try e.applyEvent(.{ .key = .{ .code = .enter } })).?);
}

test "command palette owns paste and Escape, tolerates tiny frames and choice replacement" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    e.setChoices(&.{.{ .text = "/help", .description = "List commands" }});
    try paletteInput(&e, "\x07\x1b[200~missing\x1b[201~\r");
    try testing.expect(e.modalActive());
    for (1..5) |n| {
        const pos = try e.render(.{ .cols = n, .rows = n }, false);
        try testing.expect(e.frame.rows <= n and pos.col < e.frame.cols);
    }
    _ = try e.applyEvent(.{ .key = .{ .code = .escape } });
    try testing.expect(!e.modalActive());
    try testing.expectEqualStrings("", e.text.items);
    try paletteInput(&e, "\x07");
    try testing.expectEqualStrings("", e.palette.query.text.items);
    try paletteInput(&e, "help");
    e.setChoices(&.{});
    try testing.expect(!e.modalActive());
}

test "a modal behind a queued command can't consume earlier typeahead" {
    const testing = std.testing;
    const linux = @import("platform").linux;
    const Fake = struct {
        open: bool = false,
        seen: [8]u8 = undefined,
        len: usize = 0,
        fn cast(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn submit(_: *anyopaque, _: []const u8) anyerror!bool {
            return false;
        }
        fn active(ctx: *anyopaque) bool {
            return cast(ctx).open;
        }
        fn polling(_: *anyopaque) bool {
            return false;
        }
        fn event(ctx: *anyopaque, ev: Event) anyerror!void {
            const self = cast(ctx);
            if (ev != .key) return;
            if (ev.key.code == .enter) {
                self.seen[self.len] = '\r';
                self.len += 1;
                self.open = false;
            } else if (ev.key.code == .character) {
                self.seen[self.len] = @intCast(ev.key.char);
                self.len += 1;
            }
        }
        fn render(_: *anyopaque, _: *Canvas, _: Size) anyerror!Position {
            return .{ .row = 0, .col = 0 };
        }
    };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    e.input_fd = fds[0];
    var fake: Fake = .{};
    e.modal = .{ .ctx = &fake, .submit = Fake.submit, .active = Fake.active, .polling = Fake.polling, .event = Fake.event, .render = Fake.render };

    // More typeahead than one session buffer: some undecoded behind the
    // queued command, the rest still in the kernel when the modal arrives.
    const first = try testing.allocator.alloc(u8, 3005);
    defer testing.allocator.free(first);
    @memcpy(first[0..5], "/new\r");
    @memset(first[5..], 'a');
    _ = linux.write(fds[1], first.ptr, first.len);
    try e.pollInput();
    try testing.expectEqual(Editor.Action.submit, e.queued.?);
    const second = try testing.allocator.alloc(u8, 3001);
    defer testing.allocator.free(second);
    @memset(second[0..3000], 'b');
    second[3000] = '\r';
    _ = linux.write(fds[1], second.ptr, second.len);

    fake.open = true;
    try e.pollInput();
    try testing.expectEqual(@as(usize, 0), fake.len);
    const answer = "y\rpost";
    _ = linux.write(fds[1], answer.ptr, answer.len);
    try e.pollInput();
    try testing.expectEqualStrings("y\r", fake.seen[0..fake.len]);
    try testing.expectEqualStrings("/new", e.text.items);

    // The queued prompts come back in order, including what followed the
    // modal's own Enter.
    e.queued = null;
    try testing.expectEqualStrings("/new", try e.takeLine());
    try e.pollInput();
    try testing.expectEqual(@as(usize, 6000), e.text.items.len);
    try testing.expectEqual(@as(u8, 'a'), e.text.items[2999]);
    try testing.expectEqual(@as(u8, 'b'), e.text.items[3000]);
    try testing.expectEqual(Editor.Action.submit, e.queued.?);
    e.queued = null;
    _ = try e.takeLine();
    try e.pollInput();
    try testing.expectEqualStrings("post", e.text.items);
}

test "focus reports update the session and reach neither the draft nor a modal" {
    const testing = std.testing;
    const linux = @import("platform").linux;
    const Fake = struct {
        open: bool = false,
        events: usize = 0,
        fn submit(_: *anyopaque, _: []const u8) anyerror!bool {
            return false;
        }
        fn active(ctx: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).open;
        }
        fn polling(_: *anyopaque) bool {
            return false;
        }
        fn event(ctx: *anyopaque, _: Event) anyerror!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).events += 1;
        }
        fn render(_: *anyopaque, _: *Canvas, _: Size) anyerror!Position {
            return .{ .row = 0, .col = 0 };
        }
    };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    e.input_fd = fds[0];
    var fake: Fake = .{};
    e.modal = .{ .ctx = &fake, .submit = Fake.submit, .active = Fake.active, .polling = Fake.polling, .event = Fake.event, .render = Fake.render };
    const type_ = struct {
        fn type_(ed: *Editor, fd: posix.fd_t, bytes: []const u8) !void {
            _ = linux.write(fd, bytes.ptr, bytes.len);
            try ed.pollInput();
        }
    }.type_;

    try testing.expectEqual(null, e.term.focused);
    try type_(&e, fds[1], "a\x1b[Ob");
    try testing.expectEqual(false, e.term.focused.?);
    try testing.expectEqualStrings("ab", e.text.items);
    fake.open = true;
    try type_(&e, fds[1], "\x1b[I");
    try testing.expectEqual(true, e.term.focused.?);
    try testing.expectEqual(@as(usize, 0), fake.events);
    fake.open = false;

    // Behind a queued command nothing is read until a modal needs input.
    // It learns that the user left, and the report isn't replayed over
    // the newer one once the modal closes.
    try type_(&e, fds[1], "\rnext\x1b[O");
    try testing.expectEqual(true, e.term.focused.?);
    fake.open = true;
    try e.pollInput();
    try testing.expectEqual(false, e.term.focused.?);
    try type_(&e, fds[1], "\x1b[I");
    fake.open = false;
    e.queued = null;
    _ = try e.takeLine();
    try e.pollInput();
    try testing.expectEqualStrings("next", e.text.items);
    try testing.expectEqual(true, e.term.focused.?);
    try testing.expectEqual(@as(usize, 0), fake.events);
}

test "the pet and snow keep their timers when the terminal loses focus" {
    const testing = std.testing;
    var w = Writer.fixed(&.{});
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.term.focused = false;
    e.pet = .{};
    try testing.expectEqual(-1, e.idleInterval());
    e.pet.?.field = std.mem.zeroes(@typeInfo(@TypeOf(e.pet.?.field)).optional.child);
    try testing.expect(e.idleInterval() > 0);
    e.pet = null;
    e.snow = .{};
    try testing.expectEqual(-1, e.idleInterval());
    e.snow.?.field = std.mem.zeroes(@typeInfo(@TypeOf(e.snow.?.field)).optional.child);
    try testing.expect(e.idleInterval() > 0);
}

test "focus reporting stays on through output and goes off with the session" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    // Nothing is sent before the terminal is in raw mode.
    try e.term.trackFocus(true);
    try testing.expectEqualStrings("", out.written());
    e.term.paste_on = true;
    try e.term.trackFocus(true);
    try testing.expectEqualStrings("\x1b[?1004h", out.written());
    e.term.focused = false;
    try e.term.trackFocus(false);
    try testing.expect(e.term.focused == null);
    try e.term.trackFocus(true);
    out.clearRetainingCapacity();
    e.term.stop();
    try testing.expectEqualStrings("\x1b[?1004l\x1b[?2004l", out.written());
}

test "a wake left by polled input reaches the caller without another key" {
    var w = Writer.fixed(&.{});
    var e = testEditor(&w);
    defer e.freeAllocations();
    // Without a session, waiting for a key is an error instead of a hang.
    e.term.woken = true;
    try std.testing.expectEqualStrings("", (try e.awaitLine()).?);
    try std.testing.expect(!e.term.woken);
}

test "leaving collapses the padding out of the submitted prompt" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    const rows = terminal.size().rows;
    e.term.region.anchorAt(rows, rows);
    try e.text.appendSlice(testing.allocator, "hello");
    e.cursor = 5;
    try e.draw(false);
    try testing.expectEqual(rows, e.term.region.height);
    try testing.expect(std.mem.startsWith(u8, e.term.region.previous.written(), "\n"));

    try e.leave();
    // The region that settled was the prompt alone, the span lost only
    // that row, and no leading blanks went to scrollback.
    try testing.expectEqual(@as(usize, 1), e.frame.rows);
    try testing.expectEqual(@max(1, rows -| 1), e.term.region.anchor.?.span);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b[J") != null);

    // A prompt taller than the screen still leaves whole, span floored.
    e.resetDraft();
    for (0..rows + 20) |_| try e.text.appendSlice(testing.allocator, "line\n");
    e.cursor = e.text.items.len;
    try e.leave();
    try testing.expect(e.frame.rows > rows);
    try testing.expectEqual(@as(usize, 1), e.term.region.anchor.?.span);
}

test "relative paths complete just the current component and descend on Tab" {
    var w = Writer.fixed(&.{});
    var e = testEditor(&w);
    defer e.freeAllocations();
    e.path_io = std.testing.io;
    try e.insert("look ./sr here");
    e.cursor -= 5;
    try std.testing.expect(try e.completeChoice());
    try std.testing.expectEqualStrings("look ./src/ here", e.text.items);
    try e.insert("../build.zig.z");
    try std.testing.expect(try e.completeChoice());
    try std.testing.expectEqualStrings("look ./src/../build.zig.zon here", e.text.items);
    try std.testing.expectEqual(0, e.menuCount());
}

test "responsive footer note and busy project header adapt across width tiers" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();
    e.chrome = .{
        .project = "~/dev/mcode",
        .branch = "main",
        .footer_left = "GPT-6.3 Astra",
        .footer_detail = "medium",
        .footer_note = "Total ↑50k ↓1.4k · 42.9 tok/s",
        .footer_note_compact = "↑50k ↓1.4k · 42.9 tok/s",
        .footer_note_minimal = "42.9 tok/s",
        .border_style = .{},
        .footer_style = .{},
    };

    // Wide keeps the full note.
    _ = try e.composeDraft(.{ .cols = 80, .rows = 10 });
    const wide = try frameText(&e);
    defer std.testing.allocator.free(wide);
    try std.testing.expect(std.mem.find(u8, wide, "Total ↑50k ↓1.4k · 42.9 tok/s") != null);

    // Narrow drops "Total " before clipping the model name.
    _ = try e.composeDraft(.{ .cols = 52, .rows = 10 });
    const narrow = try frameText(&e);
    defer std.testing.allocator.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "Total ") == null);
    try std.testing.expect(std.mem.find(u8, narrow, "↑50k ↓1.4k · 42.9 tok/s") != null);

    // Busy on a narrow pane drops the branch so status and repo stay legible.
    e.status = .{ .text = "⠋ Waiting for model" };
    defer e.status = null;
    _ = try e.composeDraft(.{ .cols = 52, .rows = 10 });
    const busy = try frameText(&e);
    defer std.testing.allocator.free(busy);
    try std.testing.expect(std.mem.find(u8, busy, "main") == null);
    try std.testing.expect(std.mem.find(u8, busy, "mcode") != null);

    // Tiny steps all the way down to rate only.
    _ = try e.composeDraft(.{ .cols = 36, .rows = 10 });
    const tiny = try frameText(&e);
    defer std.testing.allocator.free(tiny);
    try std.testing.expect(std.mem.find(u8, tiny, "↑50k") == null);
    try std.testing.expect(std.mem.find(u8, tiny, "42.9 tok/s") != null);
}

test "shrinking a recalled tall prompt repaints the transcript on the same draw" {
    const testing = std.testing;
    const screen = terminal.size();
    if (screen.rows < 14) return error.SkipZigTest;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e = testEditor(&out.writer);
    defer e.freeAllocations();

    const ProbeTranscript = struct {
        ed: *Editor,
        calls: usize = 0,
        reserved: usize = 0,
        fn forget(_: *anyopaque) void {}
        fn prompt(_: *anyopaque, _: []const u8) !void {}
        fn blank(_: *anyopaque) !void {}
        fn compose(ctx: *anyopaque, _: Size) !Transcript.Page {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.reserved = self.ed.reservedRows();
            return .{ .bytes = "restored-row\n", .rows = 1, .full = true };
        }
    };
    var probe: ProbeTranscript = .{ .ed = &e };
    e.transcript = .{
        .ctx = &probe,
        .forget = ProbeTranscript.forget,
        .prompt = ProbeTranscript.prompt,
        .blank = ProbeTranscript.blank,
        .compose = ProbeTranscript.compose,
    };

    e.term.region.anchorAt(screen.rows, 2);
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..screen.rows + 5) |_| try big.appendSlice(testing.allocator, "line\n");
    try e.remember(big.items);

    // Up recalls the tall prompt, displacing the transcript off the screen.
    try e.recall(0);
    try e.draw(false);
    try testing.expect(e.term.region.displaced >= @max(8, screen.rows / 4));
    try testing.expectEqual(@as(usize, 0), probe.calls);

    // Down returns to the empty draft; the very same draw must repaint
    // using the shrunk `body_rows`, not the stale tall height.
    out.writer.end = 0;
    try e.recall(e.history.items.len);
    try e.draw(false);
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(@as(usize, 1), probe.reserved);
    try testing.expectEqual(@as(usize, 0), e.term.region.displaced);
    try testing.expect(std.mem.find(u8, out.written(), "restored-row") != null);
}
