//! Bundles `SymbolsNerdFontMono-Regular.ttf` into the Linux GTK4 binary and registers it with fontconfig before GTK creates its font map (#6085).
//!
//! Mirrors `wordmark.rs` so Nerd Font icons render identically on macOS and Linux GTK4 without requiring a system-wide font installation.

use std::ffi::CString;
use std::path::{Path, PathBuf};

use gtk::glib;

/// The bundled Nerd Font symbols face, shared with the macOS app bundle under `macos/Resources/Fonts`.
const FACE: &[u8] =
    include_bytes!("../../../macos/Resources/Fonts/SymbolsNerdFontMono-Regular.ttf");

/// Makes `SymbolsNerdFontMono-Regular.ttf` available to this process via fontconfig. Call once at startup, before GTK creates its font map.
pub fn register_font() {
    if let Err(reason) = try_register_font() {
        glib::g_warning!(
            "minga",
            "the bundled Nerd Font symbols face did not load: {reason}"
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

/// Writes `face` into `dir` atomically unless an identical copy already exists.
///
/// The filename includes an FNV-1a hash of the bytes so updated builds never overwrite a font file currently mapped by another running instance.
pub(crate) fn write_face(dir: &Path, face: &[u8]) -> Result<PathBuf, String> {
    let path = dir.join(format!(
        "SymbolsNerdFontMono-Regular-{:016x}.ttf",
        fnv1a(face)
    ));
    if std::fs::read(&path).is_ok_and(|bytes| bytes == face) {
        return Ok(path);
    }
    std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let temporary = dir.join(format!(".SymbolsNerdFontMono.{}.tmp", std::process::id()));
    let written = std::fs::write(&temporary, face)
        .and_then(|()| std::fs::rename(&temporary, &path))
        .map_err(|e| format!("{}: {e}", path.display()));
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written.map(|()| path)
}

fn fnv1a(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325, |hash, &byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3)
    })
}

/// The one call into fontconfig, which GTK's text stack already links on Linux.
#[allow(unsafe_code)]
mod fontconfig {
    use std::ffi::{CStr, c_int, c_uchar, c_void};

    #[link(name = "fontconfig")]
    unsafe extern "C" {
        fn FcConfigAppFontAddFile(config: *mut c_void, file: *const c_uchar) -> c_int;
    }

    pub fn add_app_font(path: &CStr) -> bool {
        // SAFETY: a null config means fontconfig's current configuration, and `path` is a valid NUL-terminated string that outlives the call; fontconfig copies it.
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
    fn symbols_face_is_written_once_and_reused() {
        let dir = scratch("symbols-reuse");
        let first = write_face(&dir, FACE).expect("the symbols face is written");
        assert_eq!(std::fs::read(&first).expect("readable"), FACE);
        let second = write_face(&dir, FACE).expect("the symbols face is reused");
        assert_eq!(first, second);
        std::fs::remove_dir_all(&dir).expect("cleaned up");
    }

    #[test]
    fn symbols_face_repairs_corrupt_copy_atomically() {
        let dir = scratch("symbols-damaged");
        let path = write_face(&dir, FACE).expect("the symbols face is written");
        std::fs::write(&path, b"not a font").expect("damage it");
        let held = std::fs::File::open(&path).expect("open");
        let before = std::os::unix::fs::MetadataExt::ino(&held.metadata().expect("metadata"));
        let repaired = write_face(&dir, FACE).expect("repaired");
        assert_eq!(repaired, path);
        assert_eq!(std::fs::read(&repaired).expect("readable"), FACE);
        let after =
            std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&repaired).expect("metadata"));
        assert_ne!(before, after);
        std::fs::remove_dir_all(&dir).expect("cleaned up");
    }

    #[test]
    fn bundled_symbols_face_is_valid_ttf_or_otf() {
        assert!(
            FACE.len() > 1000,
            "bundled symbols font should be non-trivial"
        );
        assert_eq!(
            &FACE[0..4],
            &[0x00, 0x01, 0x00, 0x00],
            "expected TrueType header"
        );
    }
}
