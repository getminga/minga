//! Thin wrapper around POSIX regex (`regcomp`/`regexec`/`regfree`).
//!
//! Used by the predicate evaluator for `#match?` and `#not-match?` predicates in tree-sitter queries.

#![allow(unsafe_code)]

use std::ffi::CString;
use std::mem::MaybeUninit;
use std::ptr;

/// A compiled POSIX extended regular expression (`REG_EXTENDED | REG_NOSUB`).
pub struct CompiledRegex {
    inner: Box<MaybeUninit<libc::regex_t>>,
}

impl CompiledRegex {
    /// Compiles an extended POSIX regex pattern. Returns `None` if `pattern` contains NUL bytes or fails to compile.
    #[must_use]
    pub fn compile(pattern: &str) -> Option<Self> {
        let c_pattern = CString::new(pattern).ok()?;
        let mut inner = Box::new(MaybeUninit::<libc::regex_t>::uninit());
        // SAFETY: `inner` is valid writable storage for `regex_t` and `c_pattern` is NUL-terminated.
        let rc = unsafe {
            libc::regcomp(
                inner.as_mut_ptr(),
                c_pattern.as_ptr(),
                libc::REG_EXTENDED | libc::REG_NOSUB,
            )
        };
        if rc != 0 {
            return None;
        }
        Some(Self { inner })
    }

    /// Tests whether `text` matches this compiled regex.
    #[must_use]
    pub fn matches(&self, text: &[u8]) -> bool {
        const STACK_BUF_LEN: usize = 256;
        if text.len() < STACK_BUF_LEN {
            let mut stack_buf = MaybeUninit::<[u8; STACK_BUF_LEN]>::uninit();
            let buf_ptr = stack_buf.as_mut_ptr().cast::<u8>();
            // SAFETY: `text.len() < STACK_BUF_LEN`, so writing `text.len()` bytes plus one NUL byte stays within `stack_buf`, and `self.inner` was initialized by `regcomp`.
            let rc = unsafe {
                ptr::copy_nonoverlapping(text.as_ptr(), buf_ptr, text.len());
                buf_ptr.add(text.len()).write(0);
                libc::regexec(
                    self.inner.as_ptr(),
                    buf_ptr.cast::<libc::c_char>(),
                    0,
                    ptr::null_mut(),
                    0,
                )
            };
            return rc == 0;
        }

        let mut heap_buf = Vec::with_capacity(text.len() + 1);
        heap_buf.extend_from_slice(text);
        heap_buf.push(0);
        // SAFETY: `self.inner` was initialized by `regcomp`, and `heap_buf` is NUL-terminated.
        let rc = unsafe {
            libc::regexec(
                self.inner.as_ptr(),
                heap_buf.as_ptr().cast::<libc::c_char>(),
                0,
                ptr::null_mut(),
                0,
            )
        };
        rc == 0
    }
}

impl Drop for CompiledRegex {
    fn drop(&mut self) {
        // SAFETY: `self.inner` was successfully initialized by `regcomp` in `CompiledRegex::compile`.
        unsafe {
            libc::regfree(self.inner.as_mut_ptr());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::CompiledRegex;

    #[test]
    fn compile_and_match_simple_pattern() {
        let re = CompiledRegex::compile("^[A-Z]").expect("compile failed");
        assert!(re.matches(b"Foo"));
        assert!(re.matches(b"A"));
        assert!(!re.matches(b"foo"));
        assert!(!re.matches(b"123"));
    }

    #[test]
    fn compile_and_match_anchored_pattern() {
        let re = CompiledRegex::compile("^[A-Z][A-Z0-9_]+$").expect("compile failed");
        assert!(re.matches(b"FOO_BAR"));
        assert!(re.matches(b"ABC123"));
        assert!(!re.matches(b"FooBar"));
        assert!(!re.matches(b"foo"));
    }

    #[test]
    fn compile_and_match_underscore_prefix() {
        let re = CompiledRegex::compile("^_").expect("compile failed");
        assert!(re.matches(b"_unused"));
        assert!(re.matches(b"_"));
        assert!(!re.matches(b"used"));
    }

    #[test]
    fn compile_and_match_long_text() {
        let re = CompiledRegex::compile("^hello").expect("compile failed");
        let mut long = b"hello".to_vec();
        long.resize(512, b'x');
        assert!(re.matches(&long));
        assert!(!re.matches(&[b'a'; 512]));
    }

    #[test]
    fn invalid_regex_returns_none() {
        assert!(CompiledRegex::compile("[invalid").is_none());
    }
}
