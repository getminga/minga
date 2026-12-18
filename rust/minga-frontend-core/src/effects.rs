//! What a shell may do with the outside content an [`crate::Effect`] carries. The core holds paths and text as the BEAM sent them and shows them with U+FFFD where they are not UTF-8, but a shell never opens, saves or sends back a lossy path unless the user chose it, so the rule for what a shell may act on lives here, once.

use std::borrow::Cow;

use minga_wire::hand::gui_file_location_action::GuiFileLocationAction;
use minga_wire::hand::gui_request::GuiRequest;

use crate::columns::checked_text;

/// The path a `gui_file_location_action` reveals or opens a terminal in, or `None` when the shell must not act on it: a path that is not UTF-8 would name a different file once decoded, a relative path would resolve against the frontend's working directory rather than the BEAM's, and a NUL ends the path early in every file API.
pub fn file_location_path(action: &GuiFileLocationAction) -> Option<&str> {
    std::str::from_utf8(&action.path)
        .ok()
        .filter(|path| path.starts_with('/') && !path.contains('\0'))
}

/// The path a `gui_request` suggests, for display, and whether it is exactly the path the BEAM sent. A lossy suggestion only prefills the dialog: the user sees the replacement characters and chooses the path the dialog returns.
pub fn suggested_path(request: &GuiRequest) -> (Cow<'_, str>, bool) {
    let exact = std::str::from_utf8(&request.suggested_path).is_ok();
    (checked_text(&request.suggested_path), exact)
}

#[cfg(test)]
mod tests {
    use super::{file_location_path, suggested_path};
    use minga_wire::hand::gui_file_location_action::{FileLocationKind, GuiFileLocationAction};
    use minga_wire::hand::gui_request::{GuiRequest, RequestType};

    fn action(path: &[u8]) -> GuiFileLocationAction {
        GuiFileLocationAction {
            kind: FileLocationKind::Reveal,
            path: path.to_vec(),
        }
    }

    #[test]
    fn a_file_location_is_acted_on_only_at_an_exact_absolute_path() {
        assert_eq!(
            file_location_path(&action(b"/tmp/notes.md")),
            Some("/tmp/notes.md")
        );
        assert_eq!(file_location_path(&action(b"notes.md")), None);
        assert_eq!(file_location_path(&action(b"")), None);
        assert_eq!(file_location_path(&action(b"/tmp/a\0b")), None);
        assert_eq!(file_location_path(&action(b"/tmp/\xffnotes.md")), None);
    }

    #[test]
    fn a_suggested_path_that_is_not_utf8_is_shown_with_replacement_characters() {
        let request = |path: &[u8]| GuiRequest {
            request_id: 1,
            request_type: RequestType::SaveAs,
            suggested_path: path.to_vec(),
        };
        let exact = request(b"/tmp/notes.md");
        assert_eq!(suggested_path(&exact), ("/tmp/notes.md".into(), true));
        let lossy = request(b"/tmp/\xffnotes.md");
        assert_eq!(
            suggested_path(&lossy),
            ("/tmp/\u{FFFD}notes.md".into(), false)
        );
    }
}
