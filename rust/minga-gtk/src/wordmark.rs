//! The small italic `minga` wordmark at the leading edge of the header bar (docs/design/surfaces.md, "Title bar").
//!
//! It is set in Instrument Serif italic at 15px, the face and size the macOS app bundles and the boards use (`macos/Sources/Views/EditorChrome/TitleBarWordmark.swift`). The face ships inside the binary and is handed to fontconfig before GTK lays out any text, so it needs no system install; if that fails the wordmark falls back to the desktop's serif italic, as it does on macOS.

use std::ffi::CString;
use std::path::{Path, PathBuf};

use gtk::{glib, pango};

/// The family name inside the bundled face.
const FAMILY: &str = "Instrument Serif";
/// The boards set the wordmark at 15px (`TitleBarWordmark.swift`, `Typography.Step.toolbar`).
const SIZE_PX: i32 = 15;
/// Instrument Serif italic, under the SIL Open Font License beside it in `macos/Resources/Fonts`.
const FACE: &[u8] = include_bytes!("../../../macos/Resources/Fonts/InstrumentSerif-Italic.ttf");

/// Makes the bundled face available to this process. Call it once at startup, before GTK creates its font map, so the first layout already sees it.
pub fn register_font() {
    if let Err(reason) = try_register_font() {
        glib::g_warning!(
            "minga",
            "the wordmark face did not load, so it falls back to serif italic: {reason}"
        );
    }
}

fn try_register_font() -> Result<(), String> {
    let path = write_face(&glib::user_cache_dir().join("minga").join("fonts"), FACE)?;
    let path = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|e| e.to_string())?;
    if fontconfig::add_app_font(&path) {
        Ok(())
    } else {
        Err(format!("fontconfig refused {}", path.to_string_lossy()))
    }
}

/// Writes `face` into `dir` unless it is already there, and returns its path. Fontconfig only reads fonts from files.
///
/// The file is named after a hash of its bytes, so two builds with different faces never share a file, and it is written to a temporary file in the same directory and renamed into place. A running instance may have the face mapped into memory, and replacing the file by rename leaves its mapping intact, where truncating the file in place would crash it with SIGBUS.
fn write_face(dir: &Path, face: &[u8]) -> Result<PathBuf, String> {
    let path = dir.join(format!("InstrumentSerif-Italic-{:016x}.ttf", fnv1a(face)));
    if std::fs::read(&path).is_ok_and(|bytes| bytes == face) {
        return Ok(path);
    }
    std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let temporary = dir.join(format!(
        ".{}.{}.tmp",
        FAMILY.replace(' ', ""),
        std::process::id()
    ));
    let written = std::fs::write(&temporary, face)
        .and_then(|()| std::fs::rename(&temporary, &path))
        .map_err(|e| format!("{}: {e}", path.display()));
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written.map(|()| path)
}

/// FNV-1a over the face's bytes: a name that changes with the contents and is the same in every build of the same face.
fn fnv1a(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325, |hash, &byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3)
    })
}

/// The wordmark label: the bundled face, styled by the stylesheet's `minga-wordmark` rule (italic, the toolbar step, the muted text colour), hidden from Orca as the macOS one is from VoiceOver, because the window's title already names the app.
pub fn label() -> gtk::Label {
    let label = gtk::Label::builder()
        .label("minga")
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-wordmark"])
        .build();
    let mut font = pango::FontDescription::new();
    font.set_family(&format!("{FAMILY},serif"));
    font.set_style(pango::Style::Italic);
    font.set_absolute_size(f64::from(SIZE_PX * pango::SCALE));
    let attributes = pango::AttrList::new();
    attributes.insert(pango::AttrFontDesc::new(&font));
    label.set_attributes(Some(&attributes));
    label
}

/// The one call into fontconfig, which GTK's text stack already links on Linux.
#[allow(unsafe_code)]
mod fontconfig {
    use std::ffi::{CStr, c_int, c_uchar, c_void};

    #[link(name = "fontconfig")]
    unsafe extern "C" {
        fn FcConfigAppFontAddFile(config: *mut c_void, file: *const c_uchar) -> c_int;
    }

    /// Adds a font file to the current fontconfig configuration for this process only.
    pub fn add_app_font(path: &CStr) -> bool {
        // SAFETY: a null config means fontconfig's current configuration, which it creates if needed, and `path` is a valid NUL-terminated string that outlives the call; fontconfig copies it.
        unsafe { FcConfigAppFontAddFile(std::ptr::null_mut(), path.as_ptr().cast()) != 0 }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("minga-gtk-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    #[test]
    fn the_face_is_written_once_and_reused() {
        let dir = scratch("wordmark-reuse");
        let first = write_face(&dir, FACE).expect("the face is written");
        assert_eq!(std::fs::read(&first).expect("readable"), FACE);
        let modified = std::fs::metadata(&first)
            .and_then(|m| m.modified())
            .expect("mtime");
        let second = write_face(&dir, FACE).expect("the face is found");
        assert_eq!(first, second);
        assert_eq!(
            std::fs::metadata(&second)
                .and_then(|m| m.modified())
                .expect("mtime"),
            modified
        );
        std::fs::remove_dir_all(&dir).expect("cleaned up");
    }

    #[test]
    fn a_damaged_copy_is_replaced_by_a_new_file_not_rewritten_in_place() {
        let dir = scratch("wordmark-damaged");
        let path = write_face(&dir, FACE).expect("the face is written");
        std::fs::write(&path, b"not a font").expect("damage it");
        // A file handle opened before the repair stands in for a running instance's mapping: it must keep reading the bytes it had.
        let held = std::fs::File::open(&path).expect("open");
        let before = std::os::unix::fs::MetadataExt::ino(&held.metadata().expect("metadata"));
        let repaired = write_face(&dir, FACE).expect("the face is rewritten");
        assert_eq!(repaired, path);
        assert_eq!(std::fs::read(&repaired).expect("readable"), FACE);
        let after =
            std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&repaired).expect("metadata"));
        assert_ne!(
            before, after,
            "the repair replaced the file instead of truncating it"
        );
        let mut old = Vec::new();
        std::io::Read::read_to_end(&mut &held, &mut old).expect("read the old file");
        assert_eq!(old, b"not a font");
        let leftovers: Vec<_> = std::fs::read_dir(&dir)
            .expect("dir")
            .map(|e| e.expect("entry").file_name())
            .collect();
        assert_eq!(
            leftovers.len(),
            1,
            "no temporary file is left behind: {leftovers:?}"
        );
        std::fs::remove_dir_all(&dir).expect("cleaned up");
    }

    #[test]
    fn different_faces_get_different_files() {
        let dir = scratch("wordmark-builds");
        let this_build = write_face(&dir, FACE).expect("written");
        let other_build = write_face(&dir, b"another build's face").expect("written");
        assert_ne!(this_build, other_build);
        assert_eq!(std::fs::read(&this_build).expect("readable"), FACE);
        std::fs::remove_dir_all(&dir).expect("cleaned up");
    }
}
