//! Renders the style sample to PNG files: the widgets the chrome will use, and the window frame focused and with focus lost.
//!
//! This is the command behind `scripts/render_gtk_style_sample`, which gives it a private X server and the software renderer so it needs neither a display nor a GPU. It refuses to run on any other renderer, because a GPU renderer is exactly what the headless command must never start.

use std::{
    cell::{Cell, RefCell},
    path::PathBuf,
    process::ExitCode,
    rc::Rc,
    time::Duration,
};

use gtk::{gdk, glib, graphene, prelude::*};
use gtk4 as gtk;
use minga_gtk::style::{self, Rgb, Stylesheet, bundled_themes};
use minga_model::design_tokens::ColorRole;

const PAGE_WIDTH: i32 = 520;
const PAGE_HEIGHT: i32 = 460;
const FRAME_WIDTH: i32 = 440;
const FRAME_HEIGHT: i32 = 300;

struct Args {
    out_dir: PathBuf,
    themes: Option<Vec<String>>,
    fresh: bool,
    check_motion: bool,
    unstyled: bool,
}

fn parse_args() -> Result<Args, String> {
    let mut args = Args {
        out_dir: PathBuf::from("."),
        themes: None,
        fresh: false,
        check_motion: false,
        unstyled: false,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--out-dir" => args.out_dir = it.next().ok_or("--out-dir needs a path")?.into(),
            "--theme" => {
                let id = it.next().ok_or("--theme needs a bundled theme id")?;
                args.themes.get_or_insert_with(Vec::new).push(id);
            }
            "--fresh" => args.fresh = true,
            "--check-motion" => args.check_motion = true,
            "--unstyled" => args.unstyled = true,
            "--help" => {
                return Err(String::from(
                    "usage: style-sample [--out-dir DIR] [--theme ID]... [--fresh] [--unstyled] [--check-motion]",
                ));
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
            eprintln!("style-sample: {message}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), String> {
    let args = parse_args()?;
    gtk::init()
        .map_err(|e| format!("no display to draw on ({e}); run scripts/render_gtk_style_sample"))?;
    let display = gdk::Display::default().ok_or("no default display")?;
    if args.check_motion {
        return check_motion();
    }
    std::fs::create_dir_all(&args.out_dir).map_err(|e| e.to_string())?;

    let all = bundled_themes()?;
    let chosen: Vec<_> = match &args.themes {
        None => all.iter().collect(),
        Some(ids) => ids
            .iter()
            .map(|id| {
                all.iter()
                    .find(|t| &t.id == id)
                    .ok_or(format!("no bundled theme {id}"))
            })
            .collect::<Result<_, _>>()?,
    };

    // The first theme installs the sheet and every later one recolours it, so a normal run also proves recolouring needs no restart. `--fresh` installs a new sheet for each theme instead, which a test compares against.
    let mut sheet: Option<Stylesheet> = None;
    for theme in chosen {
        match (&sheet, args.fresh) {
            _ if args.unstyled => {}
            (Some(sheet), false) => sheet.set_roles(&theme.roles),
            _ => sheet = Some(Stylesheet::install(&display, &theme.roles)),
        }
        for (page, name) in [
            (Page::Widgets, "widgets"),
            (Page::Window { lost: false }, "window-focused"),
            (Page::Window { lost: true }, "window-lost"),
        ] {
            let path = args.out_dir.join(format!("{}-{name}.png", theme.id));
            render_page(
                page,
                &path,
                (!args.unstyled).then(|| theme.roles.get(ColorRole::Surface)),
            )?;
            println!("{}", path.display());
        }
        if args.fresh {
            sheet = None;
        }
    }
    Ok(())
}

/// Turns animations off and on again and checks the answer and the watcher follow.
fn check_motion() -> Result<(), String> {
    let settings = gtk::Settings::default().ok_or("no settings")?;
    settings.set_gtk_enable_animations(true);
    let seen = Rc::new(RefCell::new(Vec::new()));
    let log = Rc::clone(&seen);
    let handler = style::watch_reduce_motion(move |reduced| log.borrow_mut().push(reduced))
        .ok_or("no watcher")?;
    if style::reduce_motion() {
        return Err("reduce_motion is true while animations are on".into());
    }
    settings.set_gtk_enable_animations(false);
    if !style::reduce_motion() {
        return Err("reduce_motion is false while animations are off".into());
    }
    settings.set_gtk_enable_animations(true);
    settings.disconnect(handler);
    if *seen.borrow() != [true, false] {
        return Err(format!(
            "the watcher saw {:?}, wanted [true, false]",
            seen.borrow()
        ));
    }
    println!("reduce_motion follows gtk-enable-animations");
    Ok(())
}

#[derive(Clone, Copy)]
enum Page {
    Widgets,
    Window { lost: bool },
}

/// Waits until `widget` is mapped and the frame clock has painted twice since the call, so everything changed before it has been laid out, styled and drawn. It waits on GTK's own events, never on a fixed time, so a loaded machine only makes it slower. The 20 second watchdog turns a hang into an error and never ends a wait early.
fn settle(widget: &impl IsA<gtk::Widget>) -> Result<(), String> {
    let context = glib::MainContext::default();
    let expired = Rc::new(Cell::new(false));
    let flag = Rc::clone(&expired);
    let watchdog = glib::timeout_add_local_once(Duration::from_secs(20), move || flag.set(true));
    let fail = |what: &str| Err(format!("timed out waiting for {what}"));

    while !widget.is_mapped() {
        if expired.get() {
            return fail("the widget to be mapped");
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
            return fail("the frame clock to paint");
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

fn render_page(page: Page, path: &std::path::Path, surface: Option<Rgb>) -> Result<(), String> {
    let (width, height) = match page {
        Page::Widgets => (PAGE_WIDTH, PAGE_HEIGHT),
        Page::Window { .. } => (FRAME_WIDTH, FRAME_HEIGHT),
    };
    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(width, height);
    let (content, popover) = match page {
        Page::Widgets => widgets_page(),
        Page::Window { .. } => (window_page(), None),
    };
    content.set_size_request(width, height);
    window.set_child(Some(&content));
    window.present();
    settle(&window)?;
    if let Some(popover) = &popover {
        popover.popup();
        settle(popover)?;
    }
    if let Page::Window { lost } = page {
        // Under a bare X server nothing focuses a window, so state the focus the page shows.
        if lost {
            content.set_state_flags(gtk::StateFlags::BACKDROP, false);
        } else {
            content.unset_state_flags(gtk::StateFlags::BACKDROP);
        }
        settle(&window)?;
    }

    let renderer = window
        .native()
        .and_then(|native| native.renderer())
        .ok_or("the window has no renderer")?;
    if !renderer.type_().name().contains("Cairo") {
        return Err(format!(
            "the renderer is {}, not the software one; set GSK_RENDERER=cairo (scripts/render_gtk_style_sample does)",
            renderer.type_().name()
        ));
    }

    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(&content)).snapshot(
        &snapshot,
        f64::from(width),
        f64::from(height),
    );
    if let Some(popover) = &popover
        && let Some(anchor) = popover.parent()
        && let Some(bounds) = anchor.compute_bounds(&content)
    {
        snapshot.save();
        snapshot.translate(&graphene::Point::new(
            bounds.x(),
            bounds.y() + bounds.height() + 4.0,
        ));
        gtk::WidgetPaintable::new(Some(popover)).snapshot(
            &snapshot,
            f64::from(popover.width()),
            f64::from(popover.height()),
        );
        snapshot.restore();
    }
    let node = snapshot.to_node().ok_or("nothing was drawn")?;
    let bounds = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
    let texture = renderer.render_texture(node, Some(&bounds));
    if let Some(surface) = surface {
        check_background(&texture, page, surface)?;
    }
    texture.save_to_png(path).map_err(|e| e.to_string())?;
    if let Some(popover) = &popover {
        popover.popdown();
        popover.unparent();
    }
    window.destroy();
    Ok(())
}

fn label(text: &str, classes: &[&str]) -> gtk::Label {
    let label = gtk::Label::new(Some(text));
    label.set_halign(gtk::Align::Start);
    for class in classes {
        label.add_css_class(class);
    }
    label
}

fn row(title: &str, children: &[&gtk::Widget]) -> gtk::Box {
    let row = gtk::Box::new(
        gtk::Orientation::Horizontal,
        style::metrics::spacing::MD as i32,
    );
    let caption = label(title, &["minga-muted", "minga-text-small"]);
    caption.set_width_request(86);
    row.append(&caption);
    for child in children {
        row.append(*child);
    }
    row
}

/// The widgets the chrome will use, each in the states a still can show.
fn widgets_page() -> (gtk::Widget, Option<gtk::Popover>) {
    let page = gtk::Box::new(
        gtk::Orientation::Vertical,
        style::metrics::spacing::LG as i32,
    );
    page.set_margin_top(16);
    page.set_margin_bottom(16);
    page.set_margin_start(16);
    page.set_margin_end(16);
    page.append(&label("Widget sample", &["minga-bold", "minga-text-title"]));

    let primary = label("Primary text", &[]);
    let muted = label("Muted text", &["minga-muted"]);
    page.append(&row("Label", &[primary.upcast_ref(), muted.upcast_ref()]));

    let normal = gtk::Button::with_label("Button");
    let hover = gtk::Button::with_label("Hover");
    hover.set_state_flags(gtk::StateFlags::PRELIGHT, false);
    let pressed = gtk::Button::with_label("Pressed");
    pressed.set_state_flags(gtk::StateFlags::ACTIVE, false);
    let disabled = gtk::Button::with_label("Disabled");
    disabled.set_sensitive(false);
    page.append(&row(
        "Button",
        &[
            normal.upcast_ref(),
            hover.upcast_ref(),
            pressed.upcast_ref(),
            disabled.upcast_ref(),
        ],
    ));

    let entry = gtk::Entry::new();
    entry.set_text("find_file");
    entry.set_width_chars(14);
    let placeholder = gtk::Entry::new();
    placeholder.set_placeholder_text(Some("Search"));
    placeholder.set_width_chars(14);
    let focused = gtk::Entry::new();
    focused.set_text("focused");
    focused.set_width_chars(14);
    focused.set_state_flags(gtk::StateFlags::FOCUS_WITHIN, false);
    page.append(&row(
        "Entry",
        &[
            entry.upcast_ref(),
            placeholder.upcast_ref(),
            focused.upcast_ref(),
        ],
    ));

    let list = gtk::ListBox::new();
    list.set_selection_mode(gtk::SelectionMode::Single);
    list.set_width_request(220);
    let rows = [
        "lib/minga_agent/retry.ex",
        "lib/minga_agent/queue.ex",
        "lib/minga_agent/task.ex",
    ];
    for name in rows {
        list.append(&label(name, &[]));
    }
    if let Some(selected) = list.row_at_index(1) {
        list.select_row(Some(&selected));
    }
    if let Some(hovered) = list.row_at_index(2) {
        hovered.set_state_flags(gtk::StateFlags::PRELIGHT, false);
    }
    page.append(&row("List row", &[list.upcast_ref()]));

    let adjustment = gtk::Adjustment::new(20.0, 0.0, 100.0, 1.0, 10.0, 30.0);
    let vertical = gtk::Scrollbar::new(gtk::Orientation::Vertical, Some(&adjustment));
    vertical.set_height_request(64);
    let horizontal = gtk::Scrollbar::new(gtk::Orientation::Horizontal, Some(&adjustment));
    horizontal.set_width_request(160);
    horizontal.set_valign(gtk::Align::Center);
    page.append(&row(
        "Scrollbar",
        &[vertical.upcast_ref(), horizontal.upcast_ref()],
    ));

    let rule = gtk::Separator::new(gtk::Orientation::Horizontal);
    rule.set_hexpand(true);
    rule.set_valign(gtk::Align::Center);
    page.append(&row("Separator", &[rule.upcast_ref()]));

    let popover_button = gtk::Button::with_label("Popover");
    page.append(&row("Popover", &[popover_button.upcast_ref()]));

    let popover = gtk::Popover::new();
    popover.set_has_arrow(false);
    popover.set_autohide(false);
    popover.set_child(Some(&label("Popover content", &[])));
    popover.set_parent(&popover_button);

    // Margins sit outside a widget, so the surface class goes on a box that holds the page.
    let surface = gtk::Box::new(gtk::Orientation::Vertical, 0);
    surface.add_css_class("minga-surface");
    surface.append(&page);
    (surface.upcast(), Some(popover))
}

/// The window frame of `Linux_FocusLost`: header bar, a few lines with a cursor, and the modeline.
fn window_page() -> gtk::Widget {
    let frame = gtk::Box::new(gtk::Orientation::Vertical, 0);
    frame.add_css_class("minga-frame");

    // A real GtkHeaderBar with its own window controls, as the window ticket uses; all three buttons are shown because the desktop's button layout decides which appear.
    let header = gtk::HeaderBar::new();
    header.add_css_class("minga-headerbar");
    header.set_show_title_buttons(true);
    header.set_decoration_layout(Some("minga:minimize,maximize,close"));
    header.pack_start(&label("minga", &["minga-wordmark"]));
    let titles = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    titles.append(&label("retry.ex", &["minga-title"]));
    titles.append(&label("lib/minga_agent", &["minga-subtitle"]));
    header.set_title_widget(Some(&titles));
    frame.append(&header);

    let content = gtk::Overlay::new();
    content.add_css_class("minga-content");
    content.set_vexpand(true);
    let lines = gtk::Box::new(gtk::Orientation::Vertical, 0);
    let code = [
        "def classify(status, headers) do",
        "  case status do",
        "    429 -> {:rate_limited, Retry.after_ms(headers, :ms)}",
        "    529 -> {:overloaded, backoff_ms(2)}",
        "    _ -> {:fatal, status}",
        "  end",
        "end",
    ];
    for (i, text) in code.iter().enumerate() {
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        line.add_css_class("minga-line");
        let number = label(
            &(237 + i).to_string(),
            &["minga-gutter", "monospace", "minga-text-emphasis"],
        );
        number.set_width_request(52);
        number.set_xalign(1.0);
        line.append(&number);
        line.append(&label(text, &["monospace", "minga-text-emphasis"]));
        lines.append(&line);
    }
    content.set_child(Some(&lines));
    let cursor = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    cursor.add_css_class("minga-cursor");
    cursor.set_halign(gtk::Align::Start);
    cursor.set_valign(gtk::Align::Start);
    cursor.set_margin_start(96);
    cursor.set_margin_top(42 - 38 + 2);
    content.add_overlay(&cursor);
    frame.append(&content);

    let modeline = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    modeline.add_css_class("minga-modeline");
    let pill = label("NORMAL", &["minga-mode-pill"]);
    pill.set_valign(gtk::Align::Center);
    pill.set_margin_start(6);
    modeline.append(&pill);
    modeline.append(&label("retry.ex", &["minga-bold"]));
    modeline.append(&label("main  +11", &[]));
    let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    spacer.set_hexpand(true);
    modeline.append(&spacer);
    modeline.append(&label("Elixir", &[]));
    modeline.append(&label("239:32", &[]));
    frame.append(&modeline);
    frame.upcast()
}

/// Fails when an empty spot of the page is not the theme's `surface` colour, which is what happens when nothing paints the background and the desktop's default shows through.
fn check_background(texture: &gdk::Texture, page: Page, surface: Rgb) -> Result<(), String> {
    let (x, y) = match page {
        Page::Widgets => (PAGE_WIDTH - 6, PAGE_HEIGHT - 6),
        Page::Window { .. } => (300, 250),
    };
    let stride = texture.width() as usize * 4;
    let mut data = vec![0u8; stride * texture.height() as usize];
    texture.download(&mut data, stride);
    // The download is premultiplied BGRA on little-endian.
    let at = y as usize * stride + x as usize * 4;
    let seen = Rgb(data[at + 2], data[at + 1], data[at]);
    if seen != surface || data[at + 3] != 255 {
        return Err(format!(
            "the background at ({x}, {y}) is {} not the surface role {}",
            seen.to_hex(),
            surface.to_hex()
        ));
    }
    Ok(())
}
