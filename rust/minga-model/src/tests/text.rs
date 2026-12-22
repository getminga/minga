//! The UTF-8 policy (`crate::pure::text`): every string is checked once, when its frame is applied, and only checked text reaches the committed model.

use minga_reference::bugs::text_window;
use minga_reference::build::register_font;
use minga_reference::generate::full_window;
use minga_reference::state::{InlineObject, StoreMode};
use minga_wire::Command;
use minga_wire::generated::messages::Annotation;
use minga_wire::hand::register_font::RegisterFont;

use super::{applied, apply, keyframe, row};
use crate::model::Model;
use crate::pure::rows::ROW_NORMAL;

#[test]
fn text_that_is_not_utf8_never_reaches_the_model() {
    let mut window = text_window(1, 1, StoreMode::Windowed, &[]);
    let mut broken = row(1, ROW_NORMAL, 1, "");
    broken.text = b"bad \xFF byte".to_vec();
    let mut marked = row(2, ROW_NORMAL, 1, "");
    marked.text = b"\xEF\xBB\xBFdefmodule".to_vec();
    marked.buf_line = 1;
    let mut labelled = row(3, ROW_NORMAL, 1, "x");
    labelled.buf_line = 2;
    labelled.inline_objects.push(InlineObject {
        start_col: 0,
        end_col: 1,
        kind: 1,
        object_id: 7,
        label: b"\xC3".to_vec(),
        accessibility_label: "spoken ✓".as_bytes().to_vec(),
    });
    window.rows = vec![broken, marked, labelled];
    window.annotations = vec![
        Annotation {
            row: 0,
            kind: 0,
            fg: 0,
            bg: 0,
            text: b"\xFE".to_vec(),
        },
        Annotation {
            row: 1,
            kind: 0,
            fg: 0,
            bg: 0,
            text: "blame · 3 days ago".as_bytes().to_vec(),
        },
    ];
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &keyframe(
            1,
            vec![
                Command::RegisterFont(RegisterFont {
                    font_id: 2,
                    name: b"Mono\xFF".to_vec(),
                }),
                register_font(3, "Iosevka"),
                full_window(&window),
            ],
        ),
    ));

    let committed = model.committed();
    let held = committed.window(1).unwrap();
    let texts: Vec<&str> = held.store().rows().iter().map(|row| row.text()).collect();
    assert_eq!(texts, vec!["", "defmodule", "x"]);
    let object = &held.store().row(2).unwrap().inline_objects()[0];
    assert_eq!(&*object.label, "");
    assert_eq!(&*object.accessibility_label, "spoken ✓");
    let annotations: Vec<&str> = held.annotations().iter().map(|a| &*a.text).collect();
    assert_eq!(annotations, vec!["", "blame · 3 days ago"]);
    assert_eq!(&*committed.fonts().get(&2).unwrap().family, "");
    assert_eq!(&*committed.fonts().get(&3).unwrap().family, "Iosevka");
}
