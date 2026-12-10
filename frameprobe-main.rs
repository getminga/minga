// Throwaway probe for #5397: which frame does each desktop draw for a GTK4 window?
use gtk::prelude::*;
use gtk::{glib, Align, Application, ApplicationWindow, Box as GBox, HeaderBar, Label, Orientation};

fn main() -> glib::ExitCode {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "headerbar".into());
    let app = Application::builder().application_id("dev.mingacode.Minga").build();
    app.connect_activate(move |app| build(app, &mode));
    app.run_with_args::<&str>(&[])
}

fn build(app: &Application, mode: &str) {
    let css = gtk::CssProvider::new();
    css.load_from_string(
        ".wordmark { font-weight: 700; letter-spacing: 0.5px; } \
         .probe { background: #1e1f22; color: #d4d4d4; font-family: monospace; padding: 24px; }",
    );
    gtk::style_context_add_provider_for_display(
        &gtk::gdk::Display::default().unwrap(),
        &css,
        gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
    );
    let title = "main.ex \u{2014} minga";
    let window = ApplicationWindow::builder()
        .application(app)
        .title(title)
        .default_width(720)
        .default_height(420)
        .build();
    match mode {
        "headerbar" => {
            let hb = HeaderBar::new();
            let center = GBox::new(Orientation::Horizontal, 8);
            let mark = Label::new(Some("minga"));
            mark.add_css_class("wordmark");
            let t = Label::new(Some(title));
            t.add_css_class("title");
            center.append(&mark);
            center.append(&t);
            hb.set_title_widget(Some(&center));
            window.set_titlebar(Some(&hb));
        }
        "undecorated" => window.set_decorated(false),
        "default" => {}
        other => panic!("unknown mode {other}"),
    }
    let body = Label::new(Some(&format!(
        "frameprobe mode={mode}\nGTK {}.{}.{}\nbackend={}",
        gtk::major_version(),
        gtk::minor_version(),
        gtk::micro_version(),
        backend()
    )));
    body.set_halign(Align::Fill);
    body.set_valign(Align::Fill);
    body.set_xalign(0.0);
    body.set_yalign(0.0);
    body.add_css_class("probe");
    window.set_child(Some(&body));
    let m = mode.to_string();
    window.connect_map(move |w| {
        let w = w.clone();
        let m = m.clone();
        glib::timeout_add_local_once(std::time::Duration::from_millis(500), move || {
            eprintln!(
                "FRAMEPROBE mode={} backend={} gtk={}.{}.{} css_classes={:?} decorated={}",
                m,
                backend(),
                gtk::major_version(),
                gtk::minor_version(),
                gtk::micro_version(),
                w.css_classes(),
                w.is_decorated()
            );
        });
    });
    window.present();
}

fn backend() -> String {
    let d = gtk::gdk::Display::default().unwrap();
    d.type_().name().to_string()
}
