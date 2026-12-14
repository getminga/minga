//! Dynamic loading of external tree-sitter grammar shared libraries (`.so` / `.dylib`) via `dlopen` and `dlsym`.

use std::ffi::{CStr, CString, c_void};
use std::fmt;
use std::mem;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::ptr::NonNull;
use std::sync::{Arc, Mutex, PoisonError};

use crate::Language;
use crate::ffi;

/// Serializes `dlopen`/`dlsym`/`dlerror`/`dlclose` calls because `dlerror` is not guaranteed thread-safe on all POSIX platforms.
static DL_MUTEX: Mutex<()> = Mutex::new(());

/// Owns an open `dlopen` handle and closes it on drop once no `Language`, `Parser`, `Tree`, or `Query` references remain.
pub(crate) struct DynamicHandle {
    handle: NonNull<c_void>,
}

#[allow(unsafe_code)]
// SAFETY: A loaded tree-sitter grammar's `TSLanguage` tables are immutable read-only data, and `dlclose` is serialized under `DL_MUTEX`.
unsafe impl Send for DynamicHandle {}
#[allow(unsafe_code)]
unsafe impl Sync for DynamicHandle {}

impl Drop for DynamicHandle {
    fn drop(&mut self) {
        let _guard = DL_MUTEX.lock().unwrap_or_else(PoisonError::into_inner);
        #[allow(unsafe_code)]
        unsafe {
            libc::dlclose(self.handle.as_ptr());
        }
    }
}

/// Errors returned by [`DynamicLanguage::load`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DynamicLoadError {
    /// The grammar name was empty or contained an interior NUL byte.
    InvalidName,
    /// The library path contained an interior NUL byte.
    InvalidPath,
    /// `dlopen` failed to open the shared library.
    LibraryLoadFailed(String),
    /// `dlsym` could not find the expected `tree_sitter_<name>` symbol.
    SymbolNotFound {
        /// The symbol name that was looked up.
        symbol: String,
        /// The OS error reported by `dlerror`, if any.
        detail: String,
    },
    /// The grammar constructor returned a null `TSLanguage` pointer.
    LanguageInitFailed,
    /// The grammar's ABI version is outside `[TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION, TREE_SITTER_LANGUAGE_VERSION]`.
    IncompatibleAbiVersion {
        /// ABI version reported by the loaded grammar.
        version: u32,
        /// Minimum ABI version supported by this runtime.
        min: u32,
        /// Maximum ABI version supported by this runtime.
        max: u32,
    },
    /// The grammar declares more symbols than fit in a 16-bit `TSSymbol`.
    TooManySymbols {
        /// Symbol count reported by the loaded grammar.
        symbol_count: u32,
    },
}

impl fmt::Display for DynamicLoadError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidName => write!(f, "invalid grammar name"),
            Self::InvalidPath => write!(f, "invalid library path"),
            Self::LibraryLoadFailed(msg) => write!(f, "failed to load grammar library: {msg}"),
            Self::SymbolNotFound { symbol, detail } => {
                if detail.is_empty() {
                    write!(f, "symbol '{symbol}' not found in grammar library")
                } else {
                    write!(
                        f,
                        "symbol '{symbol}' not found in grammar library: {detail}"
                    )
                }
            }
            Self::LanguageInitFailed => write!(f, "grammar constructor returned null"),
            Self::IncompatibleAbiVersion { version, min, max } => {
                write!(
                    f,
                    "incompatible grammar ABI version {version} (supported {min}..={max})"
                )
            }
            Self::TooManySymbols { symbol_count } => {
                write!(
                    f,
                    "grammar has {symbol_count} symbols, exceeding 16-bit TSSymbol limit"
                )
            }
        }
    }
}

impl std::error::Error for DynamicLoadError {}

/// A dynamically loaded tree-sitter grammar whose shared library remains mapped until this handle and every derived `Language`, `Parser`, `Tree`, and `Query` are dropped.
pub struct DynamicLanguage {
    name: String,
    lang_ptr: NonNull<ffi::TSLanguage>,
    handle: Arc<DynamicHandle>,
}

impl fmt::Debug for DynamicLanguage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DynamicLanguage")
            .field("name", &self.name)
            .field("lang_ptr", &self.lang_ptr)
            .finish()
    }
}

#[allow(unsafe_code)]
unsafe fn last_dlerror() -> String {
    unsafe {
        let err = libc::dlerror();
        if err.is_null() {
            String::new()
        } else {
            CStr::from_ptr(err).to_string_lossy().into_owned()
        }
    }
}

impl DynamicLanguage {
    /// Loads `tree_sitter_<name>` from the shared library at `path` and validates its ABI version and symbol count.
    pub fn load(name: &str, path: &Path) -> Result<Self, DynamicLoadError> {
        if name.is_empty() {
            return Err(DynamicLoadError::InvalidName);
        }
        let symbol_name = format!("tree_sitter_{name}");
        let c_symbol =
            CString::new(symbol_name.as_str()).map_err(|_| DynamicLoadError::InvalidName)?;
        let c_path =
            CString::new(path.as_os_str().as_bytes()).map_err(|_| DynamicLoadError::InvalidPath)?;

        let (dl_handle, lang_ptr) = {
            let guard = DL_MUTEX.lock().unwrap_or_else(PoisonError::into_inner);

            #[allow(unsafe_code)]
            let raw_handle = unsafe {
                // Clear any stale error before dlopen.
                let _ = libc::dlerror();
                libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL)
            };

            let Some(non_null_handle) = NonNull::new(raw_handle) else {
                #[allow(unsafe_code)]
                let detail = unsafe { last_dlerror() };
                return Err(DynamicLoadError::LibraryLoadFailed(detail));
            };

            #[allow(unsafe_code)]
            let sym_ptr = unsafe {
                let _ = libc::dlerror();
                libc::dlsym(non_null_handle.as_ptr(), c_symbol.as_ptr())
            };

            if sym_ptr.is_null() {
                #[allow(unsafe_code)]
                let detail = unsafe { last_dlerror() };
                #[allow(unsafe_code)]
                unsafe {
                    libc::dlclose(non_null_handle.as_ptr());
                }
                return Err(DynamicLoadError::SymbolNotFound {
                    symbol: symbol_name,
                    detail,
                });
            }

            #[allow(unsafe_code)]
            let ctor: unsafe extern "C" fn() -> *const ffi::TSLanguage =
                unsafe { mem::transmute(sym_ptr) };
            #[allow(unsafe_code)]
            let raw_lang = unsafe { ctor() };

            let Some(lang_ptr) = NonNull::new(raw_lang.cast_mut()) else {
                #[allow(unsafe_code)]
                unsafe {
                    libc::dlclose(non_null_handle.as_ptr());
                }
                return Err(DynamicLoadError::LanguageInitFailed);
            };

            drop(guard);
            (
                Arc::new(DynamicHandle {
                    handle: non_null_handle,
                }),
                lang_ptr,
            )
        };

        #[allow(unsafe_code)]
        let version = unsafe { ffi::ts_language_abi_version(lang_ptr.as_ptr()) };
        if !(ffi::TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION..=ffi::TREE_SITTER_LANGUAGE_VERSION)
            .contains(&version)
        {
            return Err(DynamicLoadError::IncompatibleAbiVersion {
                version,
                min: ffi::TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION,
                max: ffi::TREE_SITTER_LANGUAGE_VERSION,
            });
        }

        #[allow(unsafe_code)]
        let symbol_count = unsafe { ffi::ts_language_symbol_count(lang_ptr.as_ptr()) };
        if symbol_count > u32::from(u16::MAX) {
            return Err(DynamicLoadError::TooManySymbols { symbol_count });
        }

        Ok(Self {
            name: name.to_owned(),
            lang_ptr,
            handle: dl_handle,
        })
    }

    /// Returns the grammar name passed to [`DynamicLanguage::load`].
    #[must_use]
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Returns a [`Language`] handle backed by this loaded shared library.
    #[must_use]
    pub fn language(&self) -> Language {
        Language::from_dynamic(self.lang_ptr, Arc::clone(&self.handle))
    }
}
