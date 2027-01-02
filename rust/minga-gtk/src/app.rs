//! The GTK application: Minga's identity on the desktop, the window, and the connection to the BEAM.
//!
//! The BEAM starts this binary as its frontend, with its own stdin and stdout as the port (`docs/PROTOCOL.md`). Once the window knows how many rows and columns fit, the shell opens the connection with `ready`, and from then on:
//!
//! - **Frames.** The reader thread decodes each transaction and wakes the main loop, which hands it to `Model::handle_checked` with [`Chrome::stage`] as the check, so the model and the chrome publish together or not at all, and queues the status the model returns. Only then do the frame's effects run and the surfaces present the published model (`rust/AGENTS.md`, standing rule 6).
//! - **Input.** Keys, input method text and pointer input go out through the surfaces' [`IntentSink`]; `ready`, `resize`, frame statuses and the quit handshake are sent here.
//! - **Ending.** When the BEAM ends the input, or sends `renderer_shutdown`, the app exits, as the macOS app does; the BEAM's frontend manager starts a new frontend if the editor is still running. A `protocol_error` stops decoding and covers the window with the error.

use std::cell::{Cell, OnceCell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use gtk::prelude::*;
use gtk::{gdk, gio, glib};
use minga_gtk::assets::AssetCache;
use minga_gtk::editor::{EditorTheme, FontSpec, GridSize};
use minga_gtk::shell::chrome::{Chrome, Effect, MAX_FRAME_COMMANDS, MAX_WINDOW_ROWS, effect_of};
use minga_gtk::shell::composition::Ime;
use minga_gtk::shell::focus::{self, ExtensionFocusStream, LocalExtensionFocus};
use minga_gtk::shell::intents::{ExtensionFocusClass, IntentSink};
use minga_gtk::shell::keys::{self, Commit, CommitOwner, KeyRoute};
use minga_gtk::shell::notifications::DesktopNotifications;
use minga_gtk::shell::quit::{QuitHandshake, QuitOutcome};
use minga_gtk::style::{RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::editor::EditorSurface;
use minga_gtk::surface::{
    Placement, Presented, Surface, SurfacePlacement, act_menu, agent, drawers, file_tree, home,
    minibuffer, modeline, new_project_modal, notifications, onboarding, panels, picker, popups,
    task_review, tasks_drawer, which_key,
};
use minga_model::Model;
use minga_model::connection::{
    Connection, Delivery, FailureCause, Handled, Step, TransactionLimits, TransportEnd,
};
use minga_model::design_tokens::ColorRole;
use minga_model::model::Theme;
use minga_wire::Command;
use minga_wire::generated::enums::{
    FrameRejectionDisposition, FrameRejectionReason, StructuredListSurface,
};
use minga_wire::generated::opcodes::PROTOCOL_VERSION;
use minga_wire::hand::clipboard_write::ClipboardTarget;
use minga_wire::hand::gui_request::{GuiRequest, RequestType};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::outbound::{
    ActMenuAction, ApplicationQuitRequest, Capabilities, CapabilitiesV3, FileDialogOutcome,
    FrontendForeground, GuiAction, LogMessage, Outbound, Ready, ReadyBody, Resize,
    SubagentPeekAction, TasksDrawerInput, TextCommit,
};

use crate::window::MingaWindow;
use minga_gtk::overlay::{ErrorOverlay, Notice, ResyncOverlay, ResyncState};

/// The app ID. KWin, GNOME Shell and the task switchers match the window to `dev.mingacode.Minga.desktop` and to the icon of the same name by it, and the remapper notes in docs/design/linux.md give it as the window class.
pub const APP_ID: &str = "dev.mingacode.Minga";

/// The theme the window is coloured with until the BEAM sends one: the editor's default theme (`:theme` in `lib/minga/config/options.ex`). Each `gui_theme` then recolours the window through [`Stylesheet::set_roles`].
const DEFAULT_THEME: &str = "catppuccin_frappe";

/// The editor font family until the BEAM names one; an empty `set_font` name also means this primary font.
const PRIMARY_FAMILY: &str = "monospace";

/// Runs the application until the BEAM ends it.
pub fn run() -> glib::ExitCode {
    init_process_identity();
    // Every BEAM starts its own frontend, so a second one must not hand its window to the first.
    let app = gtk::Application::builder()
        .application_id(APP_ID)
        .flags(gio::ApplicationFlags::NON_UNIQUE)
        .build();
    let shell: Rc<OnceCell<Rc<Shell>>> = Rc::new(OnceCell::new());
    app.connect_startup(startup);
    let held = Rc::clone(&shell);
    app.connect_activate(move |app| {
        if let Some(shell) = held.get() {
            shell.window.present();
            return;
        }
        let _ = held.set(Shell::build(app));
    });
    app.run_with_args::<&str>(&[])
}

pub(crate) fn init_process_identity() {
    glib::set_application_name("Minga");
    // The X11 window class is the program name, so the app ID is the window class on X11 too, as it is on Wayland.
    glib::set_prgname(Some(APP_ID));
}

pub(crate) fn startup(_app: &gtk::Application) {
    // The icon an X11 window manager reads from the window itself; a Wayland compositor finds it through the desktop entry instead.
    gtk::Window::set_default_icon_name(APP_ID);
    // GTK capitalizes the program name for the class half of WM_CLASS; set it whole, so both halves are the app ID the remapper notes give.
    if let Some(display) = gdk::Display::default()
        && let Some(x11) = display.downcast_ref::<gdk_x11::X11Display>()
    {
        x11.set_program_class(APP_ID);
    }
}

fn default_theme_roles() -> RoleColors {
    match bundled_themes() {
        Ok(themes) => {
            if let Some(theme) = themes.into_iter().find(|t| t.id == DEFAULT_THEME) {
                return theme.roles;
            }
            glib::g_warning!("minga", "no bundled theme {DEFAULT_THEME}");
        }
        Err(reason) => glib::g_warning!("minga", "the bundled themes did not load: {reason}"),
    }
    RoleColors::from_fn(|_| minga_gtk::style::Rgb(0x80, 0x80, 0x80))
}

/// The font the BEAM asked for, before it becomes a [`FontSpec`].
#[derive(Clone, Debug)]
struct FontState {
    family: String,
    size: f64,
    fallback: Vec<String>,
}

impl Default for FontState {
    fn default() -> FontState {
        let spec = FontSpec::default();
        FontState {
            family: spec.family,
            size: spec.size_px,
            fallback: Vec::new(),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct ReplayStats {
    pub frames_committed: u64,
    pub frames_rejected: u64,
    pub decode_failures: Vec<String>,
    pub rejection_reasons: Vec<String>,
    pub protocol_errors: Vec<String>,
}

pub(crate) struct Shell {
    app: gtk::Application,
    window: MingaWindow,
    connection: Rc<RefCell<Option<Connection>>>,
    model: RefCell<Model>,
    chrome: RefCell<Chrome>,
    sink: IntentSink,
    editor: Rc<EditorSurface>,
    assets: AssetCache,
    agent_chat: Option<agent::AgentSurface>,
    agent_peek: Option<agent::AgentSurface>,
    task_review: Rc<task_review::TaskReviewSurface>,
    tasks_drawer: Rc<tasks_drawer::TasksDrawer>,
    list_drawers: Vec<Rc<drawers::StructuredListDrawer>>,
    act_menu: Rc<act_menu::ActMenu>,
    picker: picker::Picker,
    home_panel: Option<Rc<panels::Panel>>,
    sidebar_panel: Option<Rc<panels::Panel>>,
    file_tree: Rc<file_tree::FileTree>,
    edit_timeline_panel: Option<Rc<panels::Panel>>,
    extension_panels: Option<Rc<panels::Panel>>,
    extension_focus: RefCell<ExtensionFocusStream>,
    presenting: Cell<bool>,
    last_focused_composer_is_cua: Cell<bool>,
    new_project_modal: Rc<new_project_modal::NewProjectModal>,
    onboarding: Rc<onboarding::OnboardingSurface>,
    drawers_box: gtk::Box,
    surfaces: Vec<Box<dyn Surface>>,
    stylesheet: Option<Stylesheet>,
    default_roles: RoleColors,
    theme: RefCell<Option<Theme>>,
    font: RefCell<FontState>,
    quit: RefCell<QuitHandshake>,
    notifications: RefCell<DesktopNotifications>,
    error: ErrorOverlay,
    resync: ResyncOverlay,
    resync_state: Rc<RefCell<ResyncState>>,
    notice: Notice,
    im: gtk::IMMulticontext,
    /// The composition lifecycle on `im`, set once the shell exists.
    ime: OnceCell<Rc<Ime>>,
    /// Set by a `protocol_error`: nothing more is decoded.
    halted: Cell<bool>,
    /// Set by `renderer_shutdown`; the app exits once the current delivery returns.
    exit_requested: Cell<bool>,
    /// True while a native `gtk::FileDialog` request is open so concurrent requests cancel cleanly.
    file_dialog_active: Rc<Cell<bool>>,
    /// True during offline Storyboard transcript replay: disables live stdin/stdout connections and desktop notifications.
    storyboard_mode: bool,
    /// Replay metrics accumulated for the current Storyboard transcript.
    storyboard_stats: RefCell<ReplayStats>,
    /// The text last put on the primary selection, so an unchanged selection is not set again.
    primary: RefCell<Option<String>>,
    /// Coalesces the connection's wakes: true while a pump is scheduled.
    wake_pending: Arc<AtomicBool>,
}

thread_local! {
    /// The shell the main loop pumps when the connection wakes it. The wake comes from the connection's threads, which can only send a `Send` closure to the main context; the closure finds the shell here.
    static PUMP: RefCell<Option<std::rc::Weak<Shell>>> = const { RefCell::new(None) };
}

fn focus_owner_blocks_panel_focus(
    focus: Option<&minga_wire::generated::messages::GuiFocusOwner>,
    act_menu_visible: bool,
    which_key_open: bool,
    minibuffer_open: bool,
) -> bool {
    act_menu_visible
        || which_key_open
        || minibuffer_open
        || focus.is_some_and(|f| {
            f.responder != 0 || matches!(f.surface, 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 16)
        })
}

impl Shell {
    fn build(app: &gtk::Application) -> Rc<Shell> {
        Shell::build_with(app, None)
    }

    pub(crate) fn build_for_storyboard(
        app: &gtk::Application,
        width: i32,
        height: i32,
    ) -> Rc<Shell> {
        Shell::build_with(app, Some((width, height)))
    }

    pub(crate) fn window(&self) -> &MingaWindow {
        &self.window
    }

    fn build_with(app: &gtk::Application, storyboard_size: Option<(i32, i32)>) -> Rc<Shell> {
        let storyboard_mode = storyboard_size.is_some();
        if storyboard_mode {
            agent::transcript::set_storyboard_mode(true);
        }
        let default_roles = default_theme_roles();
        let stylesheet = gdk::Display::default().map(|d| Stylesheet::install(&d, &default_roles));
        let window = MingaWindow::new(app);
        if let Some((width, height)) = storyboard_size {
            window.fix_size(width, height);
        }
        let connection: Rc<RefCell<Option<Connection>>> = Rc::new(RefCell::new(None));
        let sink = {
            let connection = Rc::clone(&connection);
            IntentSink::new(move |message| {
                connection
                    .borrow()
                    .as_ref()
                    .is_some_and(|c| c.send(message).is_ok())
            })
        };

        let editor = EditorSurface::new(sink.clone());
        editor.set_theme(EditorTheme::from_roles(&default_roles));
        let mut surfaces: Vec<Box<dyn Surface>> = vec![
            Box::new(Rc::clone(&editor)),
            Box::new(modeline::Modeline::new(sink.clone())),
        ];
        let mut extension_panels = None;
        let mut home_panel = None;
        let mut sidebar_panel = None;
        let edit_timeline_panel = None;
        for kind in panels::KINDS {
            // Session Changes (`:edit_timeline`) now live inside the Agent composer control rail + popover (#6697),
            // never as a separate bottom footer strip above the modeline.
            if kind == minga_gtk::surface::SurfaceKind::EditTimeline {
                continue;
            }
            let panel = Rc::new(panels::Panel::new(kind, sink.clone()));
            if kind == minga_gtk::surface::SurfaceKind::Extension {
                extension_panels = Some(Rc::clone(&panel));
            } else if kind == minga_gtk::surface::SurfaceKind::EmptyState {
                home_panel = Some(Rc::clone(&panel));
            } else if kind == minga_gtk::surface::SurfaceKind::Sidebar {
                sidebar_panel = Some(Rc::clone(&panel));
            }
            surfaces.push(Box::new(panel));
        }
        let file_tree = Rc::new(file_tree::FileTree::new(sink.clone()));
        surfaces.push(Box::new(Rc::clone(&file_tree)));
        let mut list_drawers = Vec::new();
        for kind in drawers::KINDS {
            let drawer = Rc::new(drawers::StructuredListDrawer::new(kind, sink.clone()));
            surfaces.push(Box::new(Rc::clone(&drawer)));
            list_drawers.push(drawer);
        }
        let tasks_drawer = Rc::new(tasks_drawer::TasksDrawer::new(sink.clone()));
        surfaces.push(Box::new(Rc::clone(&tasks_drawer)));
        let assets = AssetCache::new();
        let mut agent_chat = None;
        let mut agent_peek = None;
        for kind in agent::KINDS {
            let surface = agent::AgentSurface::new(kind, sink.clone());
            if kind == minga_gtk::surface::SurfaceKind::AgentChat {
                surface.set_theme(
                    default_roles.clone(),
                    EditorTheme::from_roles(&default_roles),
                );
                surface.set_asset_cache(assets.clone());
                agent_chat = Some(surface.clone());
            } else if kind == minga_gtk::surface::SurfaceKind::SubagentPeek {
                surface.set_theme(
                    default_roles.clone(),
                    EditorTheme::from_roles(&default_roles),
                );
                agent_peek = Some(surface.clone());
            }
            surfaces.push(Box::new(surface));
        }
        let task_review = Rc::new(task_review::TaskReviewSurface::new(sink.clone()));
        task_review.set_theme(default_roles.clone());
        surfaces.push(Box::new(Rc::clone(&task_review)));
        let mut popover_popups = Vec::new();
        for kind in popups::KINDS {
            let popup = Rc::new(popups::Popup::new(kind, sink.clone()));
            surfaces.push(Box::new(Rc::clone(&popup)));
            popover_popups.push(popup);
        }
        surfaces.push(Box::new(notifications::NotificationStack::new(
            sink.clone(),
        )));
        let act_menu = act_menu::ActMenu::new(sink.clone());
        surfaces.push(Box::new(Rc::clone(&act_menu)));
        let picker = picker::Picker::new(sink.clone());
        surfaces.push(Box::new(picker.clone()));
        surfaces.push(Box::new(which_key::WhichKey::new(sink.clone())));
        surfaces.push(Box::new(minibuffer::Minibuffer::new(sink.clone())));

        let error = ErrorOverlay::new();
        let resync_state = Rc::new(RefCell::new(ResyncState::default()));
        let resync = {
            let connection = Rc::clone(&connection);
            let resync_state = Rc::clone(&resync_state);
            ResyncOverlay::new(move || {
                if let Some(req) = resync_state.borrow().retry_request()
                    && let Some(conn) = connection.borrow().as_ref()
                {
                    let _ = conn.send(&Outbound::RequestKeyframe(req));
                }
            })
        };
        let notice = Notice::new();
        let new_project_modal = Rc::new(new_project_modal::NewProjectModal::new(sink.clone()));
        let onboarding = Rc::new(onboarding::OnboardingSurface::new(sink.clone()));
        let (content, drawers_box) = layout(
            &surfaces,
            &list_drawers,
            &popover_popups,
            extension_panels.as_ref(),
            &tasks_drawer,
            &new_project_modal,
            &onboarding,
            &resync,
            &error,
            &notice,
        );
        window.set_content(&content);

        let shell = Rc::new(Shell {
            app: app.clone(),
            window,
            connection,
            model: RefCell::new(Model::new()),
            chrome: RefCell::new(Chrome::default()),
            sink,
            editor,
            assets,
            agent_chat,
            agent_peek,
            task_review,
            tasks_drawer,
            list_drawers,
            act_menu,
            picker,
            home_panel,
            sidebar_panel,
            file_tree,
            edit_timeline_panel,
            extension_panels,
            extension_focus: RefCell::default(),
            presenting: Cell::new(false),
            last_focused_composer_is_cua: Cell::new(false),
            new_project_modal,
            onboarding,
            drawers_box,
            surfaces,
            stylesheet,
            default_roles,
            theme: RefCell::new(None),
            font: RefCell::new(FontState::default()),
            quit: RefCell::new(QuitHandshake::default()),
            notifications: RefCell::new(DesktopNotifications::new()),
            error,
            resync,
            resync_state,
            notice,
            im: gtk::IMMulticontext::new(),
            ime: OnceCell::new(),
            halted: Cell::new(false),
            exit_requested: Cell::new(false),
            file_dialog_active: Rc::new(Cell::new(false)),
            storyboard_mode,
            storyboard_stats: RefCell::new(ReplayStats::default()),
            primary: RefCell::new(None),
            wake_pending: Arc::new(AtomicBool::new(false)),
        });
        let shell_for_anchor = Rc::downgrade(&shell);
        let act_widget = shell.act_menu.widget();
        shell.act_menu.set_anchor_provider(move || {
            let Some(shell) = shell_for_anchor.upgrade() else {
                return act_menu::AnchorContext::default();
            };
            let metrics = shell.editor.cell_metrics();
            let origin = shell
                .editor
                .widget()
                .compute_point(&act_widget, &gtk::graphene::Point::new(0.0, 0.0))
                .map(|p| (f64::from(p.x()), f64::from(p.y())));
            let caret_view = if shell.composer_focused() {
                shell
                    .agent_chat
                    .as_ref()
                    .and_then(|s| s.as_chat())
                    .map(|c| c.composer().editor_view().clone())
            } else {
                shell.editor.active_view()
            };
            let caret_rect = caret_view.and_then(|view| {
                let rect = view.caret_rect()?;
                let pt = view.compute_point(
                    &act_widget,
                    &gtk::graphene::Point::new(rect.x() as f32, rect.y() as f32),
                )?;
                Some((
                    f64::from(pt.x()),
                    f64::from(pt.y()),
                    f64::from(rect.width()),
                    f64::from(rect.height()),
                ))
            });
            act_menu::AnchorContext {
                editor_origin: origin,
                cell_w: metrics.cell_w,
                pitch: metrics.pitch,
                caret_rect,
            }
        });
        for popup in &popover_popups {
            let weak_shell = Rc::downgrade(&shell);
            let popup_widget = popup.widget();
            let follows_caret = popup.kind() == minga_gtk::surface::SurfaceKind::Completion;
            if follows_caret {
                let popup_widget = popup_widget.downgrade();
                shell.editor.connect_caret(move |_, _| {
                    if let Some(widget) = popup_widget.upgrade()
                        && widget.is_visible()
                        && let Some(overlay) = widget.parent()
                    {
                        overlay.queue_allocate();
                    }
                });
            }
            popup.set_anchor_provider(move || {
                let Some(shell) = weak_shell.upgrade() else {
                    return minga_gtk::surface::popover_card::AnchorMetrics::default();
                };
                let parent = popup_widget.parent();
                if follows_caret
                    && let Some(parent) = &parent
                    && let Some(view) = shell.editor.active_view()
                    && let Some(rect) = view.caret_rect()
                    && let Some(point) = view.compute_point(
                        parent,
                        &gtk::graphene::Point::new(rect.x() as f32, rect.y() as f32),
                    )
                {
                    return minga_gtk::surface::popover_card::AnchorMetrics {
                        caret: Some(gdk::Rectangle::new(
                            point.x().round() as i32,
                            point.y().round() as i32,
                            rect.width(),
                            rect.height(),
                        )),
                        ..Default::default()
                    };
                }
                let metrics = shell.editor.cell_metrics();
                let (origin_x, origin_y) = parent
                    .and_then(|parent| {
                        shell
                            .editor
                            .widget()
                            .compute_point(&parent, &gtk::graphene::Point::new(0.0, 0.0))
                    })
                    .map_or((0.0, 0.0), |p| (f64::from(p.x()), f64::from(p.y())));
                minga_gtk::surface::popover_card::AnchorMetrics {
                    cell_width: metrics.cell_w,
                    cell_height: metrics.pitch,
                    origin_x,
                    origin_y,
                    caret: None,
                }
            });
        }
        shell.install_keys();
        if !storyboard_mode {
            PUMP.with(|pump| *pump.borrow_mut() = Some(Rc::downgrade(&shell)));
            let open_shell = Rc::downgrade(&shell);
            DesktopNotifications::install_action(app, move |identity| {
                let Some(shell) = open_shell.upgrade() else {
                    return;
                };
                shell.window.present();
                if let Some(identity) = identity {
                    shell
                        .sink
                        .action(GuiAction::AgentNotificationOpen { identity });
                }
            });
            shell.install_window_signals();
        }
        let weak = Rc::downgrade(&shell);
        shell.editor.connect_grid(move |grid| {
            if let Some(shell) = weak.upgrade() {
                shell.grid_changed(grid);
            }
        });
        shell.window.present();
        shell
    }

    /// Opens the connection with the first grid, and reports every later one as `resize`.
    fn grid_changed(self: &Rc<Self>, grid: GridSize) {
        if let Some(chat) = &self.agent_chat {
            chat.set_pane_metrics(self.editor.cell_metrics(), Some(grid));
        }
        if let Some(peek) = &self.agent_peek {
            peek.set_pane_metrics(self.editor.cell_metrics(), Some(grid));
        }
        self.task_review
            .set_pane_metrics(self.editor.cell_metrics(), Some(grid));
        if self.storyboard_mode {
            return;
        }
        if self.connection.borrow().is_some() {
            self.send(&Outbound::Resize(Resize {
                width: grid.cols,
                height: grid.rows,
                text_inset: None,
            }));
            return;
        }
        if self.halted.get() || self.exit_requested.get() {
            return;
        }
        let wake_pending = Arc::clone(&self.wake_pending);
        let wake = move || {
            if !wake_pending.swap(true, Ordering::AcqRel) {
                glib::MainContext::default().invoke_with_priority(glib::Priority::DEFAULT, || {
                    PUMP.with(|pump| {
                        let shell = pump.borrow().as_ref().and_then(|w| w.upgrade());
                        if let Some(shell) = shell {
                            shell.pump();
                        }
                    })
                });
            }
        };
        match Connection::open(std::io::stdin(), std::io::stdout(), ready(grid), wake) {
            Ok(connection) => *self.connection.borrow_mut() = Some(connection),
            Err(error) => {
                glib::g_critical!("minga", "could not start the connection: {error}");
                self.app.quit();
            }
        }
    }

    fn send(&self, message: &Outbound) -> bool {
        self.connection
            .borrow()
            .as_ref()
            .is_some_and(|c| c.send(message).is_ok())
    }

    /// Delivers every item the reader has ready, one at a time.
    fn pump(self: &Rc<Self>) {
        self.wake_pending.store(false, Ordering::Release);
        loop {
            let step = {
                let connection = self.connection.borrow();
                let Some(connection) = connection.as_ref() else {
                    return;
                };
                connection.deliver(|item| self.handle(item))
            };
            match step {
                Step::Handled if self.exit_requested.get() => break,
                Step::Handled => {}
                Step::Idle => break,
                Step::Ended(end) => {
                    self.end(Some(end));
                    return;
                }
            }
        }
        if self.exit_requested.get() {
            self.end(None);
        }
    }

    /// One item from the connection: the status to queue, and what to do once it is queued.
    fn handle(self: &Rc<Self>, item: Delivery) -> Handled<Box<dyn FnOnce()>> {
        if let Delivery::Commands(commands) = &item {
            if let Some(probe_epoch) = commands.iter().rev().find_map(|cmd| match cmd {
                Command::ResetProbe(probe) => Some(probe.epoch),
                _ => None,
            }) {
                let remaining: Vec<Effect> = commands
                    .iter()
                    .filter(|cmd| !matches!(cmd, Command::ResetProbe(_)))
                    .filter_map(effect_of)
                    .collect();
                apply_reset_probe_state(
                    &mut self.model.borrow_mut(),
                    &mut self.resync_state.borrow_mut(),
                    &self.halted,
                );
                self.assets.reset();
                self.extension_focus.borrow_mut().reset_connection();
                self.editor.set_link_cursor(false);
                if let Some(home_panel) = &self.home_panel {
                    home_panel.reset_home_connection_state();
                }
                if let Some(chat) = &self.agent_chat {
                    chat.reset_connection_state();
                }
                let had_retry_focus = self.resync.hide();
                self.error.hide();
                self.notice.hide();
                let grid = self
                    .editor
                    .grid()
                    .unwrap_or(GridSize { cols: 80, rows: 24 });
                let ready_msg = Outbound::Ready(ready_with_epoch(grid, probe_epoch));
                let foreground = self.window.widget().is_active();
                let shell = Rc::clone(self);
                return Handled::with_effects(
                    Some(ready_msg),
                    Box::new(move || {
                        shell.send(&Outbound::FrontendForeground(FrontendForeground {
                            foreground,
                        }));
                        shell.run_effects(remaining);
                        shell.present();
                        if had_retry_focus {
                            shell.restore_primary_focus();
                        }
                    }),
                );
            }
            if self.halted.get() {
                return Handled::with_effects(None, Box::new(|| {}));
            }
            // Outside a transaction only the sanctioned out-of-band commands do anything; they run at once.
            let effects: Vec<Effect> = commands.iter().filter_map(effect_of).collect();
            let shell = Rc::clone(self);
            return Handled::with_effects(None, Box::new(move || shell.run_effects(effects)));
        }
        if self.halted.get() {
            return Handled::with_effects(None, Box::new(|| {}));
        }
        if let Delivery::Failed(failure) = &item
            && !matches!(failure.cause, FailureCause::ResourcePolicy)
        {
            let msg = format!("{:?}", failure.cause);
            glib::g_warning!("minga", "could not decode from the BEAM: {msg}");
            self.storyboard_stats.borrow_mut().decode_failures.push(msg);
        }
        if let Some(incoming_gen) = delivery_generation(&item) {
            self.resync_state
                .borrow_mut()
                .observe_generation(incoming_gen);
        }
        let keyframe_incoming =
            matches!(&item, Delivery::Frame(frame) if frame.begin.base_frame_seq == 0);
        let had_committed = {
            let model = self.model.borrow();
            model.committed().identity().is_some() || !model.committed().windows().is_empty()
        };
        let chrome = self.chrome.borrow().clone();
        let (status, staged) = self
            .model
            .borrow_mut()
            .handle_checked(&item, |next, frame| chrome.stage(next, frame));
        if let Some(Outbound::FrameRejected(rejected)) = &status {
            let message = format!(
                "minga-gtk rejected frame {} of generation {}: reason {}",
                rejected.frame_seq, rejected.generation, rejected.reason
            );
            glib::g_warning!("minga", "{message}");
            {
                let mut stats = self.storyboard_stats.borrow_mut();
                stats.frames_rejected += 1;
                stats.rejection_reasons.push(message.clone());
            }
            self.send(&Outbound::LogMessage(LogMessage {
                level: 1,
                message: message.into_bytes(),
            }));
        }
        let resync_outcome = {
            let mut resync = self.resync_state.borrow_mut();
            update_resync_state(
                &mut resync,
                status.as_ref(),
                keyframe_incoming && staged.is_some(),
                had_committed,
            )
        };
        match resync_outcome {
            ResyncOutcome::Unchanged => {}
            ResyncOutcome::SyncOverlay => {
                if !self.halted.get() {
                    self.error.hide();
                }
                self.notice.hide();
                self.resync.sync(&self.resync_state.borrow());
            }
            ResyncOutcome::Cleared => {
                let had_retry_focus = self.resync.hide();
                if !self.halted.get() {
                    self.error.hide();
                }
                self.notice.hide();
                if had_retry_focus {
                    self.restore_primary_focus();
                }
            }
            ResyncOutcome::TerminalWithCommitted(message) => {
                let had_retry_focus = self.resync.hide();
                self.notice.show(message);
                if had_retry_focus {
                    self.restore_primary_focus();
                }
            }
            ResyncOutcome::TerminalFirstFrame(message) => {
                let had_retry_focus = self.resync.hide();
                self.error.show(message);
                if had_retry_focus {
                    self.restore_primary_focus();
                }
            }
        }
        let Some(staged) = staged else {
            return Handled::with_effects(status, Box::new(|| {}));
        };
        self.storyboard_stats.borrow_mut().frames_committed += 1;
        *self.chrome.borrow_mut() = staged.chrome;
        #[cfg(feature = "visible-response")]
        if let Delivery::Frame(frame) = &item {
            minga_gtk::response::commit(
                frame.begin.generation,
                frame.begin.frame_seq,
                frame.commit.input_seq,
                self.chrome
                    .borrow()
                    .is_open(minga_gtk::surface::SurfaceKind::WhichKey),
            );
        }
        let effects = staged.effects;
        let shell = Rc::clone(self);
        Handled::with_effects(
            status,
            Box::new(move || {
                shell.run_effects(effects);
                shell.present();
                shell.settle_extension_escape();
            }),
        )
    }

    fn run_effects(&self, effects: Vec<Effect>) {
        for effect in effects {
            match effect {
                Effect::Title(title) => self.window.set_title(&title),
                // The window and editor backgrounds come from the theme's roles and editor slots, which carry this colour too.
                Effect::WindowBackground(_) => {}
                Effect::Clipboard { target, text } => match target {
                    ClipboardTarget::General => {
                        self.window.widget().clipboard().set_text(&text);
                        if let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) {
                            chat.transcript_view().confirm_pending_copy();
                        }
                    }
                    // Linux has no find pasteboard.
                    ClipboardTarget::Find => {}
                },
                Effect::Font(font) => {
                    {
                        let mut state = self.font.borrow_mut();
                        let name = String::from_utf8_lossy(&font.name).into_owned();
                        state.family = if name.is_empty() {
                            PRIMARY_FAMILY.to_string()
                        } else {
                            name
                        };
                        if font.size > 0 {
                            state.size = f64::from(font.size);
                        }
                    }
                    self.apply_font();
                }
                Effect::FontFallback(families) => {
                    self.font.borrow_mut().fallback = families;
                    self.apply_font();
                }
                Effect::ProtocolError(message) => {
                    self.halted.set(true);
                    self.storyboard_stats
                        .borrow_mut()
                        .protocol_errors
                        .push(message.clone());
                    self.error.show(&message);
                }
                Effect::QuitResponse(response) => {
                    let outcome = self.quit.borrow_mut().receive(&response);
                    if let QuitOutcome::Notice(text) = outcome {
                        self.notice.show(&text);
                    }
                }
                Effect::AgentDesktopNotification(notification) => {
                    if !self.storyboard_mode {
                        self.notifications
                            .borrow_mut()
                            .receive(&notification, Some(&self.app));
                    }
                }
                Effect::NeedsYouCount(count) => {
                    self.notifications.borrow_mut().set_needs_you_count(count);
                    self.window.set_needs_you_count(count);
                }
                Effect::ResetProbe { .. } => {}
                Effect::Shutdown => self.exit_requested.set(true),
                // The Linux app hosts no frontend extension runtimes, so a message for one has no reader.
                Effect::ExtensionRuntime(_) => {}
                // The editor reads a frame's registered fonts from the committed model (`apply_font`).
                Effect::RegisterFont(_) => {}
                Effect::DropResult(result) => {
                    if (result.drop_id & home::HOME_DROP_ID_MASK) != 0
                        && (result.drop_id & 0x8000_0000) == 0
                        && let Some(home_panel) = &self.home_panel
                    {
                        home_panel.handle_home_drop_result(&result);
                    } else if let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat())
                        && (result.drop_id & 0x8000_0000) == 0
                    {
                        chat.handle_drop_result(&result);
                    } else {
                        let text = minga_gtk::editor::columns::checked_text(&result.announcement);
                        if !text.is_empty() {
                            self.window
                                .widget()
                                .announce(text.as_ref(), gtk::AccessibleAnnouncementPriority::High);
                        }
                    }
                }
                Effect::AssetPut(chunk) => self.assets.put_chunk(&chunk),
                Effect::AssetRelease(release) => self.assets.release(&release),
                Effect::InlineObjectAssets(bindings) => self.assets.set_bindings(&bindings),
                Effect::InlineObjectPreview(preview) => {
                    if let Some(chat) = &self.agent_chat {
                        chat.handle_inline_object_preview(&preview);
                    }
                }
                Effect::MessageImages(images) => self.assets.set_message_images(&images),
                Effect::LinkCursor(active) => self.editor.set_link_cursor(active),
                Effect::FileLocation(action) => {
                    let notice = self.notice.clone();
                    let sink = self.sink.clone();
                    minga_gtk::shell::file_location::execute(&action, move |msg| {
                        notice.show(&msg);
                        sink.log_warning(&msg);
                    });
                }
                // The Linux shell has no presentation receipts yet.
                Effect::PresentationOperation(_) => {}
                Effect::FileDialog(request) => self.present_file_dialog(request),
            }
        }
    }

    fn present_file_dialog(&self, request: GuiRequest) {
        if self.file_dialog_active.get() || request.request_type != RequestType::AttachFiles {
            self.sink.action(GuiAction::FileDialogResult {
                request_id: request.request_id,
                outcome: FileDialogOutcome::Cancel,
            });
            return;
        }

        let initiating_chat = self.agent_chat.as_ref().and_then(|s| s.as_chat());
        let initiating_presentation = initiating_chat.map(|c| c.composer().prompt_presentation());
        let composer_was_focused =
            initiating_chat.is_some_and(|c| c.composer().editor_view().has_focus());
        let initiating_input_focused = self
            .model
            .borrow()
            .committed()
            .conversation()
            .chat()
            .input_focused;
        let should_restore_focus = composer_was_focused || initiating_input_focused;

        let dialog = gtk::FileDialog::builder()
            .title("Attach files")
            .accept_label("Attach")
            .modal(true)
            .build();
        if let Ok(suggested) = std::str::from_utf8(&request.suggested_path)
            && !suggested.is_empty()
            && suggested.starts_with('/')
            && std::path::Path::new(suggested).is_dir()
        {
            dialog.set_initial_folder(Some(&gio::File::for_path(suggested)));
        }

        self.file_dialog_active.set(true);
        let active_flag = Rc::clone(&self.file_dialog_active);
        let sink = self.sink.clone();
        let request_id = request.request_id;
        dialog.open_multiple(
            Some(self.window.widget()),
            None::<&gio::Cancellable>,
            move |result| {
                active_flag.set(false);
                let outcome = match result {
                    Ok(list) => {
                        let mut paths = Vec::new();
                        for idx in 0..list.n_items() {
                            if let Some(obj) = list.item(idx)
                                && let Ok(file) = obj.downcast::<gio::File>()
                                && let Some(path) = file.path()
                            {
                                paths.push(path.as_os_str().as_encoded_bytes().to_vec());
                            }
                        }
                        if paths.is_empty() {
                            FileDialogOutcome::Cancel
                        } else {
                            FileDialogOutcome::Open(paths)
                        }
                    }
                    Err(_) => FileDialogOutcome::Cancel,
                };
                sink.action(GuiAction::FileDialogResult {
                    request_id,
                    outcome,
                });

                if should_restore_focus
                    && let Some(initiating_pres) = initiating_presentation
                    && let Some(shell) =
                        PUMP.with(|p| p.borrow().as_ref().and_then(|w| w.upgrade()))
                {
                    shell.restore_composer_focus_if_active(initiating_pres);
                }
            },
        );
    }

    fn restore_composer_focus_if_active(&self, initiating_presentation: u64) {
        let Some(chat_surface) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) else {
            return;
        };
        let composer = chat_surface.composer();
        let focus_is_agent = self.chrome.borrow().focus().is_some_and(|f| f.surface == 2);
        let same_active_chat = {
            let model = self.model.borrow();
            let chat = model.committed().conversation().chat();
            chat.visible
                && chat.input_focused
                && chat.prompt_presentation == initiating_presentation
                && composer.prompt_presentation() == initiating_presentation
        };
        if focus_is_agent
            && initiating_presentation != 0
            && same_active_chat
            && composer.widget().is_visible()
            && composer.editor_view().is_mapped()
        {
            composer.editor_view().grab_focus();
        }
    }

    /// The editor font: the `set_font` family with the `set_font_fallback` families after it, the registered fonts, and the committed line spacing.
    fn apply_font(&self) {
        let state = self.font.borrow().clone();
        let mut family = state.family;
        for fallback in &state.fallback {
            family.push_str(", ");
            family.push_str(fallback);
        }
        // The text sits on a cell grid, so a family this machine lacks (the default Menlo, on most Linux systems) must fall to a monospaced font, not to fontconfig's proportional default.
        family.push_str(", ");
        family.push_str(PRIMARY_FAMILY);
        let registered = self
            .model
            .borrow()
            .committed()
            .fonts()
            .values()
            .map(|f| (f.id, f.family.to_string()))
            .collect();
        let line_spacing = self.chrome.borrow().line_spacing();
        let font_spec = FontSpec {
            family,
            size_px: state.size,
            line_spacing,
            registered,
        };
        self.editor.set_font(font_spec.clone());
        if let Some(chat) = &self.agent_chat {
            chat.set_font(font_spec.clone());
            chat.set_pane_metrics(self.editor.cell_metrics(), self.editor.grid());
        }
        if let Some(peek) = &self.agent_peek {
            peek.set_pane_metrics(self.editor.cell_metrics(), self.editor.grid());
        }
        self.task_review.set_font(font_spec);
        self.task_review
            .set_pane_metrics(self.editor.cell_metrics(), self.editor.grid());
    }

    /// Presents the published model to every surface.
    fn present(&self) {
        self.presenting.set(true);
        {
            let model = self.model.borrow();
            let chat = model.committed().conversation().chat();
            self.last_focused_composer_is_cua
                .set(agent::drop::composer_is_cua_from_hints(
                    chat,
                    self.last_focused_composer_is_cua.get(),
                ));
        }
        self.apply_theme();
        self.apply_font();
        if let Some(chat) = &self.agent_chat {
            chat.set_pane_metrics(self.editor.cell_metrics(), self.editor.grid());
        }
        if let Some(peek) = &self.agent_peek {
            peek.set_pane_metrics(self.editor.cell_metrics(), self.editor.grid());
        }
        self.task_review
            .set_pane_metrics(self.editor.cell_metrics(), self.editor.grid());
        let picker_had_focus = self.picker.query_has_focus();
        let modal_was_open = self.new_project_modal.owns_input() || self.onboarding.owns_input();
        let panel_had_focus = self
            .panel_focus_targets()
            .into_iter()
            .flatten()
            .any(panels::Panel::focus_inside)
            || self.file_tree.focus_inside();
        let (switcher_open, picker_owns_focus, focus_surface) = {
            let model = self.model.borrow();
            let chrome = self.chrome.borrow();
            let presented = Presented {
                committed: model.committed(),
                chrome: &chrome,
            };
            for surface in &self.surfaces {
                surface.present(presented);
            }
            self.new_project_modal.present(&chrome);
            self.onboarding.present(&chrome);
            (
                chrome.is_switcher_open(),
                chrome.picker_query_owns_focus(),
                chrome.focus().map(|f| f.surface),
            )
        };
        // Bottom Switcher docks in the TasksDrawer slot when open; hiding drawers_box preserves drawer state across Switcher toggles without showing two bottom drawers at once.
        self.drawers_box.set_visible(!switcher_open);
        focus::reconcile_post_present_focus(
            focus::PostPresentFocus {
                picker_owns_focus,
                picker_had_focus,
                modal_was_open,
                resync_retry_has_focus: self.resync.retry_has_focus(),
                focus_surface,
                agent_composer_focused: self.composer_focused(),
                picker: &self.picker,
                new_project_modal: &self.new_project_modal,
                onboarding: &self.onboarding,
                home_panel: self.home_panel.as_deref(),
            },
            || {
                if let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) {
                    chat.composer().editor_view().grab_focus();
                }
            },
            || {
                self.restore_editor_or_chat_focus();
            },
        );
        if panel_had_focus
            && !picker_owns_focus
            && !self.resync.retry_has_focus()
            && !self
                .sidebar_panel
                .as_deref()
                .is_some_and(panels::Panel::has_pending_focus)
            && self
                .window
                .widget()
                .root()
                .and_then(|r| r.focus())
                .is_none()
            && let Some(view) = self.editor.active_view()
        {
            view.grab_focus();
        }
        if self.committed_owner_blocks_panel_focus() {
            let panel_focused = self
                .panel_focus_targets()
                .into_iter()
                .flatten()
                .any(panels::Panel::focus_inside);
            if self
                .sidebar_panel
                .as_deref()
                .is_some_and(panels::Panel::has_pending_focus)
                && let Some(sidebar) = self.sidebar_panel.as_deref()
            {
                sidebar.clear_pending_focus();
            }
            let extension_can_keep_focus = self.local_extension_focus().is_some();
            if panel_focused && !extension_can_keep_focus {
                self.restore_primary_focus();
            }
        }
        self.presenting.set(false);
        self.sync_extension_focus();
        self.update_primary();
        // A composition whose target the frame moved away from is cancelled, as macOS's `cancelIMECompositionIfTargetChanged` does after each applied frame, and the preedit follows the active pane.
        self.ime().check_target();
        self.sync_im_cursor();
    }

    /// Recolours the whole window from a new committed theme: the stylesheet's roles and the editor's slots.
    fn apply_theme(&self) {
        let model = self.model.borrow();
        let theme = model.committed().theme();
        if theme.colors().is_empty() || self.theme.borrow().as_ref() == Some(theme) {
            return;
        }
        let roles = RoleColors::from_fn(|role: ColorRole| {
            theme
                .color(role.slot())
                .map(minga_gtk::editor::theme::rgb24)
                .unwrap_or_else(|| self.default_roles.get(role))
        });
        if let Some(stylesheet) = &self.stylesheet {
            stylesheet.set_roles(&roles);
        }
        let slots = GuiTheme {
            slots: theme
                .colors()
                .iter()
                .map(|c| ThemeSlot {
                    slot_id: c.slot,
                    r: (c.rgb >> 16) as u8,
                    g: (c.rgb >> 8) as u8,
                    b: c.rgb as u8,
                })
                .collect(),
        };
        let editor_theme = EditorTheme::from_gui_theme(&roles, &slots);
        self.editor.set_theme(editor_theme.clone());
        self.task_review.set_theme(roles.clone());
        if let Some(chat) = &self.agent_chat {
            chat.set_theme(roles.clone(), editor_theme.clone());
        }
        if let Some(peek) = &self.agent_peek {
            peek.set_theme(roles, editor_theme);
        }
        *self.theme.borrow_mut() = Some(theme.clone());
    }

    fn panel_focus_targets(&self) -> [Option<&panels::Panel>; 3] {
        [
            self.sidebar_panel.as_deref(),
            self.edit_timeline_panel.as_deref(),
            self.extension_panels.as_deref(),
        ]
    }

    fn committed_owner_blocks_panel_focus(&self) -> bool {
        let chrome = self.chrome.borrow();
        let act_menu_visible = chrome.act_menu().is_some_and(|m| m.visible != 0);
        let which_key_open = chrome.which_key_panel().is_some();
        let minibuffer_open = chrome.minibuffer().is_some();
        focus_owner_blocks_panel_focus(
            chrome.focus(),
            act_menu_visible,
            which_key_open,
            minibuffer_open,
        )
    }

    fn local_extension_focus(&self) -> Option<LocalExtensionFocus> {
        if !self.window.widget().is_active()
            || self.halted.get()
            || self.resync.retry_has_focus()
            || self.new_project_modal.owns_input()
            || self.onboarding.owns_input()
        {
            return None;
        }
        let chrome = self.chrome.borrow();
        if focus_owner_blocks_panel_focus(
            chrome.focus(),
            chrome.act_menu().is_some_and(|menu| menu.visible != 0),
            // A which-key sequence may continue without moving native focus.
            false,
            chrome.minibuffer().is_some(),
        ) {
            return None;
        }
        if let Some((offer, root)) = self
            .extension_panels
            .as_deref()
            .and_then(panels::Panel::extension_card_keyboard_focus)
        {
            return Some(LocalExtensionFocus {
                class: ExtensionFocusClass::Card,
                offer,
                root,
            });
        }
        self.sidebar_panel
            .as_deref()
            .and_then(|panel| panel.extension_rail_keyboard_focus(&chrome))
            .map(|(offer, root)| LocalExtensionFocus {
                class: ExtensionFocusClass::Rail,
                offer,
                root,
            })
    }

    fn sync_extension_focus(&self) {
        if !self.presenting.get() {
            self.extension_focus
                .borrow_mut()
                .observe(self.local_extension_focus(), &self.sink);
        }
    }

    fn settle_extension_escape(&self) {
        let released = self
            .extension_focus
            .borrow_mut()
            .settle_escape(&self.chrome.borrow());
        if released {
            self.restore_editor_or_chat_focus();
        }
    }

    fn restore_focus_from_panel(&self) {
        let structured_sidebar_focused = {
            let chrome = self.chrome.borrow();
            chrome
                .structured_lists_for(StructuredListSurface::ExtensionSidebar)
                .chain(chrome.structured_list(StructuredListSurface::Observatory))
                .any(|list| list.visible() && list.drawer.focused != 0)
        };
        if structured_sidebar_focused
            && !self.editor.request_active_focus()
            && let Some(target) = self.chrome.borrow().agent_pane_target()
        {
            self.sink.action(GuiAction::FocusWindow {
                window_id: target.window_id,
                generation: target.generation,
            });
        }
        self.restore_primary_focus();
    }

    fn restore_editor_or_chat_focus(&self) {
        if let Some(view) = self.editor.active_view() {
            view.grab_focus();
        } else if let Some(chat) = self
            .agent_chat
            .as_ref()
            .and_then(|s| s.as_chat())
            .filter(|c| c.widget().is_visible())
        {
            chat.composer().editor_view().grab_focus();
        }
    }

    /// Selecting text sets the primary selection (`docs/design/linux.md`, "Keys").
    fn restore_primary_focus(&self) {
        if let Some(sidebar) = self.sidebar_panel.as_deref() {
            sidebar.clear_pending_focus();
        }
        focus::restore_primary_focus(
            self.chrome.borrow().picker_query_owns_focus(),
            &self.picker,
            &self.new_project_modal,
            self.home_panel.as_deref(),
            self.composer_focused(),
            || {
                if let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) {
                    chat.composer().editor_view().grab_focus();
                }
            },
            || {
                self.restore_editor_or_chat_focus();
            },
        );
    }

    fn update_primary(&self) {
        let Some(text) = self.editor.active_source().and_then(|s| s.selected_text()) else {
            *self.primary.borrow_mut() = None;
            return;
        };
        if self.primary.borrow().as_deref() == Some(text.as_str()) {
            return;
        }
        self.window.widget().primary_clipboard().set_text(&text);
        *self.primary.borrow_mut() = Some(text);
    }

    /// Replays a BEAM-recorded length-prefixed packet stream offline and returns frame statistics.
    pub(crate) fn replay_storyboard(
        self: &Rc<Self>,
        bytes: Vec<u8>,
    ) -> Result<ReplayStats, String> {
        let context = glib::MainContext::default();
        let map_deadline = Instant::now() + std::time::Duration::from_secs(10);
        let wake_timer = glib::timeout_add_local(std::time::Duration::from_millis(50), || {
            glib::ControlFlow::Continue
        });
        while !self.window.widget().is_mapped() || self.editor.grid().is_none() {
            if Instant::now() >= map_deadline {
                wake_timer.remove();
                return Err("timed out waiting for Storyboard window initial grid".to_string());
            }
            context.iteration(true);
        }
        wake_timer.remove();

        *self.storyboard_stats.borrow_mut() = ReplayStats::default();
        let grid = self
            .editor
            .grid()
            .unwrap_or(GridSize { cols: 80, rows: 24 });
        let connection = Connection::open(
            std::io::Cursor::new(bytes),
            std::io::sink(),
            ready(grid),
            || glib::MainContext::default().invoke_with_priority(glib::Priority::DEFAULT, || {}),
        )
        .map_err(|e| format!("could not open replay stream: {e}"))?;

        let replay_deadline = Instant::now() + std::time::Duration::from_secs(15);
        let guard_timer = glib::timeout_add_local(std::time::Duration::from_millis(50), || {
            glib::ControlFlow::Continue
        });
        let result = loop {
            match connection.deliver(|item| self.handle(item)) {
                Step::Handled => continue,
                Step::Idle => {
                    if Instant::now() >= replay_deadline {
                        break Err("timed out replaying Storyboard packet stream".to_string());
                    }
                    context.iteration(true);
                }
                Step::Ended(TransportEnd::InputEnded) => {
                    connection.finish();
                    break Ok(self.storyboard_stats.borrow().clone());
                }
                Step::Ended(other) => {
                    break Err(format!("replay stream ended unexpectedly: {other:?}"));
                }
            }
        };
        guard_timer.remove();
        while context.iteration(false) {}
        result
    }

    /// The connection ended, or the BEAM asked the app to stop: exit, as the macOS app does.
    fn end(&self, end: Option<TransportEnd>) {
        if self.storyboard_mode {
            return;
        }
        self.notifications
            .borrow_mut()
            .retire_connection(Some(&self.app));
        self.window.set_needs_you_count(0);
        let connection = self.connection.borrow_mut().take();
        if let Some(connection) = connection {
            match end {
                // The reader has stopped or will not be waited for, so this only lets the writer send what is queued.
                Some(TransportEnd::InputEnded | TransportEnd::WriteFailed(_)) => {
                    connection.finish()
                }
                // After `renderer_shutdown` the BEAM may keep stdin open, and a read error leaves nothing to drain: stop without waiting.
                _ => drop(connection),
            }
        }
        self.exit_requested.set(true);
        self.app.quit();
    }

    fn install_window_signals(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.window.widget().connect_focus_widget_notify(move |_| {
            if let Some(shell) = weak.upgrade() {
                shell.sync_extension_focus();
            }
        });
        let weak = Rc::downgrade(self);
        self.window.widget().connect_close_request(move |_| {
            let Some(shell) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            if shell.connection.borrow().is_none() || shell.halted.get() {
                return glib::Propagation::Proceed;
            }
            // The BEAM decides; the window stays until the BEAM ends the connection.
            let request = shell.quit.borrow_mut().begin();
            if let Some(request_id) = request
                && !shell.send(&Outbound::ApplicationQuitRequest(ApplicationQuitRequest {
                    request_id,
                }))
            {
                shell.quit.borrow_mut().failed();
                shell
                    .notice
                    .show("Minga could not reach the editor core. Quit was cancelled.");
            }
            glib::Propagation::Stop
        });
        let weak = Rc::downgrade(self);
        self.window
            .widget()
            .connect_is_active_notify(move |window| {
                let Some(shell) = weak.upgrade() else { return };
                let active = window.is_active();
                shell.window.set_active(active);
                if active {
                    shell.ime().focus_in();
                } else {
                    shell.extension_focus.borrow_mut().retire_space(&shell.sink);
                    shell.ime().focus_out();
                }
                shell.sync_extension_focus();
                shell.send(&Outbound::FrontendForeground(FrontendForeground {
                    foreground: active,
                }));
            });
    }

    fn install_keys(self: &Rc<Self>) {
        let keys = gtk::EventControllerKey::new();
        // Capture, so Tab and the other keys GTK would use for focus navigation reach the BEAM first.
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        // The shell filters keys through the input method itself (`Ime::key_pressed`), so a key's handling starts at one point.
        self.im.set_client_widget(Some(self.window.widget()));
        let owner = Rc::downgrade(self);
        let preedit = Rc::downgrade(self);
        let commit = Rc::downgrade(self);
        let ime = Ime::connect(
            &self.im,
            move || {
                owner
                    .upgrade()
                    .map_or(CommitOwner::Unknown, |s| s.commit_owner())
            },
            move |text| {
                if let Some(shell) = preedit.upgrade() {
                    if shell.composer_focused() {
                        shell.editor.set_preedit(None);
                        if let Some(chat) = &shell.agent_chat {
                            chat.set_preedit(text);
                        }
                    } else {
                        if let Some(chat) = &shell.agent_chat {
                            chat.set_preedit(None);
                        }
                        shell.editor.set_preedit(text);
                    }
                }
            },
            move |routed| {
                let Some(shell) = commit.upgrade() else {
                    return;
                };
                if shell.halted.get() {
                    return;
                }
                shell.notice.hide();
                if let Some(routed) = routed {
                    shell.commit(routed);
                }
            },
        );
        let _ = self.ime.set(ime);
        // The active editor or composer draws the preedit at its caret, and the input method's candidate window follows that caret.
        let weak = Rc::downgrade(self);
        self.editor.connect_caret(move |view, rect| {
            let Some(shell) = weak.upgrade() else { return };
            if shell.composer_focused() {
                return;
            }
            shell.update_im_cursor_for(view, rect);
        });
        if let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) {
            let weak = Rc::downgrade(self);
            chat.composer().connect_caret(move |view, rect| {
                let Some(shell) = weak.upgrade() else { return };
                if !shell.composer_focused() {
                    return;
                }
                shell.update_im_cursor_for(view, rect);
            });
        }

        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |controller, keyval, keycode, state| {
            let Some(shell) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            shell.sync_extension_focus();
            let extension_focused = shell.extension_focus.borrow().has_local_focus();
            if let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat())
                && chat.handle_preview_key(keyval, state)
            {
                return glib::Propagation::Stop;
            }
            if let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat())
                && let Some(propagation) = chat.handle_changes_popover_key(keyval)
            {
                if propagation == glib::Propagation::Stop {
                    shell.restore_primary_focus();
                }
                return propagation;
            }
            if let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat())
                && let Some(propagation) = chat.handle_model_popover_key(keyval, state)
            {
                return propagation;
            }
            let ctx = shell.window_capture_context();
            let press = keys::WindowKeyPress {
                controller,
                keyval,
                keycode,
                state,
                require_event_for_translate: cfg!(feature = "visible-response"),
            };
            if let Some(propagation) = keys::route_window_capture_key(
                &ctx,
                press,
                || shell.restore_primary_focus(),
                |codepoint, modifiers| {
                    shell.send_key(codepoint, modifiers);
                },
            ) {
                return propagation;
            }
            if shell
                .file_tree
                .owns_edit_keyboard(shell.chrome.borrow().focus())
            {
                if keyval == gdk::Key::Escape && !state.contains(gdk::ModifierType::SHIFT_MASK) {
                    shell.sink.action(GuiAction::FileTreeEditCancel);
                    return glib::Propagation::Stop;
                }
                return glib::Propagation::Proceed;
            }
            let panel_keys_allowed = !shell.committed_owner_blocks_panel_focus();
            if panel_keys_allowed
                && let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat())
                && let Some(propagation) = chat.handle_model_pill_key(keyval, state)
            {
                return propagation;
            }
            if panel_keys_allowed && shell.file_tree.focus_inside() {
                let has_chord = state.intersects(
                    gdk::ModifierType::CONTROL_MASK
                        | gdk::ModifierType::ALT_MASK
                        | gdk::ModifierType::SUPER_MASK,
                );
                if !has_chord {
                    if keyval == gdk::Key::F6
                        || (keyval == gdk::Key::Escape
                            && !state.contains(gdk::ModifierType::SHIFT_MASK))
                    {
                        shell.restore_focus_from_panel();
                        return glib::Propagation::Stop;
                    }
                    if shell.file_tree.beam_focused()
                        && matches!(
                            keyval,
                            gdk::Key::j | gdk::Key::k | gdk::Key::h | gdk::Key::l
                        )
                    {
                        // Vim motion chooses a BEAM row, not a GTK header control.
                        shell.restore_primary_focus();
                    }
                    if panels::panel_keeps_key(keyval, state)
                        || (keyval == gdk::Key::space
                            && !state.contains(gdk::ModifierType::SHIFT_MASK))
                    {
                        return glib::Propagation::Proceed;
                    }
                    if !shell.file_tree.beam_focused()
                        && (keyval.to_unicode().is_some()
                            || matches!(
                                keyval,
                                gdk::Key::BackSpace | gdk::Key::Delete | gdk::Key::KP_Delete
                            ))
                    {
                        return glib::Propagation::Stop;
                    }
                }
            }
            if panel_keys_allowed
                && let Some(propagation) = drawers::route_query_entry_key_press(
                    &shell.list_drawers,
                    || {
                        if let Some(view) = shell.editor.active_view() {
                            view.grab_focus();
                        }
                    },
                    keyval,
                    state,
                )
            {
                return propagation;
            }
            if extension_focused
                && matches!(
                    keys::route(keyval, None, state),
                    KeyRoute::Key {
                        codepoint: '\u{1b}',
                        modifiers: 0
                    }
                )
            {
                let mut focus = shell.extension_focus.borrow_mut();
                focus.cancel_space(&shell.sink);
                focus.send_key(&shell.sink, '\x1b', 0);
                return glib::Propagation::Stop;
            }
            if shell.extension_focus.borrow().space_gesture_active() {
                let mut focus = shell.extension_focus.borrow_mut();
                if panels::panel_keeps_key(keyval, state) {
                    focus.cancel_space(&shell.sink);
                } else {
                    let unshifted = keys::unshifted_key(
                        controller,
                        keycode,
                        cfg!(feature = "visible-response"),
                    );
                    match keys::route(keyval, unshifted, state) {
                        KeyRoute::Key {
                            codepoint,
                            modifiers,
                        } => {
                            focus.send_space_chord_key(&shell.sink, codepoint, modifiers);
                            return glib::Propagation::Stop;
                        }
                        KeyRoute::Copy | KeyRoute::Paste => focus.cancel_space(&shell.sink),
                        KeyRoute::Ignore => {}
                    }
                }
            }
            if let Some(codepoint) = minga_gtk::surface::popover_card::float_popup_dismiss_key(
                shell.chrome.borrow().popover_card(
                    minga_wire::generated::enums::PopoverCardSurface::FloatPopup,
                    0,
                ),
                keyval,
                state,
            ) {
                shell.send_key(codepoint, 0);
                return glib::Propagation::Stop;
            }
            let mut extra_chat_controls: Vec<gtk::Widget> = Vec::new();
            if let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat()) {
                if let Some(btn) = chat.peek_footer_button() {
                    extra_chat_controls.push(btn.upcast());
                }
                if let Some(btn) = chat.scratch_move_button() {
                    extra_chat_controls.push(btn.upcast());
                }
                if let Some(badge) = chat.working_folder_button() {
                    extra_chat_controls.push(badge.upcast());
                }
                if let Some(btn) = chat.model_pill_button() {
                    extra_chat_controls.push(btn.upcast());
                }
                if let Some(btn) = chat.context_pressure_button() {
                    extra_chat_controls.push(btn.upcast());
                }
                if let Some(btn) = chat.error_recovery_button() {
                    extra_chat_controls.push(btn.upcast());
                }
            }
            if let Some(peek) = shell.agent_peek.as_ref().and_then(|s| s.as_subagent_peek())
                && let Some(toggle) = peek.full_task_button()
            {
                extra_chat_controls.push(toggle.upcast());
            }
            if let Some(propagation) = panels::route_panel_key_press_with_extras(
                shell.panel_focus_targets(),
                &extra_chat_controls,
                || shell.restore_focus_from_panel(),
                keyval,
                state,
                extension_focused || panel_keys_allowed,
            ) {
                return propagation;
            }
            if keyval == gdk::Key::F6
                && !state.intersects(
                    gdk::ModifierType::CONTROL_MASK
                        | gdk::ModifierType::ALT_MASK
                        | gdk::ModifierType::SUPER_MASK,
                )
                && panel_keys_allowed
                && shell.file_tree.has_focusable_control()
                && shell.file_tree.focus_first_control()
            {
                return glib::Propagation::Stop;
            }
            if !extension_focused
                && let Some(event) = controller.current_event()
                && shell.ime().key_pressed(&event)
            {
                return glib::Propagation::Stop;
            }
            let unshifted =
                keys::unshifted_key(controller, keycode, cfg!(feature = "visible-response"));
            match keys::route(keyval, unshifted, state) {
                KeyRoute::Key {
                    codepoint,
                    modifiers,
                } => {
                    if !extension_focused
                        && codepoint == 'v'
                        && modifiers == keys::mods::CTRL
                        && shell.composer_focused()
                        && shell.last_focused_composer_is_cua.get()
                    {
                        shell.paste_from_clipboard();
                    } else if extension_focused {
                        shell.extension_focus.borrow_mut().send_key(
                            &shell.sink,
                            codepoint,
                            modifiers,
                        );
                    } else {
                        shell.send_key(codepoint, modifiers);
                    }
                }
                KeyRoute::Copy => {
                    if !shell.copy_selected_transcript_text() {
                        shell.sink.action(GuiAction::CmdCopy);
                    }
                }
                KeyRoute::Paste => {
                    shell.paste_from_clipboard();
                }
                KeyRoute::Ignore => {
                    if matches!(shell.commit_owner(), CommitOwner::Document { .. }) {
                        shell.editor.handle_modifier_key_event(keyval, state, true);
                    }
                    return glib::Propagation::Proceed;
                }
            }
            glib::Propagation::Stop
        });
        let weak = Rc::downgrade(self);
        keys.connect_key_released(move |controller, keyval, _, state| {
            if let Some(shell) = weak.upgrade() {
                if matches!(shell.commit_owner(), CommitOwner::Document { .. }) {
                    shell.editor.handle_modifier_key_event(keyval, state, false);
                }
                if keys::should_forward_key_release_to_ime(&shell.window_capture_context())
                    && !shell.extension_focus.borrow().has_local_focus()
                    && let Some(event) = controller.current_event()
                {
                    shell.ime().key_released(&event);
                }
            }
        });
        #[cfg(feature = "visible-response")]
        if !self.storyboard_mode {
            let drawer = self
                .surfaces
                .iter()
                .find(|s| s.kind() == minga_gtk::surface::SurfaceKind::WhichKey)
                .unwrap();
            minga_gtk::response::start(
                self.window.widget().clone(),
                self.editor.clone(),
                self.sink.clone(),
                keys.clone(),
                drawer.widget(),
            );
        }
        let weak = Rc::downgrade(self);
        keys::install_window_key_capture(self.window.widget(), keys, move |event| {
            let Some(shell) = weak.upgrade() else {
                return false;
            };
            if let keys::PhysicalSpaceEvent::Up { keycode }
            | keys::PhysicalSpaceEvent::Down {
                keycode,
                is_space: false,
                ..
            } = event
                && !shell.extension_focus.borrow().tracks_space_key(keycode)
            {
                return false;
            }
            shell.sync_extension_focus();
            let mut focus = shell.extension_focus.borrow_mut();
            match event {
                keys::PhysicalSpaceEvent::Down {
                    keycode,
                    is_space,
                    modifiers,
                } => focus.space_down(&shell.sink, keycode, is_space, modifiers),
                keys::PhysicalSpaceEvent::Up { keycode } => focus.space_up(&shell.sink, keycode),
            }
        });
    }

    fn picker_owns_query_input(&self) -> bool {
        self.chrome.borrow().picker_query_owns_focus() && self.picker.query_has_focus()
    }

    fn window_capture_context(&self) -> keys::WindowCaptureContext<'_> {
        keys::WindowCaptureContext {
            halted: self.halted.get(),
            picker_owns_query_input: self.picker_owns_query_input(),
            notice: &self.notice,
            resync: &self.resync,
            onboarding: &self.onboarding,
            new_project_modal: &self.new_project_modal,
            home_panel: self.home_panel.as_deref(),
        }
    }

    fn paste_from_clipboard(self: &Rc<Self>) {
        let initiated_paste = Rc::new(self.capture_composer_paste_target());
        let clipboard = self.window.widget().clipboard();
        let weak_text = Rc::downgrade(self);
        let weak_check = Rc::downgrade(self);
        let weak_img = Rc::downgrade(self);
        let weak_refuse = Rc::downgrade(self);
        let initiated_check = Rc::clone(&initiated_paste);
        let initiated_img = Rc::clone(&initiated_paste);
        agent::drop::acquire_clipboard_paste(
            &clipboard,
            move |text| {
                if let Some(shell) = weak_text.upgrade() {
                    shell.sink.paste(text);
                }
            },
            move || {
                let Some(shell) = weak_check.upgrade() else {
                    return false;
                };
                let Some((release_ctx, expected_pos)) = initiated_check.as_ref() else {
                    return false;
                };
                shell.composer_paste_target_matches(release_ctx, expected_pos.as_ref())
            },
            move |media_type, bytes| {
                if let Some(shell) = weak_img.upgrade()
                    && let Some((release_ctx, expected_pos)) = initiated_img.as_ref()
                    && let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat())
                {
                    chat.commit_pasted_raw_image(
                        release_ctx,
                        expected_pos.clone(),
                        media_type,
                        bytes,
                    );
                }
            },
            move |msg| {
                if let Some(shell) = weak_refuse.upgrade()
                    && let Some(chat) = shell.agent_chat.as_ref().and_then(|s| s.as_chat())
                {
                    chat.report_pasted_image_refusal(msg);
                }
            },
        );
    }

    fn composer_focused(&self) -> bool {
        let chrome = self.chrome.borrow();
        let model = self.model.borrow();
        let chat = model.committed().conversation().chat();
        agent::drop::is_composer_paste_target(&chrome, chat)
    }

    fn capture_composer_paste_target(
        &self,
    ) -> Option<(
        agent::ConversationDropContext,
        Option<minga_wire::outbound::TextPosition>,
    )> {
        if !self.composer_focused() {
            return None;
        }
        let chat = self.agent_chat.as_ref().and_then(|s| s.as_chat())?;
        Some((
            chat.drop_context_snapshot(),
            chat.composer().cursor_text_position(),
        ))
    }

    fn composer_paste_target_matches(
        &self,
        release_ctx: &agent::ConversationDropContext,
        expected_pos: Option<&minga_wire::outbound::TextPosition>,
    ) -> bool {
        if !self.composer_focused() {
            return false;
        }
        let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) else {
            return false;
        };
        chat.drop_context_snapshot().matches_release(release_ctx)
            && chat.composer().cursor_text_position().as_ref() == expected_pos
    }

    fn update_im_cursor_for(
        &self,
        view: &minga_gtk::editor::EditorView,
        rect: Option<gdk::Rectangle>,
    ) {
        let Some(rect) = rect else { return };
        let corner = gtk::graphene::Point::new(rect.x() as f32, rect.y() as f32);
        if let Some(at) = view.compute_point(self.window.widget(), &corner) {
            self.im.set_cursor_location(&gdk::Rectangle::new(
                at.x().round() as i32,
                at.y().round() as i32,
                rect.width(),
                rect.height(),
            ));
        }
    }

    fn sync_im_cursor(&self) {
        if self.composer_focused() {
            if let Some(chat) = self.agent_chat.as_ref().and_then(|s| s.as_chat()) {
                let view = chat.composer().editor_view();
                self.update_im_cursor_for(view, view.caret_rect());
            }
        } else if let Some(view) = self.editor.active_view() {
            self.update_im_cursor_for(&view, view.caret_rect());
        }
    }

    fn copy_selected_transcript_text(&self) -> bool {
        let focused = GtkWindowExt::focus(self.window.widget());
        let mut transcripts: Vec<&Rc<agent::transcript::TranscriptView>> = Vec::new();
        if let Some(chat) = self
            .agent_chat
            .as_ref()
            .filter(|s| s.widget().is_visible())
            .and_then(|s| s.as_chat())
        {
            transcripts.push(chat.transcript_view());
        }
        if let Some(peek) = self
            .agent_peek
            .as_ref()
            .filter(|s| s.widget().is_visible())
            .and_then(|s| s.as_subagent_peek())
        {
            transcripts.push(peek.transcript_view());
        }
        agent::transcript::copy_selected_transcript_text(
            &transcripts,
            focused.as_ref(),
            &self.window.widget().clipboard(),
        )
    }

    fn ime(&self) -> &Ime {
        self.ime
            .get()
            .expect("the input method is connected when the shell is built")
    }

    /// Who owns input method text now, from the committed focus owner (`IMEComposition.CommitOwner`).
    fn commit_owner(&self) -> CommitOwner {
        self.chrome.borrow().commit_owner()
    }

    fn focused_review_decision_window(&self) -> Option<u32> {
        let chrome = self.chrome.borrow();
        if chrome.is_open(minga_gtk::surface::SurfaceKind::WhichKey) {
            return None;
        }
        let bar = chrome.status_bar()?;
        let mode = bar.identity.as_ref().map_or(0, |id| id.mode);
        let pending_empty = bar.pending_keys.as_ref().is_none_or(|p| p.keys.is_empty());
        if mode != 0 || !pending_empty {
            return None;
        }
        let focus = chrome.focus()?;
        if focus.responder != 0 || focus.surface != 0 {
            return None;
        }
        self.task_review
            .accepts_keyboard_decision(focus.window_id)
            .then_some(focus.window_id)
    }

    /// Returns `(offer, target_visible)` when a bound act menu owns keyboard focus (`surface == 16`, `bound_keys != 0`).
    fn act_menu_key_offer(&self) -> Option<(u64, bool)> {
        let chrome = self.chrome.borrow();
        let focus_is_act_menu = chrome.focus().is_some_and(|f| f.surface == 16);
        let menu = chrome.act_menu()?;
        if !focus_is_act_menu || menu.visible == 0 || menu.bound_keys == 0 {
            return None;
        }
        let offer = menu.offer_id;
        let target_visible = offer != 0 && self.act_menu.request_visible(offer);
        Some((offer, target_visible))
    }

    /// Returns `(offer, target_visible)` when the tasks drawer owns keyboard focus (`surface == 14`).
    fn tasks_key_offer(&self) -> Option<(u64, bool)> {
        let chrome = self.chrome.borrow();
        let focus_is_tasks = chrome.focus().is_some_and(|f| f.surface == 14);
        let drawer = chrome.tasks_drawer()?;
        if !focus_is_tasks || drawer.visible == 0 {
            return None;
        }
        let offer = drawer.key_offer;
        let target_visible = offer != 0 && self.tasks_drawer.request_visible(offer);
        Some((offer, target_visible))
    }

    /// Sends a key press immediately to the BEAM.
    fn send_key(&self, codepoint: char, modifiers: u8) -> bool {
        if let Some((offer_id, target_visible)) = self.act_menu_key_offer() {
            if offer_id != 0 {
                return self
                    .sink
                    .action(GuiAction::ActMenuAction(ActMenuAction::Key {
                        offer_id,
                        codepoint,
                        modifiers,
                        target_visible,
                    }));
            }
            return false;
        }
        if let Some((offer, target_visible)) = self.tasks_key_offer() {
            return self.sink.action(GuiAction::TasksDrawerAction {
                offer,
                target_visible,
                input: TasksDrawerInput::Key {
                    codepoint,
                    modifiers,
                },
            });
        }
        if self.focused_review_decision_window().is_some()
            && self.task_review.decide_key(codepoint, modifiers)
        {
            return true;
        }
        for drawer in &self.list_drawers {
            drawer.before_key_input();
        }
        self.sink.key(codepoint, modifiers)
    }

    /// Sends input method text as `Ime` routed it, with no local key delay or filter.
    fn commit(&self, routed: Commit) {
        let routed = if let Commit::Keys(ref chars) = routed {
            if let Some((offer_id, target_visible)) = self.act_menu_key_offer() {
                if offer_id != 0 {
                    for &codepoint in chars {
                        self.sink
                            .action(GuiAction::ActMenuAction(ActMenuAction::Key {
                                offer_id,
                                codepoint,
                                modifiers: 0,
                                target_visible,
                            }));
                    }
                }
                return;
            }
            if let Some((offer, target_visible)) = self.tasks_key_offer() {
                for &codepoint in chars {
                    self.sink.action(GuiAction::TasksDrawerAction {
                        offer,
                        target_visible,
                        input: TasksDrawerInput::Key {
                            codepoint,
                            modifiers: 0,
                        },
                    });
                }
                return;
            }
            if self.focused_review_decision_window().is_some() {
                let rest: Vec<char> = chars
                    .iter()
                    .copied()
                    .filter(|&c| !self.task_review.decide_key(c, 0))
                    .collect();
                if rest.is_empty() {
                    return;
                }
                Commit::Keys(rest)
            } else {
                routed
            }
        } else {
            routed
        };
        if matches!(routed, Commit::Keys(_)) {
            for drawer in &self.list_drawers {
                drawer.before_key_input();
            }
        }
        let chrome = self.chrome.borrow();
        let peek_target = chrome.active_subagent_peek_insert_target();
        send_commit(&self.sink, peek_target, routed);
    }
}

fn send_commit(sink: &IntentSink, peek_target: Option<(u16, &[u8])>, routed: Commit) {
    match routed {
        Commit::Keys(chars) => {
            for c in chars {
                sink.key(c, 0);
            }
        }
        Commit::Ordered(text) => {
            sink.text_commit(TextCommit::Ordered {
                text: text.into_bytes(),
            });
        }
        Commit::Document {
            window_id,
            presentation_id,
            text,
        } => {
            sink.text_commit(TextCommit::DocumentComposition {
                window_id,
                presentation_id,
                text: text.into_bytes(),
            });
        }
        Commit::SubagentPeek { window_id, text } => {
            if let Some((target_window, displayed)) = peek_target
                && target_window == window_id
            {
                sink.action(GuiAction::SubagentPeekAction(
                    SubagentPeekAction::InsertText {
                        window_id,
                        displayed: displayed.to_vec(),
                        text: text.into_bytes(),
                    },
                ));
            }
        }
        Commit::ActMenuFilter { offer_id, text } => {
            if offer_id != 0 && !text.is_empty() {
                sink.action(GuiAction::ActMenuAction(ActMenuAction::FilterText {
                    offer_id,
                    text: text.into_bytes(),
                }));
            }
        }
        Commit::Discard => {}
    }
}

/// `ready` with the grid and what this frontend can do: a native GUI with semantic surfaces and native inline image rendering, on GTK (`docs/PROTOCOL.md`, capability negotiation). It reports focus from the window's active state.
fn gtk_capabilities() -> Capabilities {
    Capabilities {
        frontend_type: 1,
        color_depth: 2,
        unicode_width: 1,
        image_support: 3,
        float_support: 1,
        text_rendering: 1,
        semantic_ui: 1,
        resource_policy_version: 1,
        max_frame_bytes: TransactionLimits::DEFAULT.wire_bytes as u32,
        max_frame_commands: MAX_FRAME_COMMANDS as u32,
        max_window_rows: MAX_WINDOW_ROWS as u32,
        v3: Some(CapabilitiesV3 {
            platform: 2,
            presentation_boundary: 0,
            focus_evidence: 1,
        }),
    }
}

fn ready(grid: GridSize) -> Ready {
    Ready {
        width: grid.cols,
        height: grid.rows,
        body: ReadyBody::Versioned {
            capabilities: gtk_capabilities(),
            protocol_version: PROTOCOL_VERSION,
            text_inset: None,
        },
    }
}

fn ready_with_epoch(grid: GridSize, conn_epoch: u32) -> Ready {
    Ready {
        width: grid.cols,
        height: grid.rows,
        body: ReadyBody::VersionedWithEpoch {
            capabilities: gtk_capabilities(),
            protocol_version: PROTOCOL_VERSION,
            text_inset: 0,
            conn_epoch,
        },
    }
}

fn apply_reset_probe_state(model: &mut Model, resync: &mut ResyncState, halted: &Cell<bool>) {
    model.reset_connection();
    resync.clear();
    halted.set(false);
}

fn delivery_generation(item: &Delivery) -> Option<u32> {
    match item {
        Delivery::Frame(frame) => Some(frame.begin.generation),
        Delivery::Failed(failure) => failure.begin.as_ref().map(|b| b.generation),
        Delivery::Commands(_) => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ResyncOutcome {
    Unchanged,
    SyncOverlay,
    Cleared,
    TerminalWithCommitted(&'static str),
    TerminalFirstFrame(&'static str),
}

fn update_resync_state(
    resync: &mut ResyncState,
    status: Option<&Outbound>,
    keyframe_committed: bool,
    had_committed: bool,
) -> ResyncOutcome {
    match status {
        Some(Outbound::FrameApplied(applied)) => {
            if keyframe_committed || resync.terminal_active() {
                let was_visible = resync.pending() || resync.terminal_active();
                resync.clear_pending();
                let _ = resync.observe_committed(applied.generation, applied.frame_seq);
                if was_visible {
                    ResyncOutcome::Cleared
                } else {
                    ResyncOutcome::Unchanged
                }
            } else {
                let changed = resync.observe_committed(applied.generation, applied.frame_seq);
                if resync.pending() && changed {
                    ResyncOutcome::SyncOverlay
                } else {
                    ResyncOutcome::Unchanged
                }
            }
        }
        Some(Outbound::WindowRefMiss(miss)) => {
            let changed = resync.observe_committed(miss.generation, miss.last_applied_frame_seq);
            if resync.pending() && changed {
                ResyncOutcome::SyncOverlay
            } else {
                ResyncOutcome::Unchanged
            }
        }
        Some(Outbound::FrameRejected(rejected)) => {
            if rejected.disposition == FrameRejectionDisposition::TerminalFrontendFailure.to_wire()
            {
                resync.mark_terminal();
                if had_committed {
                    ResyncOutcome::TerminalWithCommitted(
                        "Frame rejected: exceeds frontend resource limits.",
                    )
                } else {
                    ResyncOutcome::TerminalFirstFrame(
                        "The editor's first frame exceeds the Linux frontend's resource limits.",
                    )
                }
            } else {
                let reason = FrameRejectionReason::from_wire(rejected.reason).map_or_else(
                    || format!("reason {}", rejected.reason),
                    |r| format!("{r:?}"),
                );
                resync.mark_pending(rejected.last_applied_frame_seq, rejected.generation, reason);
                ResyncOutcome::SyncOverlay
            }
        }
        _ => ResyncOutcome::Unchanged,
    }
}

/// The window's content: the panes and bottom drawers above the modeline, the overlays over the panes, and the notice and protocol error over everything.
#[allow(clippy::too_many_arguments)]
fn layout(
    surfaces: &[Box<dyn Surface>],
    list_drawers: &[Rc<drawers::StructuredListDrawer>],
    popover_popups: &[Rc<popups::Popup>],
    extension_panels: Option<&Rc<panels::Panel>>,
    tasks_drawer: &Rc<tasks_drawer::TasksDrawer>,
    new_project_modal: &Rc<new_project_modal::NewProjectModal>,
    onboarding: &Rc<onboarding::OnboardingSurface>,
    resync: &ResyncOverlay,
    error: &ErrorOverlay,
    notice: &Notice,
) -> (gtk::Widget, gtk::Box) {
    let column = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .build();
    let split_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .build();
    let body_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .hexpand(true)
        .vexpand(true)
        .build();
    file_tree::install_sidebar_split_layout(&body_box);
    let panes = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    let mut sidebars = Vec::new();
    let mut strips = Vec::new();
    let mut drawers = Vec::new();
    let mut bottom = Vec::new();
    let mut window_overlays = Vec::new();
    use minga_gtk::surface::SurfaceKind as K;
    for surface in surfaces {
        let kind = surface.kind();
        if kind == K::Extension
            && let Some(panels) = extension_panels
        {
            panels.mount_on_overlay(&panes);
            continue;
        }
        let widget = surface.widget();
        match kind.placement() {
            Placement::Editor => panes.set_child(Some(&widget)),
            Placement::Sidebar => sidebars.push(widget),
            Placement::Strip => strips.push(widget),
            Placement::Drawer => drawers.push(widget),
            Placement::Bottom => bottom.push(widget),
            Placement::Over { halign, valign } => {
                widget.set_halign(halign);
                widget.set_valign(valign);
                panes.add_overlay(&widget);
                if kind == K::Notifications {
                    notifications::anchor_stack(&panes, &widget, Vec::new());
                } else if let Some(popup) = popover_popups.iter().find(|p| p.kind() == kind) {
                    let weak_popup = Rc::downgrade(popup);
                    let target = widget.downgrade();
                    panes.connect_get_child_position(move |pane, child| {
                        let target = target.upgrade()?;
                        if child != &target {
                            return None;
                        }
                        weak_popup
                            .upgrade()?
                            .position_in_overlay(pane.width(), pane.height())
                    });
                }
            }
            Placement::Window => window_overlays.push(widget),
        }
    }
    for widget in sidebars {
        body_box.append(&widget);
    }
    body_box.append(&panes);
    split_box.append(&body_box);
    for widget in strips {
        split_box.append(&widget);
    }
    let drawers_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .build();
    for widget in drawers {
        drawers_box.append(&widget);
    }
    split_box.append(&drawers_box);
    let split_overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    split_overlay.set_child(Some(&split_box));
    let split_sizer = gtk::DrawingArea::builder()
        .hexpand(true)
        .vexpand(true)
        .can_target(false)
        .focusable(false)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    let structured_lists: Vec<_> = list_drawers.iter().map(Rc::downgrade).collect();
    let popups_for_height: Vec<_> = popover_popups.iter().map(Rc::downgrade).collect();
    let ext_panels_for_height = extension_panels.map(Rc::downgrade);
    let tasks = Rc::downgrade(tasks_drawer);
    split_sizer.connect_resize(move |_, w, h| {
        for drawer in &structured_lists {
            if let Some(drawer) = drawer.upgrade() {
                drawer.set_available_height(h);
            }
        }
        for popup in &popups_for_height {
            if let Some(popup) = popup.upgrade() {
                popup.set_available_height(h);
            }
        }
        if let Some(panels) = ext_panels_for_height.as_ref().and_then(|p| p.upgrade()) {
            panels.set_available_size(w, h);
        }
        if let Some(drawer) = tasks.upgrade() {
            drawer.set_available_height(h);
        }
    });
    split_overlay.add_overlay(&split_sizer);

    column.append(&split_overlay);
    for widget in bottom {
        column.append(&widget);
    }
    let root = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
    root.set_child(Some(&column));
    for widget in window_overlays {
        root.add_overlay(&widget);
    }
    root.add_overlay(&new_project_modal.widget());
    root.add_overlay(&onboarding.widget());
    root.add_overlay(&resync.widget());
    root.add_overlay(&notice.widget());
    root.add_overlay(&error.widget());
    (root.upcast(), drawers_box)
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_gtk::overlay::{ResyncKeyAction, resync_key_action};
    use minga_wire::generated::messages::GuiFocusOwner;
    use minga_wire::outbound::WindowRefMiss;

    #[test]
    fn focus_owner_blocks_panel_focus_for_prompts_modals_and_non_editor_responders() {
        let owner = |responder, surface| GuiFocusOwner {
            responder,
            surface,
            window_id: 1,
            generation: 1,
        };
        let editor = owner(0, 0);
        assert!(!focus_owner_blocks_panel_focus(
            Some(&editor),
            false,
            false,
            false
        ));
        assert!(!focus_owner_blocks_panel_focus(None, false, false, false));

        // Command prompt (minibuffer_open + surface 10).
        let cmd_prompt = owner(0, 10);
        assert!(focus_owner_blocks_panel_focus(
            Some(&cmd_prompt),
            false,
            false,
            true
        ));
        // Confirmation prompt (7), conflict (4), inline edit/ask (5/6), picker (8), completion (9), command completion (10), search (11), hover (12), act menu (16).
        for surface in [4, 5, 6, 7, 8, 9, 10, 11, 12, 16] {
            let f = owner(0, surface);
            assert!(
                focus_owner_blocks_panel_focus(Some(&f), false, false, false),
                "surface {surface} should block panel focus"
            );
        }
        // Any non-zero responder blocks panel focus.
        let non_editor = owner(1, 0);
        assert!(focus_owner_blocks_panel_focus(
            Some(&non_editor),
            false,
            false,
            false
        ));
        assert!(focus_owner_blocks_panel_focus(
            Some(&editor),
            true,
            false,
            false
        ));
        assert!(focus_owner_blocks_panel_focus(
            Some(&editor),
            false,
            true,
            false
        ));
        assert!(focus_owner_blocks_panel_focus(
            Some(&editor),
            false,
            false,
            true
        ));
    }

    type RecordedKeys = Rc<RefCell<Vec<(char, u8)>>>;

    fn recording_sink() -> (IntentSink, RecordedKeys) {
        let sent = Rc::new(RefCell::new(Vec::new()));
        let log = Rc::clone(&sent);
        let sink = IntentSink::new(move |msg| {
            if let Outbound::KeyPress(key) = msg {
                log.borrow_mut().push((key.codepoint, key.modifiers));
            }
            true
        });
        (sink, sent)
    }

    #[test]
    fn commit_keys_and_sink_key_pass_through_immediately_with_no_local_guard() {
        let (sink, sent) = recording_sink();
        send_commit(&sink, None, Commit::Keys(vec!['1', 'n', ' ', 'j']));
        sink.key('\r', 0);
        sink.key('\r', keys::mods::SUPER);
        assert_eq!(
            sent.borrow().as_slice(),
            &[
                ('1', 0),
                ('n', 0),
                (' ', 0),
                ('j', 0),
                ('\r', 0),
                ('\r', keys::mods::SUPER),
            ]
        );
    }

    #[test]
    fn subagent_peek_ime_commit_routes_only_when_active_target_matches() {
        let recorded = Rc::new(RefCell::new(Vec::<Outbound>::new()));
        let log = Rc::clone(&recorded);
        let sink = IntentSink::new(move |msg| {
            log.borrow_mut().push(msg.clone());
            true
        });

        // Active surface == 2 peek target sends InsertText.
        send_commit(
            &sink,
            Some((2, b"roaster-3")),
            Commit::SubagentPeek {
                window_id: 2,
                text: "\u{732b}".to_string(),
            },
        );
        assert_eq!(
            recorded.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::SubagentPeekAction(
                SubagentPeekAction::InsertText {
                    window_id: 2,
                    displayed: b"roaster-3".to_vec(),
                    text: "\u{732b}".as_bytes().to_vec(),
                }
            ))]
        );

        // When a modal overlay took focus (peek_target == None), a stale SubagentPeek commit is dropped.
        recorded.borrow_mut().clear();
        send_commit(
            &sink,
            None,
            Commit::SubagentPeek {
                window_id: 2,
                text: "\u{732b}".to_string(),
            },
        );
        assert!(recorded.borrow().is_empty());
    }

    #[test]
    fn resync_state_clears_on_terminal_failure_and_keyframe_commit() {
        let mut resync = ResyncState::default();
        let retryable = Outbound::FrameRejected(minga_wire::outbound::FrameRejected {
            generation: 3,
            frame_seq: 5,
            last_applied_frame_seq: 4,
            reason: FrameRejectionReason::BaseSequenceMismatch.to_wire(),
            disposition: FrameRejectionDisposition::RetryableRecovery.to_wire(),
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&retryable), false, true),
            ResyncOutcome::SyncOverlay
        );
        assert!(resync.pending());
        assert_eq!(
            resync.retry_request(),
            Some(minga_wire::outbound::RequestKeyframe {
                last_good_frame_seq: 4,
                failed_generation: 3,
            })
        );

        let ref_miss = Outbound::WindowRefMiss(WindowRefMiss {
            generation: 3,
            frame_seq: 6,
            last_applied_frame_seq: 4,
            window_id: 7,
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&ref_miss), false, true),
            ResyncOutcome::Unchanged
        );
        assert!(resync.pending());

        let terminal = Outbound::FrameRejected(minga_wire::outbound::FrameRejected {
            generation: 3,
            frame_seq: 7,
            last_applied_frame_seq: 4,
            reason: FrameRejectionReason::ResourcePolicy.to_wire(),
            disposition: FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        });
        assert!(matches!(
            update_resync_state(&mut resync, Some(&terminal), false, true),
            ResyncOutcome::TerminalWithCommitted(_)
        ));
        assert!(!resync.pending());
        assert_eq!(resync.retry_request(), None);

        // Re-enter resync and verify same-generation delta commit leaves it open, newer-generation delta advances failed_generation, and clean keyframe clears it.
        update_resync_state(&mut resync, Some(&retryable), false, true);
        let same_gen_delta = Outbound::FrameApplied(minga_wire::outbound::FrameApplied {
            generation: 3,
            frame_seq: 4,
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&same_gen_delta), false, true),
            ResyncOutcome::Unchanged
        );
        assert!(resync.pending());

        let newer_gen_delta = Outbound::FrameApplied(minga_wire::outbound::FrameApplied {
            generation: 4,
            frame_seq: 8,
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&newer_gen_delta), false, true),
            ResyncOutcome::SyncOverlay
        );
        assert!(resync.pending());
        assert_eq!(
            resync.retry_request(),
            Some(minga_wire::outbound::RequestKeyframe {
                last_good_frame_seq: 8,
                failed_generation: 4,
            })
        );

        assert_eq!(
            update_resync_state(&mut resync, Some(&newer_gen_delta), true, true),
            ResyncOutcome::Cleared
        );
        assert!(!resync.pending());
    }

    #[test]
    fn resync_terminal_first_frame_keeps_connection_alive_and_clears_on_recovery() {
        let mut resync = ResyncState::default();
        let terminal = Outbound::FrameRejected(minga_wire::outbound::FrameRejected {
            generation: 1,
            frame_seq: 1,
            last_applied_frame_seq: 0,
            reason: FrameRejectionReason::ResourcePolicy.to_wire(),
            disposition: FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        });
        assert!(matches!(
            update_resync_state(&mut resync, Some(&terminal), false, false),
            ResyncOutcome::TerminalFirstFrame(_)
        ));
        assert!(resync.terminal_active());

        let valid_first = Outbound::FrameApplied(minga_wire::outbound::FrameApplied {
            generation: 2,
            frame_seq: 2,
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&valid_first), true, false),
            ResyncOutcome::Cleared
        );
        assert!(!resync.terminal_active());
        assert!(!resync.pending());
    }

    #[test]
    fn resync_window_ref_miss_advances_retired_generation() {
        let mut resync = ResyncState::default();
        let retryable = Outbound::FrameRejected(minga_wire::outbound::FrameRejected {
            generation: 3,
            frame_seq: 5,
            last_applied_frame_seq: 4,
            reason: FrameRejectionReason::BaseSequenceMismatch.to_wire(),
            disposition: FrameRejectionDisposition::RetryableRecovery.to_wire(),
        });
        update_resync_state(&mut resync, Some(&retryable), false, true);

        let next_gen_miss = Outbound::WindowRefMiss(WindowRefMiss {
            generation: 4,
            frame_seq: 6,
            last_applied_frame_seq: 4,
            window_id: 7,
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&next_gen_miss), false, true),
            ResyncOutcome::SyncOverlay
        );
        assert_eq!(
            resync.retry_request(),
            Some(minga_wire::outbound::RequestKeyframe {
                last_good_frame_seq: 4,
                failed_generation: 4,
            })
        );
    }

    #[test]
    fn resync_key_action_routes_tab_return_and_escape_cleanly() {
        assert_eq!(
            resync_key_action(false, false, gdk::Key::Tab, gdk::ModifierType::empty()),
            ResyncKeyAction::None
        );
        assert_eq!(
            resync_key_action(true, false, gdk::Key::Tab, gdk::ModifierType::empty()),
            ResyncKeyAction::FocusRetry
        );
        assert_eq!(
            resync_key_action(true, true, gdk::Key::Return, gdk::ModifierType::empty()),
            ResyncKeyAction::PropagateToRetry
        );
        assert_eq!(
            resync_key_action(true, true, gdk::Key::space, gdk::ModifierType::empty()),
            ResyncKeyAction::PropagateToRetry
        );
        assert_eq!(
            resync_key_action(true, true, gdk::Key::Tab, gdk::ModifierType::empty()),
            ResyncKeyAction::ReturnToEditor
        );
        assert_eq!(
            resync_key_action(true, true, gdk::Key::Escape, gdk::ModifierType::empty()),
            ResyncKeyAction::ReturnToEditor
        );
        assert_eq!(
            resync_key_action(
                true,
                true,
                gdk::Key::Return,
                gdk::ModifierType::CONTROL_MASK
            ),
            ResyncKeyAction::None
        );
    }

    #[test]
    fn reset_probe_preserves_pending_quit_handshake() {
        let mut model = Model::new();
        let mut resync = ResyncState::default();
        resync.mark_pending(4, 2, "BaseSequenceMismatch");
        let halted = Cell::new(true);
        let mut quit = QuitHandshake::default();
        assert_eq!(quit.begin(), Some(1));

        apply_reset_probe_state(&mut model, &mut resync, &halted);
        assert!(!halted.get());
        assert!(!resync.pending());
        assert_eq!(quit.begin(), None);

        let response = minga_wire::hand::application_quit_response::ApplicationQuitResponse {
            request_id: 1,
            outcome: minga_wire::generated::enums::ApplicationQuitOutcome::Proceeding,
            dirty_count: 0,
            buffer_name: Vec::new(),
            detail: Vec::new(),
        };
        assert_eq!(quit.receive_transition(&response), Some(QuitOutcome::Quiet));
        assert!(quit.proceeding());
    }

    #[test]
    fn stalled_replacement_retry_keeps_attributable_request() {
        let mut resync = ResyncState::default();
        let rejected = Outbound::FrameRejected(minga_wire::outbound::FrameRejected {
            generation: 2,
            frame_seq: 5,
            last_applied_frame_seq: 1,
            reason: FrameRejectionReason::BaseSequenceMismatch.to_wire(),
            disposition: FrameRejectionDisposition::RetryableRecovery.to_wire(),
        });
        assert_eq!(
            update_resync_state(&mut resync, Some(&rejected), false, true),
            ResyncOutcome::SyncOverlay
        );
        // Before any replacement frame reaches GTK, Retry still targets the rejected generation and last good committed frame.
        assert_eq!(
            resync.retry_request(),
            Some(minga_wire::outbound::RequestKeyframe {
                last_good_frame_seq: 1,
                failed_generation: 2,
            })
        );
    }
}
