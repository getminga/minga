//! Renders the editor widget to PNG files: the boards' editor areas, every caret shape and selection, text the BEAM gave wide, combining, emoji and right-to-left columns, the rows of the protocol's golden fixtures, and every window frame in the conformance corpus. It also runs the widget checks the tests ask for.
//!
//! This is the command behind `scripts/render_gtk_editor_sample`, which gives it a private X server and the software renderer so it needs neither a display nor a GPU. It refuses to run on any other renderer.

mod json;

use std::{
    cell::{Cell, RefCell},
    path::{Path, PathBuf},
    process::ExitCode,
    rc::Rc,
    time::Duration,
};

use gtk::{gdk, glib, graphene, prelude::*};
use gtk4 as gtk;
use minga_gtk::editor::{
    EditorSource, EditorTheme, EditorView, GridSize, WireSource, scenes, source::SelectionKind,
};
use minga_gtk::style::{Rgb, RoleColors, bundled_themes};
use minga_wire::generated::command::{Command, decode_command};
use minga_wire::generated::messages::GuiGutter;
use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::hand::gui_window_content::GuiWindowContent;
use minga_wire::hand::window_rows::{RowEntry, RowEntryList, RowList};
use minga_wire::split_commands;

use json::Json;

const WIDTH: i32 = 640;
const HEIGHT: i32 = 360;

struct Args {
    out_dir: PathBuf,
    check: Option<String>,
}

fn parse_args() -> Result<Args, String> {
    let mut args = Args {
        out_dir: PathBuf::from("."),
        check: None,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--out-dir" => args.out_dir = it.next().ok_or("--out-dir needs a path")?.into(),
            "--check" => {
                args.check = Some(
                    it.next()
                        .ok_or("--check needs cache, theme, a11y or grid")?,
                )
            }
            "--help" => {
                return Err(
                    "usage: editor-sample [--out-dir DIR] [--check cache|theme|a11y|grid|caret|shape|authorship|pinned|pinned-shadow]".into(),
                );
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }
    Ok(args)
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("editor-sample: {message}");
            ExitCode::FAILURE
        }
    }
}

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn roles(id: &str) -> Result<RoleColors, String> {
    bundled_themes()?
        .into_iter()
        .find(|t| t.id == id)
        .map(|t| t.roles)
        .ok_or(format!("no bundled theme {id}"))
}

fn run() -> Result<(), String> {
    let args = parse_args()?;
    gtk::init().map_err(|e| {
        format!("no display to draw on ({e}); run scripts/render_gtk_editor_sample")
    })?;
    // Blink and glide run on the clock; the sample draws still frames, so it holds the caret solid and in place.
    gtk::Settings::default()
        .ok_or("no settings")?
        .set_gtk_cursor_blink(false);
    match args.check.as_deref() {
        Some("cache") => return check_cache(),
        Some("theme") => return check_theme(),
        Some("a11y") => return check_accessible(),
        Some("grid") => return check_grid(),
        Some("caret") => return check_caret(),
        Some("shape") => return check_shape(),
        Some("authorship") => return check_authorship(),
        Some("pinned") => return check_pinned(),
        Some("pinned-shadow") => return check_pinned_shadow(),
        Some(other) => return Err(format!("no check {other}")),
        None => {}
    }
    std::fs::create_dir_all(&args.out_dir).map_err(|e| e.to_string())?;
    let frappe_roles = roles("catppuccin_frappe")?;
    let frappe = EditorTheme::from_roles(&frappe_roles);
    let latte = EditorTheme::from_roles(&roles("catppuccin_latte")?);

    let mut pages: Vec<(String, Page)> = vec![
        ("v41-edit".into(), Page::new(scenes::v41_edit(), &frappe)),
        (
            "v41-edit-latte".into(),
            Page::new(scenes::v41_edit(), &latte),
        ),
        (
            "focus-lost".into(),
            Page::new(scenes::retry_ex(), &frappe).lost(),
        ),
        ("focus-kept".into(), Page::new(scenes::retry_ex(), &frappe)),
        (
            "local-offset".into(),
            Page::new(scenes::v41_edit(), &frappe).offset(25.0),
        ),
        (
            "text".into(),
            Page::new(scenes::text_scene(None, None), &frappe),
        ),
    ];
    for (name, shape) in [("block", 0), ("beam", 1), ("underline", 2)] {
        pages.push((
            format!("caret-{name}"),
            Page::new(scenes::text_scene(Some((2, 7, shape)), None), &frappe),
        ));
    }
    pages.push((
        "caret-hollow".into(),
        Page::new(scenes::text_scene(Some((2, 7, 0)), None), &frappe).lost(),
    ));
    pages.push((
        "caret-past-end".into(),
        Page::new(scenes::text_scene(Some((1, 60, 0)), None), &frappe),
    ));
    for (name, kind) in [
        ("char", SelectionKind::Char),
        ("line", SelectionKind::Line),
        ("block", SelectionKind::Block),
    ] {
        let wire = match kind {
            SelectionKind::Char => 1,
            SelectionKind::Line => 2,
            SelectionKind::Block => 3,
        };
        pages.push((
            format!("selection-{name}"),
            Page::new(
                scenes::text_scene(Some((5, 10, 0)), Some((wire, 2, 9, 5, 10))),
                &frappe,
            ),
        ));
    }
    for (name, content) in golden_windows()? {
        pages.push((
            format!("golden-{name}"),
            Page::new(WireSource::new(content, None, None), &frappe),
        ));
    }
    for (name, frame) in corpus_windows()? {
        let theme = frame.theme.as_ref().map_or_else(
            || frappe.clone(),
            |t| EditorTheme::from_gui_theme(&frappe_roles, t),
        );
        let source = WireSource::new(frame.content, frame.gutter.as_ref(), frame.guides.as_ref());
        pages.push((format!("corpus-{name}"), Page::new(source, &theme)));
    }

    for (name, page) in pages {
        let path = args.out_dir.join(format!("{name}.png"));
        render(&page, &path)?;
        println!("{}", path.display());
    }
    Ok(())
}

struct Page {
    source: Rc<dyn EditorSource>,
    theme: EditorTheme,
    lost_focus: bool,
    offset: f64,
}

impl Page {
    fn new(source: WireSource, theme: &EditorTheme) -> Page {
        Page {
            source: Rc::new(source),
            theme: theme.clone(),
            lost_focus: false,
            offset: 0.0,
        }
    }

    fn lost(mut self) -> Page {
        self.lost_focus = true;
        self
    }

    fn offset(mut self, offset: f64) -> Page {
        self.offset = offset;
        self
    }
}

/// Waits until `widget` is mapped and the frame clock has painted twice since the call, as the style sample does: on GTK's own events, never on a timer. The watchdog only turns a hang into an error.
fn settle(widget: &impl IsA<gtk::Widget>) -> Result<(), String> {
    let context = glib::MainContext::default();
    let expired = Rc::new(Cell::new(false));
    let flag = Rc::clone(&expired);
    let watchdog = glib::timeout_add_local_once(Duration::from_secs(20), move || flag.set(true));
    while !widget.is_mapped() {
        if expired.get() {
            return Err("timed out waiting for the widget to be mapped".into());
        }
        context.iteration(true);
    }
    let clock = widget
        .frame_clock()
        .ok_or("the widget has no frame clock")?;
    let paints = Rc::new(Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    while paints.get() < 2 {
        if expired.get() {
            return Err("timed out waiting for the frame clock to paint".into());
        }
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }
    clock.disconnect(handler);
    while context.iteration(false) {}
    if !expired.get() {
        watchdog.remove();
    }
    Ok(())
}

/// A window holding one editor view, shown and settled.
fn window_with(view: &EditorView, width: i32, height: i32) -> Result<gtk::Window, String> {
    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(width, height);
    view.set_size_request(width, height);
    window.set_child(Some(view));
    window.present();
    settle(&window)?;
    let renderer = window
        .native()
        .and_then(|n| n.renderer())
        .ok_or("the window has no renderer")?;
    if !renderer.type_().name().contains("Cairo") {
        return Err(format!(
            "the renderer is {}, not the software one; set GSK_RENDERER=cairo (scripts/render_gtk_editor_sample does)",
            renderer.type_().name()
        ));
    }
    Ok(window)
}

fn set_focus(view: &EditorView, lost: bool) {
    // Under a bare X server nothing focuses a window, so state the focus the page shows.
    if lost {
        view.unset_state_flags(gtk::StateFlags::FOCUSED);
        view.set_state_flags(gtk::StateFlags::BACKDROP, false);
    } else {
        view.unset_state_flags(gtk::StateFlags::BACKDROP);
        view.set_state_flags(gtk::StateFlags::FOCUSED, false);
    }
}

fn render(page: &Page, path: &Path) -> Result<(), String> {
    render_texture(page)?
        .0
        .save_to_png(path)
        .map_err(|e| e.to_string())
}

/// Draws `page` and returns the picture with the view's cell grid.
fn render_texture(page: &Page) -> Result<(gdk::Texture, minga_gtk::editor::CellMetrics), String> {
    let view = EditorView::new();
    view.set_caret_blink(false);
    view.set_theme(page.theme.clone());
    view.set_source(Rc::clone(&page.source));
    let window = window_with(&view, WIDTH, HEIGHT)?;
    set_focus(&view, page.lost_focus);
    view.set_local_offset(page.offset);
    settle(&window)?;
    let renderer = window
        .native()
        .and_then(|n| n.renderer())
        .ok_or("no renderer")?;
    // The picture is in device pixels, so a scale-2 run shows what a scale-2 screen would.
    let scale = view.scale_factor().max(1) as f32;
    let snapshot = gtk::Snapshot::new();
    snapshot.scale(scale, scale);
    gtk::WidgetPaintable::new(Some(&view)).snapshot(&snapshot, f64::from(WIDTH), f64::from(HEIGHT));
    let node = snapshot.to_node().ok_or("nothing was drawn")?;
    let bounds = graphene::Rect::new(0.0, 0.0, WIDTH as f32 * scale, HEIGHT as f32 * scale);
    let texture = renderer.render_texture(node, Some(&bounds));
    let metrics = view.cell_metrics().ok_or("no metrics")?;
    window.destroy();
    Ok((texture, metrics))
}

/// The colour of one pixel of `texture`.
fn pixel(texture: &gdk::Texture, x: f64, y: f64) -> Rgb {
    let stride = texture.width() as usize * 4;
    let mut data = vec![0u8; stride * texture.height() as usize];
    texture.download(&mut data, stride);
    // The download is premultiplied BGRA on little-endian; every page is opaque.
    let at = y as usize * stride + x as usize * 4;
    Rgb(data[at + 2], data[at + 1], data[at])
}

fn distance(a: Rgb, b: Rgb) -> i32 {
    (i32::from(a.0) - i32::from(b.0)).abs()
        + (i32::from(a.1) - i32::from(b.1)).abs()
        + (i32::from(a.2) - i32::from(b.2)).abs()
}

/// The full rows of an entry list; refs name rows a frontend already holds, which a fixture alone does not have.
fn full_rows(list: RowEntryList) -> RowList {
    RowList {
        rows: list
            .entries
            .into_iter()
            .filter_map(|e| match e {
                RowEntry::Full(row) => Some(row),
                RowEntry::Ref { .. } => None,
            })
            .collect(),
        buffer: list.buffer,
    }
}

/// A window command as `gui_window_content`, with the rows it carries whole.
fn as_content(command: Command) -> Option<GuiWindowContent> {
    use minga_wire::generated::messages::GuiWindowContentHeader as Header;
    match command {
        Command::GuiWindowContent(content) => Some(content),
        Command::GuiWindowViewportDelta(delta) => Some(GuiWindowContent {
            header: delta.header.map(|h| Header {
                window_id: h.window_id,
                flags: h.flags,
                cursor_row: h.cursor_row,
                cursor_col: h.cursor_col,
                cursor_shape: h.cursor_shape,
                scroll_left: h.scroll_left,
                content_epoch: h.content_epoch,
            }),
            rows: delta.rows.map(full_rows),
            sections: delta.sections,
        }),
        Command::GuiWindowRowsDelta(delta) => Some(GuiWindowContent {
            header: delta.header.map(|h| Header {
                window_id: h.window_id,
                flags: h.flags,
                cursor_row: h.cursor_row,
                cursor_col: h.cursor_col,
                cursor_shape: h.cursor_shape,
                scroll_left: h.scroll_left,
                content_epoch: h.content_epoch,
            }),
            rows: delta.rows.map(full_rows).or_else(|| {
                delta.row_splices.map(|s| {
                    full_rows(RowEntryList {
                        buffer: s.buffer,
                        entries: s.entries,
                    })
                })
            }),
            sections: delta.sections,
        }),
        _ => None,
    }
}

/// The window commands of `test/fixtures/protocol_golden/beam_to_frontend.json`, by fixture name.
fn golden_windows() -> Result<Vec<(String, GuiWindowContent)>, String> {
    let path = repo_root().join("test/fixtures/protocol_golden/beam_to_frontend.json");
    let text = std::fs::read_to_string(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    let fixtures = json::parse(&text)?;
    let mut out = Vec::new();
    for fixture in fixtures.as_array().ok_or("fixtures are not a list")? {
        let (Some(name), Some(payload)) = (
            fixture.get("name").and_then(Json::as_str),
            fixture.get("payload").and_then(Json::as_str),
        ) else {
            continue;
        };
        if !(name.starts_with("gui_window_content.")
            || name.starts_with("gui_window_viewport_delta.")
            || name.starts_with("gui_window_rows_delta."))
        {
            continue;
        }
        let bytes = json::base64(payload)?;
        let (command, _) = decode_command(&bytes, 0).map_err(|e| format!("{name}: {e:?}"))?;
        if let Some(content) = as_content(command) {
            out.push((name.replace('.', "-"), content));
        }
    }
    Ok(out)
}

struct CorpusWindow {
    content: GuiWindowContent,
    gutter: Option<GuiGutter>,
    guides: Option<GuiIndentGuides>,
    theme: Option<GuiTheme>,
}

/// Every `gui_window_content` with rows in the conformance corpus, with the gutter, guides and theme its packet sent alongside.
fn corpus_windows() -> Result<Vec<(String, CorpusWindow)>, String> {
    let root = repo_root().join("test/conformance/corpus");
    let mut files = Vec::new();
    for family in std::fs::read_dir(&root).map_err(|e| format!("{}: {e}", root.display()))? {
        let family = family.map_err(|e| e.to_string())?.path();
        if family.is_dir() {
            for file in std::fs::read_dir(&family).map_err(|e| e.to_string())? {
                let file = file.map_err(|e| e.to_string())?.path();
                if file.extension().is_some_and(|x| x == "json") {
                    files.push(file);
                }
            }
        }
    }
    files.sort();
    let mut out = Vec::new();
    for file in files {
        let transcript = json::parse(&std::fs::read_to_string(&file).map_err(|e| e.to_string())?)?;
        let stem = file
            .strip_prefix(&root)
            .map_err(|e| e.to_string())?
            .with_extension("")
            .display()
            .to_string()
            .replace('/', "-");
        let steps = transcript
            .get("steps")
            .and_then(Json::as_array)
            .unwrap_or(&[]);
        for (index, step) in steps.iter().enumerate() {
            let kind = step.get("kind").and_then(Json::as_str).unwrap_or("");
            let Some(payload) = step.get("payload_base64").and_then(Json::as_str) else {
                continue;
            };
            if !["frame", "framed", "transcript_frame"].contains(&kind) {
                continue;
            }
            let packet = json::base64(payload)?;
            let spans =
                split_commands(&packet).map_err(|e| format!("{stem} step {index}: {e:?}"))?;
            let (mut windows, mut gutters, mut guides, mut theme) =
                (Vec::new(), Vec::new(), Vec::new(), None);
            for span in spans {
                match decode_command(&packet, span.start) {
                    Ok((Command::GuiWindowContent(c), _)) => windows.push(c),
                    Ok((Command::GuiGutter(g), _)) => gutters.push(g),
                    Ok((Command::GuiIndentGuides(g), _)) => guides.push(g),
                    Ok((Command::GuiTheme(t), _)) => theme = Some(t),
                    _ => {}
                }
            }
            for content in windows {
                if content.rows.as_ref().is_none_or(|r| r.rows.is_empty()) {
                    continue;
                }
                let id = content.header.as_ref().map_or(0, |h| h.window_id);
                let n = out.len();
                out.push((
                    format!("{stem}-{index}-w{id}-{n}"),
                    CorpusWindow {
                        gutter: gutters
                            .iter()
                            .find(|g| g.window.as_ref().is_some_and(|w| w.window_id == id))
                            .cloned(),
                        guides: guides.iter().find(|g| g.window_id == id).cloned(),
                        theme: theme.clone(),
                        content,
                    },
                ));
            }
        }
    }
    Ok(out)
}

/// Criterion 7: in a window onto 100,000 rows, changing one row builds one row node, and scrolling by a row builds only the row that scrolls in.
fn check_cache() -> Result<(), String> {
    let rows = scenes::large_file(100_000);
    let view = EditorView::new();
    view.set_caret_blink(false);
    view.set_caret_animation(false);
    view.set_source(Rc::new(scenes::large_source(&rows, 50_000, (50_010, 4))));
    let window = window_with(&view, WIDTH, HEIGHT)?;
    let shown = view.presented_rows();
    let (nodes, shapes) = view.build_counts();
    if nodes as usize != shown.len() {
        return Err(format!(
            "the first frame built {nodes} nodes for {} rows",
            shown.len()
        ));
    }

    let mut edited = rows.clone();
    edited[50_010] = scenes::typed(&rows, 50_010, 4, 'x');
    view.set_source(Rc::new(scenes::large_source(&edited, 50_000, (50_010, 5))));
    settle(&window)?;
    let (n, s) = view.build_counts();
    if (n - nodes, s - shapes) != (1, 1) {
        return Err(format!(
            "one changed row built {} nodes and {} shapes",
            n - nodes,
            s - shapes
        ));
    }
    println!("one changed row of {} built 1 node", edited.len());

    let pitch = view.cell_metrics().ok_or("no metrics")?.pitch;
    let (nodes, _) = view.build_counts();
    view.set_source(Rc::new(scenes::large_source(&edited, 50_001, (50_010, 5))));
    settle(&window)?;
    let (after, _) = view.build_counts();
    let fit = (f64::from(HEIGHT) / pitch).ceil() as u64;
    if after - nodes > 2 {
        return Err(format!(
            "scrolling one row built {} nodes ({fit} rows fit)",
            after - nodes
        ));
    }
    println!("scrolling one row built {} nodes", after - nodes);
    window.destroy();
    Ok(())
}

/// Criterion 6: a theme change redraws every row without shaping any again.
fn check_theme() -> Result<(), String> {
    let view = EditorView::new();
    view.set_caret_blink(false);
    view.set_theme(EditorTheme::from_roles(&roles("catppuccin_frappe")?));
    view.set_source(Rc::new(scenes::v41_edit()));
    let window = window_with(&view, WIDTH, HEIGHT)?;
    let (nodes, shapes) = view.build_counts();
    view.set_theme(EditorTheme::from_roles(&roles("catppuccin_latte")?));
    settle(&window)?;
    let (n, s) = view.build_counts();
    if s != shapes || n == nodes {
        return Err(format!(
            "a theme change shaped {} rows and built {} nodes",
            s - shapes,
            n - nodes
        ));
    }
    println!(
        "a theme change rebuilt {} nodes and shaped 0 rows",
        n - nodes
    );
    window.destroy();
    Ok(())
}

/// Criterion 10: the accessible text is the presented rows, with the caret's character offset.
fn check_accessible() -> Result<(), String> {
    let view = EditorView::new();
    view.set_caret_blink(false);
    let source = scenes::text_scene(Some((2, 9, 1)), None);
    let expected: Vec<String> = (0..source.row_count())
        .filter_map(|i| source.row(i).map(|r| r.text.into_owned()))
        .collect();
    view.set_source(Rc::new(source));
    let window = window_with(&view, WIDTH, HEIGHT)?;
    let (text, caret) = view.accessible_text();
    if text != expected.join("\n") {
        return Err(format!("the accessible text is {text:?}"));
    }
    // Row 2 is "wide  |你好…": the caret's UTF-16 offset 9 is after "wide  |你好".
    let before: usize = expected[..2].iter().map(|r| r.chars().count() + 1).sum();
    if caret as usize != before + 9 {
        return Err(format!(
            "the accessible caret is at {caret}, wanted {}",
            before + 9
        ));
    }
    println!("the accessible text is the presented rows with the caret at {caret}");
    window.destroy();
    Ok(())
}

/// Criterion 5: the widget reports the grid that fits whenever its size changes, and a local offset changes nothing the BEAM sent.
fn check_grid() -> Result<(), String> {
    let view = EditorView::new();
    let seen = Rc::new(RefCell::new(Vec::<GridSize>::new()));
    let log = Rc::clone(&seen);
    view.connect_grid_size(move |grid| log.borrow_mut().push(grid));
    view.set_source(Rc::new(scenes::v41_edit()));
    let window = window_with(&view, WIDTH, HEIGHT)?;
    let metrics = view.cell_metrics().ok_or("no metrics")?;
    let gutter = minga_gtk::editor::GUTTER_LEFT_MARGIN + minga_gtk::editor::GUTTER_RIGHT_GAP;
    let expect = |w: i32, h: i32| GridSize {
        rows: (f64::from(h) / metrics.pitch).floor() as u16,
        cols: ((f64::from(w) - gutter) / metrics.cell_w).floor() as u16,
    };
    if seen.borrow().last() != Some(&expect(WIDTH, HEIGHT)) {
        return Err(format!(
            "reported {:?}, wanted {:?}",
            seen.borrow(),
            expect(WIDTH, HEIGHT)
        ));
    }
    view.set_size_request(400, 200);
    window.set_default_size(400, 200);
    settle(&window)?;
    let (w, h) = (view.width(), view.height());
    if seen.borrow().last() != Some(&expect(w, h)) {
        return Err(format!(
            "after a resize reported {:?}, wanted {:?}",
            seen.borrow(),
            expect(w, h)
        ));
    }
    let reports = seen.borrow().len();
    let rows = view.presented_rows();
    view.set_local_offset(metrics.pitch * 2.0);
    settle(&window)?;
    if seen.borrow().len() != reports {
        return Err("a local offset reported a new grid".into());
    }
    if view.presented_rows().start != rows.start + 2 {
        return Err(format!(
            "a two-row local offset presented {:?} after {rows:?}",
            view.presented_rows()
        ));
    }
    println!("the grid follows the allocation: {:?}", seen.borrow());
    window.destroy();
    Ok(())
}

/// Review item 3: a frame that moves a block caret past the end of a row the widget has never drawn still puts it on the row's last character.
fn check_caret() -> Result<(), String> {
    let view = EditorView::new();
    view.set_caret_blink(false);
    view.set_caret_animation(false);
    // The first frame shows rows 0 to 10; the caret then jumps to row 30, past the end of a row no frame has shaped.
    let rows = scenes::large_file(200);
    view.set_source(Rc::new(scenes::large_source(&rows, 0, (2, 0))));
    let window = window_with(&view, WIDTH, 200)?;
    let width = minga_gtk::editor::columns::RowColumns::new(&rows[30].text).width() as u16;
    view.set_source(Rc::new(scenes::large_source_with_shape(
        &rows,
        25,
        (30, width + 5),
        0,
    )));
    settle(&window)?;
    let presented = view.presented_caret();
    if presented != Some((30, width - 1)) {
        return Err(format!(
            "the caret past the end of a {width}-column row was drawn at {presented:?}"
        ));
    }
    println!("a block caret past the end of a new row covers its last character");
    window.destroy();
    Ok(())
}

/// Review item 2: shaping a row costs time in proportion to its length. A 65,000-column row with a span every five columns must not take a hundred times as long as one a tenth of its length, which a quadratic walk would.
fn check_shape() -> Result<(), String> {
    use minga_gtk::editor::text::{CellMetrics, FontSpec, shape_row};
    let label = gtk::Label::new(None);
    let context = label.pango_context();
    let font = FontSpec::default();
    let metrics = CellMetrics::measure(&context, &font);
    let time = |cols: usize| {
        let runs: Vec<String> = (0..cols / 5)
            .map(|i| format!("w{:03} ", i % 1000))
            .collect();
        let parts: Vec<(&str, u32, u8)> = runs
            .iter()
            .enumerate()
            .map(|(i, t)| {
                (
                    t.as_str(),
                    if i % 2 == 0 {
                        scenes::frappe::KEYWORD
                    } else {
                        scenes::frappe::TEXT
                    },
                    0,
                )
            })
            .collect();
        let spec = scenes::line(1, 0, &parts);
        let source = scenes::scene(vec![spec], &scenes::Overlays::default());
        let row = source.row(0).expect("one row");
        let start = std::time::Instant::now();
        let shaped = shape_row(&context, &font, &metrics, &row);
        (start.elapsed().as_secs_f64(), shaped.width_cols)
    };
    let (short, short_cols) = time(6_500);
    let (long, long_cols) = time(65_000);
    if long_cols != 65_000 || short_cols != 6_500 {
        return Err(format!("shaped {short_cols} and {long_cols} columns"));
    }
    let ratio = long / short.max(1e-6);
    if ratio > 30.0 || long > 20.0 {
        return Err(format!(
            "10 times the columns took {ratio:.1} times as long ({long:.3} s for 65,000 columns)"
        ));
    }
    println!("a 65,000-column row shaped in {long:.3} s, {ratio:.1} times a 6,500-column row");
    Ok(())
}

/// Review item 1: the V41Edit scene draws Minga's braided strand on rows 234 to 237 and the user's thin strand on 239 to 241, in the gap before the text.
fn check_authorship() -> Result<(), String> {
    let roles = roles("catppuccin_frappe")?;
    let theme = EditorTheme::from_roles(&roles);
    let page = Page::new(scenes::v41_edit(), &theme);
    let (texture, metrics) = render_texture(&page)?;
    let gap = minga_gtk::editor::GUTTER_LEFT_MARGIN + 7.0 * metrics.cell_w;
    let mid = |row: f64| row * metrics.pitch + metrics.pitch / 2.0;
    // The user's strand is centred in the 10-point mark, itself centred in the 14-point gap.
    let you = pixel(&texture, gap + 7.0, mid(10.0));
    if distance(you, theme.caret) > distance(you, theme.background) {
        return Err(format!(
            "row 239's strand is {} not the you colour {}",
            you.to_hex(),
            theme.caret.to_hex()
        ));
    }
    // Minga's body strands sit at 3 and 7 of the 10-point box on row 235.
    let light = pixel(&texture, gap + 2.0 + 7.0, mid(6.0));
    if distance(light, theme.minga) > distance(light, theme.background) {
        return Err(format!(
            "row 235's light strand is {} not the minga colour {}",
            light.to_hex(),
            theme.minga.to_hex()
        ));
    }
    let none = pixel(&texture, gap + 7.0, mid(14.0));
    if none != theme.background {
        return Err(format!("row 243 has no strand but shows {}", none.to_hex()));
    }
    println!("the authorship strands are drawn on their rows");
    Ok(())
}

/// The pixels of `texture` in the box `x..x+w`, `y..y+h`, row by row.
fn region(texture: &gdk::Texture, x: usize, y: usize, w: usize, h: usize) -> Vec<Rgb> {
    let stride = texture.width() as usize * 4;
    let mut data = vec![0u8; stride * texture.height() as usize];
    texture.download(&mut data, stride);
    let mut out = Vec::with_capacity(w * h);
    for row in y..y + h {
        for col in x..x + w {
            let at = row * stride + col * 4;
            out.push(Rgb(data[at + 2], data[at + 1], data[at]));
        }
    }
    out
}

/// Re-review blocker: a region that began above the pane pins its head to the top row's band. Flush and mid-scroll, that band must hold exactly the head an unpinned first line draws, so neither the pinned row's own body strand nor the row below shows through it, and a one-pixel shadow sits under it.
fn check_pinned() -> Result<(), String> {
    let theme = EditorTheme::from_roles(&roles("catppuccin_frappe")?);
    // Line 233 is where Minga's region begins: its head is the first row, drawn the ordinary way.
    let (unpinned, metrics) = render_texture(&Page::new(scenes::v41_pinned(233), &theme))?;
    // The pane starts at line 234, inside the region, flush and then half a row into a scroll.
    let (flush, _) = render_texture(&Page::new(scenes::v41_pinned(234), &theme))?;
    let (scrolled, _) = render_texture(
        &Page::new(scenes::v41_pinned(234), &theme).offset((metrics.pitch / 2.0).round()),
    )?;
    let x = (minga_gtk::editor::GUTTER_LEFT_MARGIN + 7.0 * metrics.cell_w + 2.0).floor() as usize;
    // The head's band, less its last pixel row where the pinned shadow goes.
    let band = metrics.pitch.floor() as usize - 1;
    let head = region(&unpinned, x, 0, 11, band);
    for (name, texture) in [("flush", &flush), ("mid-scroll", &scrolled)] {
        if region(texture, x, 0, 11, band) != head {
            return Err(format!(
                "the {name} pinned head is not the head alone: a strand shows through or overpaints it"
            ));
        }
        let shadow = region(texture, x + 1, band, 8, 1);
        let plain = region(&unpinned, x + 1, band, 8, 1);
        if shadow.iter().zip(&plain).all(|(a, b)| a == b) {
            return Err(format!("the {name} pinned head has no shadow under it"));
        }
    }
    // The flush pane's top row has no strand of its own above the head's strokes, which a body strand would fill.
    let top = pixel(&flush, x as f64 + 3.0, 1.0);
    if top != theme.background {
        return Err(format!(
            "the pinned head's top shows {} where only background belongs",
            top.to_hex()
        ));
    }
    println!("the pinned head is drawn alone, flush and mid-scroll, with its shadow");
    Ok(())
}

/// The pinned head's shadow is one device pixel tall at any scale (`CoreTextMetalRenderer+Gutter.swift`, `renderGutterTwist`). Run it with `GDK_SCALE=2`: the column under the head then holds exactly one darkened device row between the head's band and the row below.
fn check_pinned_shadow() -> Result<(), String> {
    let theme = EditorTheme::from_roles(&roles("catppuccin_frappe")?);
    let (unpinned, metrics) = render_texture(&Page::new(scenes::v41_pinned(233), &theme))?;
    let (pinned, _) = render_texture(&Page::new(scenes::v41_pinned(234), &theme))?;
    let scale = (f64::from(pinned.width()) / f64::from(WIDTH)).round() as usize;
    let device = |v: f64| (v * scale as f64).round() as usize;
    let x = device(minga_gtk::editor::GUTTER_LEFT_MARGIN + 7.0 * metrics.cell_w + 2.0);
    let pitch = device(metrics.pitch);
    // Device rows near the head's lower edge that differ from the unpinned head are the shadow.
    let w = device(paint_width());
    let differing: Vec<usize> = (pitch - 4..pitch + 2)
        .filter(|row| region(&pinned, x, *row, w, 1) != region(&unpinned, x, *row, w, 1))
        .collect();
    if differing != [pitch - 1] {
        return Err(format!(
            "at scale {scale} the shadow covers device rows {differing:?}, wanted only row {}",
            pitch - 1
        ));
    }
    println!("at scale {scale} the pinned head's shadow is one device pixel");
    Ok(())
}

fn paint_width() -> f64 {
    minga_gtk::editor::paint::TWIST_WIDTH
}
