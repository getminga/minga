#[path = "../../../tests/support/xserver.rs"]
mod xserver;

use super::*;
use crate::shell::chrome::Chrome;
use minga_model::{Frame, FrameEnd, Model, Status};
use minga_reference::bugs::text_window;
use minga_reference::build::theme;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::full_window;
use minga_reference::state::StoreMode;
use minga_wire::Command;
use minga_wire::hand::gui_text_presentation::GuiTextPresentation;
use minga_wire::outbound::Outbound;

#[test]
fn clicks_follow_the_drawn_frame_not_the_latest_commit() {
    const CHILD: &str = "MINGA_GTK_DRAWN_FRAME_TEST_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let server = xserver::XServer::start();
        let module = module_path!().split_once("::").unwrap().1;
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg(format!(
                "{module}::clicks_follow_the_drawn_frame_not_the_latest_commit"
            ))
            .arg("--nocapture")
            .env(CHILD, "1")
            .env("DISPLAY", &server.display)
            .env("GDK_BACKEND", "x11")
            .env("GSK_RENDERER", "cairo")
            .status()
            .expect("run the GTK replay on its private display");
        assert!(status.success(), "GTK replay failed: {status}");
        return;
    }

    gtk::test_synced(|| {
        let sent = Rc::new(RefCell::new(Vec::new()));
        let messages = Rc::clone(&sent);
        let surface = EditorSurface::new(IntentSink::new(move |message| {
            messages.borrow_mut().push(message.clone());
            true
        }));
        let mut model = Model::new();
        let mut chrome = Chrome::default();
        let mut publish = |seq, id, row_id, text| {
            let mut window = text_window(1, seq, StoreMode::Windowed, &[text]);
            window.rows[0].row_id = row_id;
            let packet = ReferenceFrame::committed(
                1,
                seq,
                seq - 1,
                vec![
                    theme(1),
                    full_window(&window),
                    Command::GuiTextPresentation(GuiTextPresentation {
                        window_id: 1,
                        presentation_id: id,
                    }),
                ],
            );
            let minga_reference::FrameEnd::Commit(end) = packet.end() else {
                unreachable!()
            };
            let (status, staged) = model.apply_checked(
                &Frame {
                    begin: packet.begin(),
                    commands: packet.commands(),
                    end: FrameEnd::Commit(end),
                },
                |next, frame| chrome.stage(next, frame),
            );
            assert!(matches!(status, Some(Status::Applied(_))), "{status:?}");
            chrome = staged.unwrap().chrome;
            surface.present(Presented {
                committed: model.committed(),
                chrome: &chrome,
            });
        };

        publish(1, 11, 101, "a");
        let view = surface.view(1).unwrap();
        view.draw_for_test();
        sent.borrow_mut().clear();
        let click = || {
            surface.pointer(
                1,
                &PointerEvent::Press {
                    cell: view.cell_at(150.0, 1.0),
                    button: 1,
                    n_press: 1,
                    modifiers: gtk::gdk::ModifierType::empty(),
                },
            );
        };
        publish(2, 22, 202, "😀");
        click();
        view.draw_for_test();
        click();

        let sent = sent.borrow();
        let hits: Vec<_> = sent
            .iter()
            .filter_map(|event| match event {
                Outbound::EditorTextEvent(hit) => {
                    Some((hit.presentation_id, hit.row_id, hit.utf16_offset))
                }
                _ => None,
            })
            .collect();
        assert_eq!(hits, [(11, 101, 1), (22, 202, 2)]);

        let first_hit = sent.iter().position(
            |event| matches!(event, Outbound::EditorTextEvent(hit) if hit.presentation_id == 11),
        );
        let retired = sent.iter().position(|event| {
            matches!(event, Outbound::TextPresentationState(lease)
                if lease.presentation_id == 11 && lease.state == PresentationLifetime::Discarded)
        });
        assert!(first_hit.unwrap() < retired.unwrap());
    });
}
