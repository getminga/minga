//! Narrow C ABI staticlib wrapping `minga-wire` and `minga-model` for the macOS frontend.
//!
//! All state logic lives in safe Rust modules (`stream`, `state`, `encode`),
//! while `ffi` exposes the `extern "C"` boundary with `std::panic::catch_unwind`
//! guards and documented borrowed-pointer lifetimes.

pub mod encode;
pub mod facts;
pub mod ffi;
pub mod outbound;
pub mod quit;
pub mod state;
pub mod stream;
pub mod weight;

pub use state::{FeedSummary, FontState, MingaCore, SidecarState};
pub use stream::{PacketAssembler, StreamError};

#[cfg(test)]
mod committed_golden_tests;
#[cfg(test)]
#[allow(unsafe_code)]
mod effect_tests;
#[cfg(test)]
mod golden_fixture_tests;
#[cfg(test)]
mod prepared_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use minga_frontend_core::{Effect, QuitPhase};
    use minga_model::pure::theme::REQUIRED_THEME_SLOTS;
    use minga_wire::MAX_PACKET_BYTES;
    use minga_wire::codec::{write_string16, write_u16, write_u32, write_u64};
    use minga_wire::generated::opcodes;

    pub(super) fn packet4(body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(4 + body.len());
        write_u32(&mut out, body.len() as u32);
        out.extend_from_slice(body);
        out
    }

    pub(super) fn begin_frame(frame_seq: u32, base_frame_seq: u32, generation: u32) -> Vec<u8> {
        let mut out = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut out, frame_seq);
        write_u32(&mut out, base_frame_seq);
        write_u32(&mut out, generation);
        out
    }

    pub(super) fn commit_frame(frame_seq: u32, input_seq: u32) -> Vec<u8> {
        let mut out = vec![opcodes::COMMIT_FRAME];
        write_u32(&mut out, frame_seq);
        write_u32(&mut out, input_seq);
        out
    }

    pub(super) fn full_theme_cmd() -> Vec<u8> {
        let mut out = vec![opcodes::GUI_THEME, REQUIRED_THEME_SLOTS.len() as u8];
        for (i, &slot) in REQUIRED_THEME_SLOTS.iter().enumerate() {
            out.push(slot);
            if slot == 0x01 {
                out.extend_from_slice(&[0x1E, 0x20, 0x29]); // editor_bg
            } else if slot == 0x02 {
                out.extend_from_slice(&[0xC6, 0xD0, 0xF5]); // editor_fg
            } else if slot == 0x40 {
                out.extend_from_slice(&[0xCA, 0x9E, 0xE6]); // accent
            } else {
                let v = (i as u8).wrapping_mul(3);
                out.extend_from_slice(&[v, v.wrapping_add(1), v.wrapping_add(2)]);
            }
        }
        out
    }

    fn set_font_cmd(family: &[u8], size: u16, weight: u8, ligatures: bool) -> Vec<u8> {
        let mut out = vec![opcodes::SET_FONT];
        write_u16(&mut out, size);
        out.push(weight);
        out.push(u8::from(ligatures));
        write_string16(&mut out, family).unwrap();
        out
    }

    pub(super) fn gui_window_content_cmd(
        window_id: u16,
        cursor_row: u16,
        cursor_col: u16,
        rows: &[(u64, u32, &[u8])],
    ) -> Vec<u8> {
        let mut payload = Vec::new();
        // section count = 3 (header 0x01, rows 0x02, geometry 0x08)
        payload.push(3);

        // Section 0x01: header (14 bytes: window_id(2), flags(1), cursor_row(2), cursor_col(2), cursor_shape(1), scroll_left(2), content_epoch(4))
        payload.push(0x01);
        write_u32(&mut payload, 14);
        write_u16(&mut payload, window_id);
        payload.push(0x02); // cursor_visible
        write_u16(&mut payload, cursor_row);
        write_u16(&mut payload, cursor_col);
        payload.push(1); // beam
        write_u16(&mut payload, 0); // scroll_left
        write_u32(&mut payload, 7); // content_epoch

        // Section 0x02: rows
        let mut rows_sec = Vec::new();
        write_u32(&mut rows_sec, rows.len() as u32);
        for (idx, (row_id, buf_line, text)) in rows.iter().enumerate() {
            rows_sec.push(0); // row_type normal
            write_u64(&mut rows_sec, *row_id);
            write_u32(&mut rows_sec, *buf_line);
            write_u32(&mut rows_sec, (idx as u32) + 100); // content_hash
            write_u32(&mut rows_sec, 1); // source_lines
            write_u32(&mut rows_sec, text.len() as u32);
            rows_sec.extend_from_slice(text);
            // 1 span on the first row, 0 on others
            if idx == 0 {
                write_u16(&mut rows_sec, 1);
                write_u16(&mut rows_sec, 0); // start_col
                write_u16(&mut rows_sec, text.len() as u16); // end_col
                rows_sec.extend_from_slice(&[0xFF, 0xAA, 0x11]); // fg (24-bit RGB)
                rows_sec.extend_from_slice(&[0x00, 0x00, 0x00]); // bg (24-bit RGB)
                rows_sec.push(0x01); // attrs bold
                rows_sec.push(5); // font_weight Bold
                rows_sec.push(0); // font_id
            } else {
                write_u16(&mut rows_sec, 0);
            }
            write_u16(&mut rows_sec, 0); // inline_objects
        }
        payload.push(0x02);
        write_u32(&mut payload, rows_sec.len() as u32);
        payload.extend_from_slice(&rows_sec);

        // Section 0x08: geometry
        let mut geom_sec = Vec::new();
        write_u16(&mut geom_sec, window_id);
        for _ in 0..5 {
            // 5 rects (total, content, text, gutter, clip): row(2), col(2), width(2), height(2)
            write_u16(&mut geom_sec, 0);
            write_u16(&mut geom_sec, 0);
            write_u16(&mut geom_sec, 80);
            write_u16(&mut geom_sec, 24);
        }
        write_u32(&mut geom_sec, 0); // viewport_top
        write_u16(&mut geom_sec, 0); // viewport_left
        write_u16(&mut geom_sec, 24); // viewport_rows
        write_u16(&mut geom_sec, 80); // viewport_cols
        write_u32(&mut geom_sec, rows.len() as u32); // viewport_total_lines
        write_u32(&mut geom_sec, 0); // viewport_visual_row_offset
        write_u32(&mut geom_sec, rows.len() as u32); // viewport_total_visual_rows
        write_u16(&mut geom_sec, 4); // line_number_width
        write_u16(&mut geom_sec, 2); // sign_col_width
        geom_sec.push(0); // hit_regions count (u8)

        payload.push(0x08);
        write_u32(&mut payload, geom_sec.len() as u32);
        payload.extend_from_slice(&geom_sec);

        let mut cmd = vec![opcodes::GUI_WINDOW_CONTENT];
        write_u32(&mut cmd, payload.len() as u32);
        cmd.extend_from_slice(&payload);
        cmd
    }

    #[test]
    fn split_packet_streaming_commits_valid_keyframe_and_queues_applied() {
        let mut core = MingaCore::new();

        let mut frame = Vec::new();
        frame.extend(begin_frame(1, 0, 1));
        frame.extend(set_font_cmd(b"JetBrains Mono", 14, 2, true));
        frame.extend(full_theme_cmd());
        frame.extend(gui_window_content_cmd(
            1,
            1,
            4,
            &[(10, 0, b"fn main() {}"), (11, 1, b"    println!(\"hi\");")],
        ));
        frame.extend(commit_frame(1, 0));

        let framed = packet4(&frame);
        // Feed 3 bytes at a time to exercise partial packet buffering across calls.
        let mut committed = 0;
        for chunk in framed.chunks(3) {
            let summary = core.feed_bytes(chunk);
            assert!(summary.ok);
            committed += summary.frames_committed;
        }
        assert_eq!(committed, 1);
        assert_eq!(core.revision(), 1);
        assert_eq!(core.committed().last_applied_frame_seq(), 1);
        assert_eq!(core.committed().theme().color(0x01), Some(0x1E2029));
        assert_eq!(core.committed().theme().color(0x02), Some(0xC6D0F5));
        assert_eq!(core.committed().theme().color(0x40), Some(0xCA9EE6));

        let font = core.sidecar().font.as_ref().expect("font set");
        assert_eq!(font.family, "JetBrains Mono");
        assert_eq!(font.size, 14);
        assert!(font.ligatures);

        let window = core.committed().window(1).expect("window 1");
        assert_eq!(window.store().len(), 2);
        assert_eq!(window.store().row(0).unwrap().text(), "fn main() {}");
        assert_eq!(window.store().row(0).unwrap().spans().len(), 1);
        assert_eq!(
            window.store().row(1).unwrap().text(),
            "    println!(\"hi\");"
        );

        let outbound = core.take_outbound().expect("frame_applied queued");
        assert_eq!(
            outbound,
            packet4(&[opcodes::FRAME_APPLIED, 0, 0, 0, 1, 0, 0, 0, 1])
        );
        assert!(core.take_outbound().is_none());
    }

    #[test]
    fn rejected_frame_leaves_committed_model_and_revision_untouched() {
        let mut core = MingaCore::new();

        // First commit a valid keyframe (seq 1).
        let mut kf = Vec::new();
        kf.extend(begin_frame(1, 0, 1));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
        kf.extend(commit_frame(1, 0));
        assert_eq!(core.feed_bytes(&packet4(&kf)).frames_committed, 1);
        assert_eq!(core.revision(), 1);
        let _ = core.take_outbound();

        // Feed a delta frame with wrong base_frame_seq (base 99 != 1) that also tries to change font.
        let mut bad_delta = Vec::new();
        bad_delta.extend(begin_frame(2, 99, 1));
        bad_delta.extend(set_font_cmd(b"BadFont", 99, 2, false));
        bad_delta.extend(commit_frame(2, 0));
        let summary = core.feed_bytes(&packet4(&bad_delta));
        assert!(summary.ok);
        assert_eq!(summary.frames_committed, 0);
        assert_eq!(summary.frames_rejected, 1);
        assert_eq!(summary.revision, 1);
        assert!(core.sidecar().font.is_none());
        assert_eq!(
            core.committed()
                .window(1)
                .unwrap()
                .store()
                .row(0)
                .unwrap()
                .text(),
            "hello"
        );

        let rejected = core.take_outbound().expect("frame_rejected queued");
        // payload: opcode(1) + gen(4) + seq(4) + last_applied(4) + reason(1) + disposition(1) = 15
        assert_eq!(
            u32::from_be_bytes([rejected[0], rejected[1], rejected[2], rejected[3]]),
            15
        );
        assert_eq!(rejected[4], opcodes::FRAME_REJECTED);
    }

    #[test]
    fn oversized_packet_length_fails_cleanly() {
        let mut core = MingaCore::new();
        let mut bad = Vec::new();
        write_u32(&mut bad, (MAX_PACKET_BYTES + 1) as u32);
        bad.push(opcodes::BEGIN_FRAME);
        let summary = core.feed_bytes(&bad);
        assert!(!summary.ok);
        assert_eq!(summary.revision, 0);
    }

    type AuthorshipRegionSpec = (u8, u64, u32, u32, u32);

    fn gui_gutter_cmd(
        window_id: u16,
        is_active: u8,
        resident: Option<(u32, u32, u8)>,
        authorship_snapshot: Option<(u64, &[AuthorshipRegionSpec])>,
    ) -> Vec<u8> {
        let mut sections: Vec<(u8, Vec<u8>)> = Vec::new();

        // Section 1: GuiGutterWindow
        let mut win = Vec::new();
        write_u16(&mut win, window_id);
        write_u16(&mut win, 0); // content_row
        write_u16(&mut win, 0); // content_col
        write_u16(&mut win, 24); // content_height
        win.push(is_active);
        write_u16(&mut win, 80); // content_width
        sections.push((1, win));

        // Section 2: GuiGutterConfig
        let mut cfg = Vec::new();
        write_u32(&mut cfg, 5); // cursor_line
        cfg.push(1); // LineNumberStyle::Absolute
        cfg.push(4); // line_number_width
        cfg.push(3); // sign_col_width
        sections.push((2, cfg));

        if let Some((epoch, line_count, retain_overrides)) = resident {
            let mut res = Vec::new();
            write_u32(&mut res, epoch);
            write_u32(&mut res, line_count);
            res.push(retain_overrides);
            sections.push((4, res));
            if retain_overrides == 0 {
                let mut ov = Vec::new();
                write_u16(&mut ov, 0); // 0 overrides
                sections.push((5, ov));
            }
        } else {
            // Dense empty entries section 3
            let mut ent = Vec::new();
            write_u16(&mut ent, 0);
            sections.push((3, ent));
        }

        if let Some((revision, regions)) = authorship_snapshot {
            let mut auth = Vec::new();
            auth.push(0); // snapshot
            write_u64(&mut auth, 0); // base_revision
            write_u64(&mut auth, revision);
            sections.push((6, auth));

            let mut added = Vec::new();
            write_u16(&mut added, regions.len() as u16);
            for &(role, unit, first_line, first_column, last_line) in regions {
                added.push(role);
                write_u64(&mut added, unit);
                write_u32(&mut added, first_line);
                write_u32(&mut added, first_column);
                write_u32(&mut added, last_line);
            }
            sections.push((7, added));
        }

        let mut cmd = vec![opcodes::GUI_GUTTER, sections.len() as u8];
        for (id, body) in sections {
            cmd.push(id);
            write_u16(&mut cmd, body.len() as u16);
            cmd.extend_from_slice(&body);
        }
        cmd
    }

    fn gui_focus_owner_cmd(responder: u8, surface: u8, window_id: u32, generation: u32) -> Vec<u8> {
        let mut body = Vec::new();
        body.push(responder);
        body.push(surface);
        write_u32(&mut body, window_id);
        write_u32(&mut body, generation);
        let mut cmd = vec![opcodes::GUI_FOCUS_OWNER];
        write_u16(&mut cmd, body.len() as u16);
        cmd.extend_from_slice(&body);
        cmd
    }

    pub(super) fn gui_line_spacing_cmd(spacing_x100: u16) -> Vec<u8> {
        let mut cmd = vec![opcodes::GUI_LINE_SPACING];
        write_u16(&mut cmd, 2);
        write_u16(&mut cmd, spacing_x100);
        cmd
    }

    fn gui_cursor_animation_cmd(enabled: bool) -> Vec<u8> {
        let mut cmd = vec![opcodes::GUI_CURSOR_ANIMATION];
        write_u16(&mut cmd, 1);
        cmd.push(u8::from(enabled));
        cmd
    }

    pub(super) fn set_title_cmd(title: &[u8]) -> Vec<u8> {
        let mut cmd = vec![opcodes::SET_TITLE];
        write_u16(&mut cmd, title.len() as u16);
        cmd.extend_from_slice(title);
        cmd
    }

    fn quit_response_cmd(
        request_id: u32,
        outcome: u8,
        dirty_count: u16,
        buf_name: &[u8],
        detail: &[u8],
    ) -> Vec<u8> {
        let mut body = Vec::new();
        write_u32(&mut body, request_id);
        body.push(outcome);
        write_u16(&mut body, dirty_count);
        write_string16(&mut body, buf_name).unwrap();
        write_string16(&mut body, detail).unwrap();
        let mut cmd = vec![opcodes::APPLICATION_QUIT_RESPONSE];
        write_u16(&mut cmd, body.len() as u16);
        cmd.extend_from_slice(&body);
        cmd
    }

    #[test]
    fn chrome_stage_rejects_invalid_gutter_atomically() {
        let mut core = MingaCore::new();

        // Keyframe with window 1 + dense gutter.
        let mut kf = Vec::new();
        kf.extend(begin_frame(1, 0, 1));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
        kf.extend(gui_gutter_cmd(1, 1, None, None));
        kf.extend(commit_frame(1, 0));
        assert_eq!(core.feed_bytes(&packet4(&kf)).frames_committed, 1);
        assert_eq!(core.revision(), 1);
        let _ = core.take_outbound();

        // Delta frame trying to retain non-existent resident gutter overrides and change title.
        let mut bad = Vec::new();
        bad.extend(begin_frame(2, 1, 1));
        bad.extend(set_title_cmd(b"Should Not Commit"));
        bad.extend(gui_gutter_cmd(1, 1, Some((7, 1, 1)), None));
        bad.extend(commit_frame(2, 0));
        let summary = core.feed_bytes(&packet4(&bad));
        assert!(summary.ok);
        assert_eq!(summary.frames_committed, 0);
        assert_eq!(summary.frames_rejected, 1);
        assert_eq!(summary.revision, 1);
        // No title effect queued from rejected frame.
        assert!(core.take_effect().is_none());
        let rejected = core.take_outbound().expect("frame_rejected queued");
        assert_eq!(rejected[4], opcodes::FRAME_REJECTED);
    }

    #[test]
    fn chrome_effects_and_quit_handshake_roundtrip_via_core() {
        let mut core = MingaCore::new();
        assert_eq!(core.quit().begin(false).send_request, Some(1));
        assert!(core.quit().request_sent(true).pending);
        assert_eq!(core.quit().begin(false).send_request, None);

        let mut kf = Vec::new();
        kf.extend(begin_frame(1, 0, 1));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"line one")]));
        kf.extend(gui_gutter_cmd(1, 1, None, Some((10, &[(0, 42, 0, 0, 0)]))));
        kf.extend(gui_focus_owner_cmd(0, 0, 1, 9));
        kf.extend(gui_line_spacing_cmd(125));
        kf.extend(gui_cursor_animation_cmd(false));
        kf.extend(set_title_cmd(b"lib/app.ex"));
        kf.extend(quit_response_cmd(1, 0, 1, b"notes.md", b""));
        kf.extend(commit_frame(1, 77));

        let summary = core.feed_bytes(&packet4(&kf));
        assert_eq!(summary.frames_committed, 1);
        assert_eq!(core.chrome().line_spacing_x100(), 125);
        assert_eq!(core.chrome().cursor_animation(), Some(false));
        assert_eq!(core.chrome().last_input_seq(), 77);

        // Feeding never moves the quit; the shell applies the response effect on its own thread.
        assert_eq!(core.quit().phase(), QuitPhase::Awaiting(1));
        let needs_decision = std::iter::from_fn(|| core.take_effect())
            .find_map(|effect| match effect {
                Effect::QuitResponse(response) => Some(response),
                _ => None,
            })
            .expect("the quit response is a committed effect");
        let released = core.quit().receive(&needs_decision).unwrap();
        assert_eq!(released.reply_to_host, Some(false));

        let mut proceed = Vec::new();
        proceed.extend(quit_response_cmd(1, 1, 0, b"", b""));
        let _ = core.feed_bytes(&packet4(&proceed));
        let Some(Effect::QuitResponse(proceeding)) = core.take_effect() else {
            panic!("expected the proceeding response");
        };
        core.quit().receive(&proceeding).unwrap();
        assert_eq!(core.quit().phase(), QuitPhase::Proceeding(1));
    }

    #[test]
    fn malformed_authorship_rejects_atomically_without_leaking_effects() {
        let mut core = MingaCore::new();

        // Commit valid baseline keyframe first.
        let mut kf = Vec::new();
        kf.extend(begin_frame(1, 0, 1));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
        kf.extend(gui_gutter_cmd(1, 1, None, Some((10, &[(0, 42, 0, 0, 0)]))));
        kf.extend(commit_frame(1, 0));
        assert_eq!(core.feed_bytes(&packet4(&kf)).frames_committed, 1);
        let _ = core.take_outbound();

        // Malformed authorship cases: zero snapshot revision, inverted range, pending unit zero.
        let malformed_gutters = [
            gui_gutter_cmd(1, 1, None, Some((0, &[(0, 42, 0, 0, 0)]))),
            gui_gutter_cmd(1, 1, None, Some((11, &[(2, 0, 3, 0, 1)]))),
            gui_gutter_cmd(1, 1, None, Some((11, &[(0, 0, 0, 0, 0)]))),
        ];
        for (idx, bad_gutter) in malformed_gutters.into_iter().enumerate() {
            let mut bad = Vec::new();
            bad.extend(begin_frame((idx + 2) as u32, 1, 1));
            bad.extend(set_title_cmd(b"Leaked Title"));
            bad.extend(bad_gutter);
            bad.extend(commit_frame((idx + 2) as u32, 0));
            let summary = core.feed_bytes(&packet4(&bad));
            assert_eq!(summary.frames_committed, 0);
            assert_eq!(summary.frames_rejected, 1);
            assert_eq!(summary.revision, 1);
            assert!(core.take_effect().is_none());
            let _ = core.take_outbound();
        }
    }

    /// Appends one more section to a `gui_gutter_cmd` command, bumping its section count.
    fn with_extra_gutter_section(mut cmd: Vec<u8>, id: u8, body: &[u8]) -> Vec<u8> {
        cmd[1] += 1;
        cmd.push(id);
        write_u16(&mut cmd, body.len() as u16);
        cmd.extend_from_slice(body);
        cmd
    }

    fn label_table(unit: u64, label: &[u8]) -> Vec<u8> {
        let mut body = Vec::new();
        write_u16(&mut body, 1);
        write_u64(&mut body, unit);
        write_u16(&mut body, label.len() as u16);
        body.extend_from_slice(label);
        body
    }

    /// `docs/GUI_PROTOCOL.md` sets no rule against a repeated `gui_gutter` section, and the generated decoder, whose round trip the Aeneas proofs cover, keeps the last copy of a repeated section. So the core commits the last authorship header or label table rather than refusing the frame.
    #[test]
    fn a_repeated_authorship_header_or_label_table_takes_its_last_copy() {
        let mut core = MingaCore::new();
        let mut kf = Vec::new();
        kf.extend(begin_frame(1, 0, 1));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
        kf.extend(with_extra_gutter_section(
            gui_gutter_cmd(1, 1, None, Some((10, &[(0, 42, 0, 0, 0)]))),
            0x0D,
            &label_table(42, b"agent"),
        ));
        kf.extend(commit_frame(1, 0));
        assert_eq!(core.feed_bytes(&packet4(&kf)).frames_committed, 1);
        let _ = core.take_outbound();
        let committed = |core: &MingaCore| {
            let authorship = core
                .chrome()
                .window(1)
                .and_then(|w| w.gutter.as_ref())
                .and_then(|g| g.authorship.clone())
                .expect("committed authorship");
            (
                authorship.revision,
                authorship.unit_labels.get(&42).cloned(),
            )
        };
        assert_eq!(committed(&core), (10, Some("agent".to_string())));

        let mut header = vec![0];
        write_u64(&mut header, 0);
        write_u64(&mut header, 12);
        let repeats = [
            ("authorship header", 0x06, header, (12, "agent")),
            (
                "label table",
                0x0D,
                label_table(42, b"other"),
                (11, "other"),
            ),
        ];
        for (idx, (name, id, body, (revision, label))) in repeats.into_iter().enumerate() {
            let seq = (idx + 2) as u32;
            let base = gui_gutter_cmd(1, 1, None, Some((11, &[(0, 42, 0, 0, 0)])));
            let base = with_extra_gutter_section(base, 0x0D, &label_table(42, b"agent"));
            let mut frame = Vec::new();
            frame.extend(begin_frame(seq, seq - 1, 1));
            frame.extend(with_extra_gutter_section(base, id, &body));
            frame.extend(commit_frame(seq, 0));
            let summary = core.feed_bytes(&packet4(&frame));
            assert_eq!(summary.frames_committed, 1, "{name}");
            assert_eq!(summary.frames_rejected, 0, "{name}");
            let _ = core.take_outbound();
            assert_eq!(
                committed(&core),
                (revision, Some(label.to_string())),
                "{name}"
            );
        }

        // Region chunks accumulate: a second 0x07 chunk adds its regions.
        let mut chunk = Vec::new();
        write_u16(&mut chunk, 1);
        chunk.push(0);
        write_u64(&mut chunk, 42);
        write_u32(&mut chunk, 2);
        write_u32(&mut chunk, 0);
        write_u32(&mut chunk, 2);
        let mut good = Vec::new();
        good.extend(begin_frame(4, 3, 1));
        good.extend(with_extra_gutter_section(
            gui_gutter_cmd(1, 1, None, Some((11, &[(0, 42, 0, 0, 0)]))),
            0x07,
            &chunk,
        ));
        good.extend(commit_frame(4, 0));
        assert_eq!(core.feed_bytes(&packet4(&good)).frames_committed, 1);
        assert_eq!(committed(&core).0, 11);
    }

    /// The reference's own gutter that sends its authorship revision (0x06) and label table (0x0D) twice, the first copies a retain with no base and a stale label (`minga_reference::gutter::repeated_authorship`): the stream delivers the frame with the command `gutter::meaning` reads, and the core commits the last copies.
    #[test]
    fn the_reference_gutter_that_repeats_its_authorship_is_delivered_as_its_meaning_and_committed()
    {
        use minga_model::connection::Delivery;
        use minga_reference::gutter;
        use minga_reference::state::StoreMode;

        let window = minga_reference::bugs::text_window(1, 7, StoreMode::Resident, &["hello"]);
        let sections = gutter::repeated_authorship(&window);
        let mut frame = Vec::new();
        frame.extend(begin_frame(1, 0, 1));
        frame.extend(full_theme_cmd());
        // The same window as `window`, one line in content epoch 7, sent as a resident store (header flag 0x04).
        let mut content = gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]);
        assert_eq!(content[13], 0x02, "the header's flags byte");
        content[13] |= 0x04;
        frame.extend(content);
        frame.extend(gutter::bytes(&sections));
        frame.extend(commit_frame(1, 0));

        let mut framer = PacketAssembler::default();
        framer.push(&packet4(&frame));
        let delivered = framer
            .next_packet_deliveries()
            .unwrap()
            .expect("a whole packet");
        let [Delivery::Frame(delivered)] = delivered.as_slice() else {
            panic!("expected one delivered frame, got {delivered:?}");
        };
        let decoded = delivered
            .commands
            .iter()
            .find_map(|command| match command {
                minga_wire::Command::GuiGutter(gutter) => Some(gutter),
                _ => None,
            })
            .expect("the frame carries its gutter");
        assert_eq!(*decoded, gutter::meaning(&sections));

        let mut core = MingaCore::new();
        let summary = core.feed_bytes(&packet4(&frame));
        assert_eq!((summary.frames_committed, summary.frames_rejected), (1, 0));
        let authorship = core
            .chrome()
            .window(1)
            .and_then(|w| w.gutter.as_ref())
            .and_then(|g| g.authorship.clone())
            .expect("committed authorship");
        assert_eq!(authorship.revision, 2);
        assert_eq!(
            authorship.unit_labels.get(&7).map(String::as_str),
            Some("agent")
        );
    }

    #[test]
    fn stale_quit_response_changes_nothing_when_applied() {
        let mut core = MingaCore::new();
        assert_eq!(core.quit().begin(false).send_request, Some(1));
        core.quit().request_sent(true);

        let stale = quit_response_cmd(2, 1, 0, b"", b"");
        let summary = core.feed_bytes(&packet4(&stale));
        assert!(summary.ok);
        let Some(Effect::QuitResponse(response)) = core.take_effect() else {
            panic!("expected the stale response effect");
        };
        assert_eq!(core.quit().receive(&response), None);
        assert_eq!(core.quit().phase(), QuitPhase::Awaiting(1));
    }

    #[test]
    fn reset_probe_exits_discard_mode_and_resets_admission_while_keeping_committed_snapshot() {
        let mut core = MingaCore::new();

        // Commit a keyframe (gen 2, seq 5).
        let mut kf = Vec::new();
        kf.extend(begin_frame(5, 0, 2));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(10, 0, b"keep live")]));
        kf.extend(commit_frame(5, 0));
        assert_eq!(core.feed_bytes(&packet4(&kf)).frames_committed, 1);
        let _ = core.take_outbound();

        // Fail inside an open transaction so PacketAssembler enters discarding mode (missing commit_frame).
        let mut broken = Vec::new();
        broken.extend(begin_frame(6, 5, 2));
        broken.push(0x7F); // invalid opcode puts assembler into discarding mode
        let fail_summary = core.feed_bytes(&packet4(&broken));
        assert!(fail_summary.ok);
        assert_eq!(fail_summary.frames_rejected, 1);
        let _ = core.take_outbound();

        // Send a trailing ResetProbe inside its own packet while discarding: must exit discard mode, preserve rows, reset identity, and emit ResetProbe effect.
        let mut probe = vec![opcodes::RESET_PROBE];
        write_u32(&mut probe, 42);
        let probe_summary = core.feed_bytes(&packet4(&probe));
        assert!(probe_summary.ok);
        assert_eq!(probe_summary.last_applied_generation, 0);
        assert_eq!(probe_summary.last_applied_frame_seq, 0);
        assert_eq!(
            core.committed()
                .window(1)
                .unwrap()
                .store()
                .row(0)
                .unwrap()
                .text(),
            "keep live"
        );
        assert_eq!(core.take_effect(), Some(Effect::ResetProbe { epoch: 42 }));

        // Replacement keyframe starting at generation 1, seq 1 is admitted cleanly.
        let mut next_kf = Vec::new();
        next_kf.extend(begin_frame(1, 0, 1));
        next_kf.extend(full_theme_cmd());
        next_kf.extend(gui_window_content_cmd(1, 0, 0, &[(20, 0, b"replaced")]));
        next_kf.extend(commit_frame(1, 0));
        let next_summary = core.feed_bytes(&packet4(&next_kf));
        assert_eq!(next_summary.frames_committed, 1);
        assert_eq!(next_summary.last_applied_generation, 1);
        assert_eq!(next_summary.last_applied_frame_seq, 1);
        assert_eq!(
            core.committed()
                .window(1)
                .unwrap()
                .store()
                .row(0)
                .unwrap()
                .text(),
            "replaced"
        );
    }
}

#[cfg(test)]
#[allow(unsafe_code)]
mod ffi_tests {
    use super::ffi::*;
    use minga_model::pure::theme::REQUIRED_THEME_SLOTS;
    use minga_wire::codec::{write_string16, write_u16, write_u32, write_u64};
    use minga_wire::generated::opcodes;
    use std::ptr;
    use std::slice;

    fn packet4(body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(4 + body.len());
        write_u32(&mut out, body.len() as u32);
        out.extend_from_slice(body);
        out
    }

    fn build_valid_keyframe() -> Vec<u8> {
        let mut out = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut out, 1);
        write_u32(&mut out, 0);
        write_u32(&mut out, 1);

        out.push(opcodes::SET_FONT);
        write_u16(&mut out, 13);
        out.push(2);
        out.push(0);
        write_string16(&mut out, b"Menlo").unwrap();

        out.push(opcodes::GUI_THEME);
        out.push(REQUIRED_THEME_SLOTS.len() as u8);
        for &slot in &REQUIRED_THEME_SLOTS {
            out.push(slot);
            if slot == 0x01 {
                out.extend_from_slice(&[0x10, 0x11, 0x12]);
            } else if slot == 0x02 {
                out.extend_from_slice(&[0xF0, 0xF1, 0xF2]);
            } else if slot == 0x40 {
                out.extend_from_slice(&[0xAA, 0xBB, 0xCC]);
            } else {
                out.extend_from_slice(&[1, 2, 3]);
            }
        }

        let mut payload = Vec::new();
        payload.push(2); // header + rows
        payload.push(0x01);
        write_u32(&mut payload, 14);
        write_u16(&mut payload, 1); // window_id
        payload.push(0x02); // cursor visible
        write_u16(&mut payload, 0);
        write_u16(&mut payload, 3);
        payload.push(0); // block
        write_u16(&mut payload, 0);
        write_u32(&mut payload, 1);

        let mut rows_sec = Vec::new();
        write_u32(&mut rows_sec, 1);
        rows_sec.push(0);
        write_u64(&mut rows_sec, 42);
        write_u32(&mut rows_sec, 0);
        write_u32(&mut rows_sec, 999);
        write_u32(&mut rows_sec, 1);
        let text = b"zero-copy utf8 \xE2\x9C\x93";
        write_u32(&mut rows_sec, text.len() as u32);
        rows_sec.extend_from_slice(text);
        write_u16(&mut rows_sec, 1); // 1 span
        write_u16(&mut rows_sec, 0);
        write_u16(&mut rows_sec, 9);
        rows_sec.extend_from_slice(&[0x11, 0x22, 0x33]);
        rows_sec.extend_from_slice(&[0x00, 0x00, 0x00]);
        rows_sec.push(0x05);
        rows_sec.push(5);
        rows_sec.push(0);
        write_u16(&mut rows_sec, 0);

        payload.push(0x02);
        write_u32(&mut payload, rows_sec.len() as u32);
        payload.extend_from_slice(&rows_sec);

        out.push(opcodes::GUI_WINDOW_CONTENT);
        write_u32(&mut out, payload.len() as u32);
        out.extend_from_slice(&payload);

        out.push(opcodes::COMMIT_FRAME);
        write_u32(&mut out, 1);
        write_u32(&mut out, 0);
        packet4(&out)
    }

    #[test]
    fn ffi_zero_copy_rows_theme_font_and_outbound_round_trip() {
        let handle = minga_core_new();
        assert!(!handle.is_null());

        let frame = build_valid_keyframe();
        let mut status = MingaFeedStatus::default();
        // SAFETY: `handle`, `frame`, and `status` are valid for this test.
        unsafe {
            assert!(minga_core_feed_bytes(
                handle,
                frame.as_ptr(),
                frame.len(),
                &mut status
            ));
            assert!(status.ok);
            assert_eq!(status.revision, 1);
            assert_eq!(status.frames_committed, 1);
            assert_eq!(minga_core_revision(handle), 1);

            let ident = minga_core_frame_identity(handle);
            assert!(ident.has_identity);
            assert_eq!(ident.generation, 1);
            assert_eq!(ident.frame_seq, 1);

            let theme = minga_core_theme_summary(handle);
            assert!(theme.has_theme);
            assert_eq!(theme.editor_bg, 0x101112);
            assert_eq!(theme.editor_fg, 0xF0F1F2);
            assert_eq!(theme.accent, 0xAABBCC);
            let mut slot_rgb = 0u32;
            assert!(minga_core_theme_rgb(handle, 0x40, &mut slot_rgb));
            assert_eq!(slot_rgb, 0xAABBCC);

            let font = minga_core_font(handle);
            assert!(font.has_font);
            assert_eq!(font.size, 13);
            let family = slice::from_raw_parts(font.family_ptr, font.family_len);
            assert_eq!(family, b"Menlo");

            assert_eq!(minga_core_window_count(handle), 1);
            let mut meta = MingaWindowMeta::default();
            assert!(minga_core_window_meta(handle, 0, &mut meta));
            assert_eq!(meta.window_id, 1);
            assert!(meta.active);
            assert_eq!(meta.cursor_col, 3);
            assert_eq!(meta.row_count, 1);

            let mut meta_by_id = MingaWindowMeta::default();
            assert!(minga_core_window_meta_by_id(handle, 1, &mut meta_by_id));
            assert_eq!(meta_by_id.window_id, 1);
            assert_eq!(minga_core_window_row_count(handle, 1), 1);

            let mut row = MingaWindowRowView::default();
            assert!(minga_core_window_row(handle, 1, 0, &mut row));
            assert_eq!(row.row_id, 42);
            assert_eq!(row.span_count, 1);
            let row_bytes = slice::from_raw_parts(row.text_ptr, row.text_len);
            assert_eq!(row_bytes, "zero-copy utf8 ✓".as_bytes());

            let mut span = MingaRowSpan::default();
            assert!(minga_core_window_row_span(handle, 1, 0, 0, &mut span));
            assert_eq!(span.start_col, 0);
            assert_eq!(span.end_col, 9);
            assert_eq!(span.fg, 0x112233);
            assert_eq!(span.attrs, 0x05);

            let mut out_buf = MingaByteBuffer::default();
            assert!(minga_core_take_outbound(handle, &mut out_buf));
            assert_eq!(out_buf.len, 13);
            let out_slice = slice::from_raw_parts(out_buf.ptr, out_buf.len);
            assert_eq!(
                &out_slice[4..],
                &[opcodes::FRAME_APPLIED, 0, 0, 0, 1, 0, 0, 0, 1]
            );
            minga_core_free_bytes(out_buf);
            assert!(!minga_core_take_outbound(handle, &mut out_buf));

            minga_core_free(handle);
            minga_core_free(ptr::null_mut());
        }
    }

    #[test]
    fn ffi_outbound_encoders_produce_expected_packet4_frames() {
        let mut buf = MingaByteBuffer::default();
        // SAFETY: All pointers and `buf` passed to FFI encoders/free are valid in this test.
        unsafe {
            assert!(minga_core_encode_ready(80, 24, ptr::null(), 0, &mut buf));
            let ready_bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(ready_bytes.len(), 4 + 29);
            assert_eq!(ready_bytes[4], opcodes::READY);
            minga_core_free_bytes(buf);

            assert!(minga_core_encode_key(b'a' as u32, 0, 1, 0, &mut buf));
            let key_bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(
                key_bytes,
                &[
                    0,
                    0,
                    0,
                    10,
                    opcodes::KEY_PRESS,
                    0,
                    0,
                    0,
                    b'a',
                    0,
                    0,
                    0,
                    0,
                    1
                ]
            );
            minga_core_free_bytes(buf);

            // Invalid Unicode scalar must fail cleanly without allocating.
            assert!(!minga_core_encode_key(0x11_0000, 0, 1, 0, &mut buf));

            assert!(minga_core_encode_resize(120, 40, &mut buf));
            let resize_bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(resize_bytes, &[0, 0, 0, 5, opcodes::RESIZE, 0, 120, 0, 40]);
            minga_core_free_bytes(buf);

            assert!(minga_core_encode_mouse(4, 8, 0, 0, 0, 1, &mut buf));
            let mouse_bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(mouse_bytes[4], opcodes::MOUSE_EVENT);
            assert_eq!(mouse_bytes.len(), 4 + 9);
            minga_core_free_bytes(buf);

            let paste = b"hello paste";
            assert!(minga_core_encode_paste(
                paste.as_ptr(),
                paste.len(),
                &mut buf
            ));
            let paste_bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(paste_bytes[4], opcodes::PASTE_EVENT);
            assert_eq!(&paste_bytes[7..], paste);
            minga_core_free_bytes(buf);

            let too_large = vec![b'x'; 65_536];
            assert!(!minga_core_encode_paste(
                too_large.as_ptr(),
                too_large.len(),
                &mut buf
            ));

            let cmd_name = b"save";
            let empty = MingaBytes {
                ptr: ptr::null(),
                len: 0,
            };
            let action = MingaOutboundMessage {
                opcode: opcodes::GUI_ACTION,
                action: opcodes::GUI_ACTION_EXECUTE_COMMAND,
                kind: 0,
                u8_0: 0,
                u8_1: 0,
                u8_2: 0,
                u8_3: 0,
                flag_0: false,
                flag_1: false,
                flag_2: false,
                u16_0: 0,
                u16_1: 0,
                u16_2: 0,
                u16_3: 0,
                i32_0: 0,
                i32_1: 0,
                u32_0: 0,
                u32_1: 0,
                u32_2: 0,
                u32_3: 0,
                u32_4: 0,
                u32_5: 0,
                u64_0: 0,
                u64_1: 0,
                u64_2: 0,
                u64_3: 0,
                bytes_0: MingaBytes {
                    ptr: cmd_name.as_ptr(),
                    len: cmd_name.len(),
                },
                bytes_1: empty,
                bytes_2: empty,
                list_ptr: ptr::null(),
                list_len: 0,
            };
            let unknown = MingaOutboundMessage {
                opcode: 0xEE,
                ..action
            };
            assert!(!minga_core_encode_outbound(&unknown, &mut buf));
            assert!(minga_core_encode_outbound(&action, &mut buf));
            let action_bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(
                action_bytes,
                &[
                    0,
                    0,
                    0,
                    8,
                    opcodes::GUI_ACTION,
                    opcodes::GUI_ACTION_EXECUTE_COMMAND,
                    0,
                    4,
                    b's',
                    b'a',
                    b'v',
                    b'e'
                ]
            );
            minga_core_free_bytes(buf);

            // Exercise Chrome, Gutter/Authorship, Effects, and QuitHandshake via C ABI.
            let handle = minga_core_new();
            assert!(!handle.is_null());

            let mut directives = MingaQuitDirectives::default();
            assert!(minga_core_quit_event(handle, 0, false, &mut directives));
            assert!(directives.has_request && directives.request_id == 1 && directives.pending);
            assert!(minga_core_quit_event(handle, 2, true, &mut directives));
            assert!(minga_core_quit_event(handle, 0, false, &mut directives));
            assert!(!directives.has_request && directives.pending);
            assert!(!minga_core_quit_event(handle, 99, false, &mut directives));
            let name = b"notes.md";
            assert!(minga_core_quit_receive(
                handle,
                1,
                3,
                1,
                name.as_ptr(),
                name.len(),
                ptr::null(),
                0,
                &mut directives
            ));
            assert_eq!(directives.reply_to_host, 2);
            let failure = slice::from_raw_parts(directives.failure.ptr, directives.failure.len);
            assert_eq!(failure, b"Quit was cancelled. notes.md: could not be saved");
            minga_core_free_quit_directives(directives);
            let mut ignored = MingaQuitDirectives::default();
            assert!(!minga_core_quit_receive(
                handle,
                1,
                1,
                0,
                ptr::null(),
                0,
                ptr::null(),
                0,
                &mut ignored
            ));

            let mut frame = build_valid_keyframe().split_off(4);
            // Strip trailing COMMIT_FRAME (9 bytes) so we can append gutter + focus + title before commit.
            let commit_tail = frame.split_off(frame.len() - 9);
            // gui_focus_owner(responder=0, surface=0, window_id=1, generation=5)
            frame.push(opcodes::GUI_FOCUS_OWNER);
            write_u16(&mut frame, 10);
            frame.push(0);
            frame.push(0);
            write_u32(&mut frame, 1);
            write_u32(&mut frame, 5);
            // gui_line_spacing(130)
            frame.push(opcodes::GUI_LINE_SPACING);
            write_u16(&mut frame, 2);
            write_u16(&mut frame, 130);
            // gui_gutter(window 1 active, config cursor_line=0, dense entries=0, authorship snapshot region pending 0..=0)
            frame.push(opcodes::GUI_GUTTER);
            frame.push(5); // 5 sections: window(1), config(2), entries(3), authorship(6), added(7)
            frame.push(1);
            write_u16(&mut frame, 11);
            write_u16(&mut frame, 1);
            write_u16(&mut frame, 0);
            write_u16(&mut frame, 0);
            write_u16(&mut frame, 24);
            frame.push(1);
            write_u16(&mut frame, 80);
            frame.push(2);
            write_u16(&mut frame, 7);
            write_u32(&mut frame, 0);
            frame.push(0);
            frame.push(4);
            frame.push(2);
            frame.push(3);
            write_u16(&mut frame, 2);
            write_u16(&mut frame, 0);
            frame.push(6);
            write_u16(&mut frame, 17);
            frame.push(0);
            write_u64(&mut frame, 0);
            write_u64(&mut frame, 1);
            frame.push(7);
            write_u16(&mut frame, 23);
            write_u16(&mut frame, 1);
            frame.push(0); // Pending
            write_u64(&mut frame, 77); // unit
            write_u32(&mut frame, 0); // first_line
            write_u32(&mut frame, 0); // first_col
            write_u32(&mut frame, 0); // last_line
            // set_title("minga.ex")
            frame.push(opcodes::SET_TITLE);
            write_u16(&mut frame, 8);
            frame.extend_from_slice(b"minga.ex");
            frame.extend_from_slice(&commit_tail);

            let pkt = packet4(&frame);
            let mut feed = MingaFeedStatus::default();
            assert!(minga_core_feed_bytes(
                handle,
                pkt.as_ptr(),
                pkt.len(),
                &mut feed
            ));
            assert_eq!(feed.frames_committed, 1);

            let chrome = minga_core_chrome_summary(handle);
            assert!(chrome.has_focus_owner);
            assert_eq!(chrome.focus_surface, 0);
            assert_eq!(chrome.focus_window_id, 1);
            assert_eq!(chrome.commit_owner_kind, 1);
            assert!(chrome.has_commit_owner_window_id);
            assert_eq!(chrome.commit_owner_window_id, 1);
            assert_eq!(chrome.line_spacing_x100, 130);

            let mut wchrome = MingaWindowChromeMeta::default();
            assert!(minga_core_window_chrome(handle, 1, &mut wchrome));
            assert!(wchrome.has_gutter);
            assert!(wchrome.gutter_active);
            assert_eq!(wchrome.line_number_width, 4);
            assert_eq!(wchrome.sign_col_width, 2);
            assert!(wchrome.has_authorship);

            let snapshot = minga_core_chrome_snapshot(handle);
            assert!(!snapshot.is_null());
            let authorship = minga_chrome_snapshot_authorship(snapshot, 1);
            assert!(!authorship.is_null());
            assert_eq!(minga_authorship_revision(authorship), 1);
            assert!(!minga_authorship_is_empty(authorship));
            let mut strand = MingaAuthorshipStrand::default();
            assert!(minga_authorship_mark(
                authorship,
                0,
                false,
                false,
                &mut strand
            ));
            assert_eq!(strand.role, 0);
            assert_eq!(strand.unit, 77);
            assert!(strand.is_head);
            let mut focus = MingaFocusOwner::default();
            assert!(minga_chrome_snapshot_focus_owner(snapshot, &mut focus));
            assert_eq!((focus.surface, focus.window_id), (0, 1));

            let mut saw_title = false;
            let mut eff = MingaCoreEffect::default();
            while minga_core_take_effect(handle, &mut eff) {
                if eff.kind == 0 {
                    let bytes = slice::from_raw_parts(eff.text_buf.ptr, eff.text_buf.len);
                    assert_eq!(bytes, b"minga.ex");
                    saw_title = true;
                }
                minga_core_free_effect(eff);
            }
            assert!(saw_title);

            // The snapshot outlives the session that published it, and its borrows stay valid.
            minga_core_free(handle);
            assert!(minga_authorship_mark(
                authorship,
                0,
                false,
                false,
                &mut strand
            ));
            minga_chrome_snapshot_free(snapshot);
        }
    }

    #[test]
    fn encode_ready_with_epoch_ffi_matches_epoch_fixture_tail() {
        let mut buf = MingaByteBuffer::default();
        // SAFETY: `buf` is valid for writes and freed before leaving this scope.
        unsafe {
            assert!(minga_core_encode_ready_with_epoch(
                80,
                24,
                ptr::null(),
                105,
                2,
                77,
                &mut buf
            ));
            let bytes = slice::from_raw_parts(buf.ptr, buf.len);
            assert_eq!(bytes[4], opcodes::READY);
            assert_eq!(&bytes[bytes.len() - 7..], &[0, 105, 2, 0, 0, 0, 77]);
            minga_core_free_bytes(buf);
        }
    }

    #[test]
    fn ffi_overlay_accessors_borrow_from_the_snapshot() {
        use minga_wire::Command;
        use minga_wire::encode_command;
        use minga_wire::generated::messages::{
            ActMenuRow, GuiActMenu, GuiPicker, GuiPickerHeader, PickerItem,
        };

        let keyframe = build_valid_keyframe();
        let body = &keyframe[4..keyframe.len() - 9];
        let mut frame = body.to_vec();
        let commands = [
            Command::GuiActMenu(GuiActMenu {
                visible: 1,
                offer_id: 3,
                anchor_row: 0xFFFF,
                anchor_column: 0xFFFF,
                rows: vec![ActMenuRow {
                    id: 2,
                    label: b"Keep".to_vec(),
                    destructive: 1,
                    ..ActMenuRow::default()
                }],
                ..GuiActMenu::default()
            }),
            Command::GuiPicker(GuiPicker {
                header: Some(GuiPickerHeader {
                    visible: 1,
                    activation_generation: 4,
                    ..GuiPickerHeader::default()
                }),
                items: Some(vec![
                    PickerItem {
                        activation_id: 10,
                        label: b"a".to_vec(),
                        ..PickerItem::default()
                    },
                    PickerItem {
                        activation_id: 11,
                        label: b"b".to_vec(),
                        match_positions: vec![0],
                        ..PickerItem::default()
                    },
                ]),
                ..GuiPicker::default()
            }),
        ];
        for command in &commands {
            encode_command(command, &mut frame).unwrap();
        }
        // gui_minibuffer, which minga-wire decodes but does not encode: one candidate with two match positions and its id.
        frame.extend_from_slice(&[opcodes::GUI_MINIBUFFER, 1, 0, 0xFF, 0xFF]);
        frame.push(1);
        frame.push(b':');
        write_string16(&mut frame, b"").unwrap();
        write_string16(&mut frame, b"").unwrap();
        write_u16(&mut frame, 0);
        write_u16(&mut frame, 1);
        write_u16(&mut frame, 1);
        frame.push(9);
        write_string16(&mut frame, b"write").unwrap();
        write_string16(&mut frame, b"").unwrap();
        write_string16(&mut frame, b"").unwrap();
        frame.push(2);
        write_u16(&mut frame, 0);
        write_u16(&mut frame, 2);
        write_u32(&mut frame, 5);
        write_string16(&mut frame, b"w").unwrap();
        // gui_picker_selection: generation 4 selects item 11.
        frame.push(opcodes::GUI_PICKER_SELECTION);
        write_u16(&mut frame, 12);
        write_u32(&mut frame, 4);
        write_u32(&mut frame, 11);
        write_u32(&mut frame, 0);
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);
        let packet = packet4(&frame);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let mut status = MingaFeedStatus::default();
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!(status.frames_committed, 1);
            let snapshot = minga_core_chrome_snapshot(handle);
            let previous = ptr::null();
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            assert!(!minga_chrome_snapshot_which_key(
                snapshot,
                &mut MingaWhichKey::default()
            ));
            assert!(minga_chrome_snapshot_same_which_key(snapshot, previous));

            let mut minibuffer = MingaMinibuffer::default();
            assert!(minga_chrome_snapshot_minibuffer(snapshot, &mut minibuffer));
            assert_eq!(
                (
                    text(minibuffer.prompt),
                    minibuffer.candidate_count,
                    minibuffer.generation
                ),
                (b":".to_vec(), 1, 5)
            );
            let mut candidate = MingaMinibufferCandidate::default();
            assert!(minga_chrome_snapshot_minibuffer_candidate(
                snapshot,
                0,
                &mut candidate
            ));
            assert_eq!(text(candidate.id), b"w");
            assert_eq!(
                slice::from_raw_parts(candidate.match_positions, candidate.match_position_count),
                &[0, 2]
            );
            assert!(!minga_chrome_snapshot_minibuffer_candidate(
                snapshot,
                1,
                &mut candidate
            ));
            assert!(!minga_chrome_snapshot_same_minibuffer(snapshot, previous));

            let mut menu = MingaActMenu::default();
            assert!(minga_chrome_snapshot_act_menu(snapshot, &mut menu));
            assert_eq!((menu.offer_id, menu.lead_count, menu.row_count), (3, 0, 1));
            let mut row = MingaActMenuRow::default();
            assert!(minga_chrome_snapshot_act_menu_row(
                snapshot, false, 0, &mut row
            ));
            assert_eq!(
                (row.id, text(row.label), row.destructive),
                (2, b"Keep".to_vec(), true)
            );
            assert!(!minga_chrome_snapshot_act_menu_row(
                snapshot, true, 0, &mut row
            ));

            let mut picker = MingaPicker::default();
            assert!(minga_chrome_snapshot_picker(snapshot, &mut picker));
            assert_eq!(
                (
                    picker.item_count,
                    picker.selected_index,
                    picker.selected_item_id
                ),
                (2, 1, 11)
            );
            let mut item = MingaPickerItem::default();
            assert!(minga_chrome_snapshot_picker_item(snapshot, 1, &mut item));
            assert_eq!((item.activation_id, text(item.label)), (11, b"b".to_vec()));
            let (mut generation, mut selected) = (0, 0);
            assert!(minga_chrome_snapshot_picker_selection(
                snapshot,
                &mut generation,
                &mut selected
            ));
            assert_eq!((generation, selected), (4, 11));
            assert!(!minga_chrome_snapshot_picker_empty(
                snapshot,
                &mut MingaEmptyList::default()
            ));
            let mut lines = 0;
            assert!(!minga_chrome_snapshot_picker_preview(snapshot, &mut lines));
            assert!(minga_chrome_snapshot_same_picker_preview(
                snapshot, previous
            ));
            assert!(!minga_chrome_snapshot_same_picker(snapshot, previous));
            assert!(minga_chrome_snapshot_same_picker(snapshot, snapshot));

            minga_chrome_snapshot_free(snapshot);
        }
    }

    #[test]
    fn ffi_status_bar_accessors_borrow_from_the_snapshot() {
        use minga_wire::codec::write_string8;

        fn section(out: &mut Vec<u8>, id: u8, body: &[u8]) {
            out.push(id);
            write_u16(out, body.len() as u16);
            out.extend_from_slice(body);
        }
        fn segment(out: &mut Vec<u8>, name: &[u8], text: &[u8], icon: &[u8]) {
            write_string8(out, name).unwrap();
            out.extend_from_slice(&[0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 1]);
            write_string16(out, text).unwrap();
            write_string16(out, b"goto_line").unwrap();
            out.extend_from_slice(&[2, 1, 3]);
            write_string16(out, b"c").unwrap();
            write_string8(out, b"SPC").unwrap();
            write_string16(out, b"label").unwrap();
            write_string8(out, icon).unwrap();
            write_string16(out, b"detail").unwrap();
        }

        let keyframe = build_valid_keyframe();
        let body = &keyframe[4..keyframe.len() - 9];
        let mut frame = body.to_vec();
        // gui_status_bar for an agent chat window: identity, an agent section, a format 4 modeline with one segment a side, one next step and a needs-you count.
        frame.extend_from_slice(&[opcodes::GUI_STATUS_BAR, 5]);
        section(&mut frame, 0x01, &[1, 2, 0x04]);
        let mut agent = Vec::new();
        write_string8(&mut agent, b"model").unwrap();
        write_u32(&mut agent, 7);
        agent.extend_from_slice(&[6, 1]);
        write_u16(&mut agent, 2);
        write_string16(&mut agent, b"tests").unwrap();
        write_string8(&mut agent, b"grep").unwrap();
        section(&mut frame, 0x09, &agent);
        let mut modeline = vec![4];
        write_u16(&mut modeline, 1);
        write_u16(&mut modeline, 1);
        segment(&mut modeline, b"mode", b"NORMAL", b"");
        segment(&mut modeline, b"position", b"1:1", b"file");
        section(&mut frame, 0x0B, &modeline);
        let mut actions = vec![1];
        write_string8(&mut actions, b"ask").unwrap();
        write_string16(&mut actions, b"SPC a ?").unwrap();
        write_string16(&mut actions, b"ask Minga").unwrap();
        section(&mut frame, 0x13, &actions);
        section(&mut frame, 0x14, &[0, 3]);
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);
        let packet = packet4(&frame);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_status_bar(
                empty,
                &mut MingaStatusBar::default()
            ));
            let mut status = MingaFeedStatus::default();
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!(status.frames_committed, 1);
            let snapshot = minga_core_chrome_snapshot(handle);
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            let mut bar = MingaStatusBar::default();
            assert!(minga_chrome_snapshot_status_bar(snapshot, &mut bar));
            assert_eq!((bar.content_kind, bar.mode, bar.flags), (1, 2, 0x04));
            assert!(bar.has_agent && bar.agent_session);
            assert_eq!(
                (
                    text(bar.model_name),
                    bar.message_count,
                    bar.session_status,
                    bar.agent_status,
                    bar.background_count,
                    text(bar.background_label),
                    text(bar.active_tool_name)
                ),
                (
                    b"model".to_vec(),
                    7,
                    6,
                    1,
                    2,
                    b"tests".to_vec(),
                    b"grep".to_vec()
                )
            );
            assert!(bar.has_modeline);
            assert_eq!(
                (
                    bar.modeline_format,
                    bar.left_segment_count,
                    bar.right_segment_count
                ),
                (4, 1, 1)
            );
            assert_eq!(bar.message_action_count, 1);
            assert!(bar.has_needs_you && bar.needs_you_count == 3);
            assert!(!bar.has_indent && !bar.has_review && !bar.has_review_conflict);
            assert_eq!(bar.message.len, 0);

            let mut segment = MingaModelineSegment::default();
            assert!(minga_chrome_snapshot_status_bar_segment(
                snapshot,
                true,
                0,
                &mut segment
            ));
            assert_eq!(
                (
                    text(segment.name),
                    segment.fg,
                    segment.bg,
                    segment.attrs,
                    text(segment.text),
                    text(segment.target)
                ),
                (
                    b"position".to_vec(),
                    0x112233,
                    0x445566,
                    1,
                    b"1:1".to_vec(),
                    b"goto_line".to_vec()
                )
            );
            assert_eq!(
                (
                    segment.drop,
                    segment.flags,
                    segment.state,
                    text(segment.compact),
                    text(segment.key),
                    text(segment.label),
                    text(segment.icon),
                    text(segment.detail)
                ),
                (
                    2,
                    1,
                    3,
                    b"c".to_vec(),
                    b"SPC".to_vec(),
                    b"label".to_vec(),
                    b"file".to_vec(),
                    b"detail".to_vec()
                )
            );
            assert!(minga_chrome_snapshot_status_bar_segment(
                snapshot,
                false,
                0,
                &mut segment
            ));
            assert_eq!(text(segment.name), b"mode");
            assert!(!minga_chrome_snapshot_status_bar_segment(
                snapshot,
                false,
                1,
                &mut segment
            ));

            let mut action = MingaEmptyListAction::default();
            assert!(minga_chrome_snapshot_status_bar_message_action(
                snapshot,
                0,
                &mut action
            ));
            assert_eq!(
                (text(action.id), text(action.key), text(action.label)),
                (b"ask".to_vec(), b"SPC a ?".to_vec(), b"ask Minga".to_vec())
            );
            assert!(!minga_chrome_snapshot_status_bar_message_action(
                snapshot,
                1,
                &mut action
            ));

            assert!(!minga_chrome_snapshot_same_status_bar(snapshot, empty));
            assert!(!minga_chrome_snapshot_same_status_bar(
                snapshot,
                ptr::null()
            ));
            assert!(minga_chrome_snapshot_same_status_bar(snapshot, snapshot));
            assert!(minga_chrome_snapshot_same_status_bar(empty, ptr::null()));

            minga_chrome_snapshot_free(snapshot);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn ffi_popup_accessors_borrow_from_the_snapshot() {
        use minga_wire::generated::enums::CompletionKind;
        use minga_wire::generated::messages::{
            CompletionItem, CompletionMatchRange, GuiCompletion,
        };
        use minga_wire::{Command, encode_command};

        fn encode(commands: &[Command]) -> Vec<u8> {
            let mut out = Vec::new();
            for command in commands {
                encode_command(command, &mut out).unwrap();
            }
            out
        }

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        // gui_hover_action, offer 77 with Actions and Focus: an action before its popup still lands on it.
        let mut action = vec![1];
        write_u64(&mut action, 77);
        action.push(0x03);
        for text in [&b"Open"[..], b"gd", b"SPC a"] {
            write_string16(&mut action, text).unwrap();
        }
        frame.push(opcodes::GUI_HOVER_ACTION);
        write_u16(&mut frame, action.len() as u16);
        frame.extend(action);
        frame.extend(encode(&[Command::GuiCompletion(GuiCompletion {
            visible: 1,
            cursor_row: 3,
            cursor_col: 9,
            selected_offset: 1,
            items: vec![
                CompletionItem {
                    kind: CompletionKind::Function,
                    label: b"map".to_vec(),
                    detail: b"map/2".to_vec(),
                    id: b"a".to_vec(),
                    source: b"lsp".to_vec(),
                    match_ranges: vec![CompletionMatchRange {
                        start: 0,
                        length: 2,
                    }],
                },
                CompletionItem {
                    id: b"b".to_vec(),
                    ..CompletionItem::default()
                },
            ],
            selected_item_id: b"a".to_vec(),
            total_count: 40,
            matched_count: 2,
            incomplete: 1,
            generation: 6,
        })]));
        // gui_hover_popup: one code line with a bold, underlined syntax run and a selected link.
        frame.extend_from_slice(&[opcodes::GUI_HOVER_POPUP, 1]);
        for value in [2, 4] {
            write_u16(&mut frame, value);
        }
        frame.push(1);
        write_u16(&mut frame, 1);
        write_u16(&mut frame, 1);
        frame.push(1);
        write_u16(&mut frame, 2);
        frame.extend_from_slice(&[13, 0x11, 0x22, 0x33, 0b101]);
        write_string16(&mut frame, b"def").unwrap();
        frame.push(15);
        write_u16(&mut frame, 4);
        write_string16(&mut frame, b"\xCEx").unwrap();
        // gui_signature_help: one signature with two parameters.
        frame.extend_from_slice(&[opcodes::GUI_SIGNATURE_HELP, 1]);
        write_u16(&mut frame, 5);
        write_u16(&mut frame, 6);
        frame.extend_from_slice(&[0, 1, 1]);
        write_string16(&mut frame, b"f(a, b)").unwrap();
        write_string16(&mut frame, b"docs").unwrap();
        frame.push(2);
        for text in [&b""[..], b"", b"b", b"the b"] {
            write_string16(&mut frame, text).unwrap();
        }
        // gui_float_popup: 40x10 with two lines.
        frame.extend_from_slice(&[opcodes::GUI_FLOAT_POPUP, 1]);
        write_u16(&mut frame, 40);
        write_u16(&mut frame, 10);
        write_string16(&mut frame, b"*Help*").unwrap();
        write_u16(&mut frame, 2);
        write_string16(&mut frame, b"one").unwrap();
        write_string16(&mut frame, b"two").unwrap();
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        // A delta that selects item b with documentation.
        let mut delta = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 1);
        write_u32(&mut delta, 1);
        // gui_completion_selection: generation 6, item b, one header line of bold "hi".
        let mut selection = Vec::new();
        write_u32(&mut selection, 6);
        selection.extend_from_slice(&[1, b'b']);
        write_string16(&mut selection, &[0, 1, 3, 0, 1, 1, 0, 2, b'h', b'i']).unwrap();
        delta.push(opcodes::GUI_COMPLETION_SELECTION);
        write_u16(&mut delta, selection.len() as u16);
        delta.extend(selection);
        delta.push(opcodes::COMMIT_FRAME);
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 0);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_completion(
                empty,
                &mut MingaCompletion::default()
            ));
            assert!(!minga_chrome_snapshot_hover(
                empty,
                &mut MingaHoverPopup::default()
            ));
            let mut status = MingaFeedStatus::default();
            let mut snapshots = Vec::new();
            for bytes in [&frame, &delta] {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
                snapshots.push(minga_core_chrome_snapshot(handle));
            }
            let (first, selected) = (snapshots[0], snapshots[1]);
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            let mut completion = MingaCompletion::default();
            assert!(minga_chrome_snapshot_completion(selected, &mut completion));
            assert_eq!(
                (
                    completion.anchor_row,
                    completion.anchor_col,
                    completion.selected_offset,
                    text(completion.selected_item_id),
                    completion.total_count,
                    completion.matched_count,
                    completion.incomplete,
                    completion.generation,
                    completion.item_count,
                    completion.documentation_line_count
                ),
                (3, 9, 1, b"b".to_vec(), 40, 2, 1, 6, 2, 1)
            );
            let mut item = MingaCompletionItem::default();
            assert!(minga_chrome_snapshot_completion_item(
                selected, 0, &mut item
            ));
            assert_eq!(
                (
                    item.kind,
                    text(item.label),
                    text(item.detail),
                    text(item.id),
                    text(item.source),
                    item.match_range_count
                ),
                (
                    1,
                    b"map".to_vec(),
                    b"map/2".to_vec(),
                    b"a".to_vec(),
                    b"lsp".to_vec(),
                    1
                )
            );
            assert!(!minga_chrome_snapshot_completion_item(
                selected, 2, &mut item
            ));
            let mut range = MingaCompletionMatchRange::default();
            assert!(minga_chrome_snapshot_completion_item_match_range(
                selected, 0, 0, &mut range
            ));
            assert_eq!((range.start, range.length), (0, 2));
            let mut selection = MingaCompletionSelection::default();
            assert!(minga_chrome_snapshot_completion_selection(
                selected,
                &mut selection
            ));
            assert_eq!(
                (
                    selection.generation,
                    text(selection.selected_item_id),
                    selection.documentation_line_count
                ),
                (6, b"b".to_vec(), 1)
            );
            let mut line = MingaRichLine::default();
            let mut segment = MingaRichSegment::default();
            for source in [
                MINGA_RICH_LINES_COMPLETION,
                MINGA_RICH_LINES_COMPLETION_SELECTION,
            ] {
                assert!(minga_chrome_snapshot_rich_line(
                    selected, source, 0, &mut line
                ));
                assert_eq!((line.line_type, line.segment_count), (3, 1));
                assert!(minga_chrome_snapshot_rich_segment(
                    selected,
                    source,
                    0,
                    0,
                    &mut segment
                ));
                assert_eq!((segment.style, text(segment.text)), (1, b"hi".to_vec()));
            }
            assert!(!minga_chrome_snapshot_rich_line(selected, 9, 0, &mut line));

            let mut hover = MingaHoverPopup::default();
            assert!(minga_chrome_snapshot_hover(selected, &mut hover));
            assert_eq!(
                (
                    hover.anchor_row,
                    hover.anchor_col,
                    hover.focused,
                    hover.scroll_offset,
                    hover.line_count,
                    hover.has_offer,
                    hover.offer_id,
                    hover.offer_flags
                ),
                (2, 4, 1, 1, 1, true, 77, 3)
            );
            assert_eq!(
                (
                    text(hover.open_label),
                    text(hover.open_key),
                    text(hover.actions_key)
                ),
                (b"Open".to_vec(), b"gd".to_vec(), b"SPC a".to_vec())
            );
            assert!(minga_chrome_snapshot_rich_line(
                selected,
                MINGA_RICH_LINES_HOVER,
                0,
                &mut line
            ));
            assert_eq!((line.line_type, line.segment_count), (1, 2));
            assert!(minga_chrome_snapshot_rich_segment(
                selected,
                MINGA_RICH_LINES_HOVER,
                0,
                0,
                &mut segment
            ));
            assert_eq!(
                (
                    segment.style,
                    segment.rgb,
                    segment.flags,
                    text(segment.text)
                ),
                (13, 0x112233, 0b101, b"def".to_vec())
            );
            assert!(minga_chrome_snapshot_rich_segment(
                selected,
                MINGA_RICH_LINES_HOVER,
                0,
                1,
                &mut segment
            ));
            assert_eq!(
                (segment.style, segment.link_id, text(segment.text)),
                (15, 4, b"\xCEx".to_vec())
            );

            let mut help = MingaSignatureHelp::default();
            assert!(minga_chrome_snapshot_signature_help(selected, &mut help));
            assert_eq!(
                (
                    help.anchor_row,
                    help.anchor_col,
                    help.active_signature,
                    help.active_parameter,
                    help.signature_count
                ),
                (5, 6, 0, 1, 1)
            );
            let mut signature = MingaSignature::default();
            assert!(minga_chrome_snapshot_signature(selected, 0, &mut signature));
            assert_eq!(
                (
                    text(signature.label),
                    text(signature.documentation),
                    signature.parameter_count
                ),
                (b"f(a, b)".to_vec(), b"docs".to_vec(), 2)
            );
            assert!(minga_chrome_snapshot_signature_parameter(
                selected,
                0,
                1,
                &mut signature
            ));
            assert_eq!(
                (text(signature.label), text(signature.documentation)),
                (b"b".to_vec(), b"the b".to_vec())
            );

            let mut popup = MingaFloatPopup::default();
            assert!(minga_chrome_snapshot_float_popup(selected, &mut popup));
            assert_eq!(
                (
                    popup.width,
                    popup.height,
                    text(popup.title),
                    popup.line_count
                ),
                (40, 10, b"*Help*".to_vec(), 2)
            );
            let mut popup_line = MingaBytes::default();
            assert!(minga_chrome_snapshot_float_popup_line(
                selected,
                1,
                &mut popup_line
            ));
            assert_eq!(text(popup_line), b"two".to_vec());

            for same in [
                minga_chrome_snapshot_same_completion,
                minga_chrome_snapshot_same_completion_selection,
                minga_chrome_snapshot_same_hover,
                minga_chrome_snapshot_same_signature_help,
                minga_chrome_snapshot_same_float_popup,
            ] {
                assert!(same(selected, selected) && !same(selected, empty));
            }
            assert!(minga_chrome_snapshot_same_completion(empty, ptr::null()));
            // The merged selection keeps the completion command; the popups the delta did not send are the very same.
            assert!(minga_chrome_snapshot_same_completion(selected, first));
            assert!(!minga_chrome_snapshot_same_completion_selection(
                selected, first
            ));
            assert!(minga_chrome_snapshot_same_hover(selected, first));
            let mut before = MingaCompletion::default();
            assert!(minga_chrome_snapshot_completion(first, &mut before));
            assert_eq!(
                (
                    text(before.selected_item_id),
                    before.documentation_line_count
                ),
                (b"a".to_vec(), 0)
            );

            minga_chrome_snapshot_free(first);
            minga_chrome_snapshot_free(selected);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn ffi_drawer_accessors_borrow_from_the_snapshot() {
        use minga_wire::generated::enums::{
            StructuredListGlyph, StructuredListPlacement, StructuredListSurface, StructuredListTone,
        };
        use minga_wire::generated::messages::{
            EmptyList, EmptyListAction, GuiOutputDrawer, GuiStructuredList, OutputDrawerRow,
            StructuredListHint, StructuredListRow,
        };
        use minga_wire::{Command, encode_command};

        fn encoded(commands: &[Command]) -> Vec<u8> {
            let mut out = Vec::new();
            for command in commands {
                encode_command(command, &mut out).unwrap();
            }
            out
        }
        fn output(replace: bool, first_retained_id: u32, ids: &[u32]) -> Command {
            Command::GuiOutputDrawer(GuiOutputDrawer {
                offer: 41,
                stream_instance: 7,
                focused: 1,
                title: b"Messages".to_vec(),
                level_mask: 14,
                subsystem_mask: 255,
                query: b"q".to_vec(),
                selected_id: 3,
                follow: 0,
                height_percent: 30,
                replace_rows: u8::from(replace),
                first_retained_id,
                rows: ids
                    .iter()
                    .map(|&id| OutputDrawerRow {
                        id,
                        level: 3,
                        subsystem: 5,
                        ts_secs: 3661,
                        has_source: 1,
                        text: format!("m{id}").into_bytes(),
                    })
                    .collect(),
                anchor_id: 3,
                resume_generation: 2,
                scroll_sequence: 4,
                level_label: b"Errors".to_vec(),
                subsystem_label: b"LSP".to_vec(),
                filters_changed: 1,
            })
        }
        let hint = StructuredListHint {
            key: b"q".to_vec(),
            label: b"close".to_vec(),
            action_id: b"close".to_vec(),
            accessibility_label: b"Close Diagnostics".to_vec(),
        };

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        frame.extend(encoded(&[
            Command::GuiStructuredList(GuiStructuredList {
                surface_id: StructuredListSurface::Diagnostics,
                placement: StructuredListPlacement::Drawer,
                offer: 5,
                focused: 1,
                flags: 0x01,
                selected_id: 2,
                current_id: 0,
                title: b"Diagnostics".to_vec(),
                hints: vec![hint.clone()],
                empty: EmptyList {
                    title: b"Nothing here.".to_vec(),
                    actions: vec![EmptyListAction {
                        id: b"open_file".to_vec(),
                        key: b"SPC f f".to_vec(),
                        label: b"Open a file".to_vec(),
                    }],
                    ..EmptyList::default()
                },
                replace_rows: 1,
                rows: vec![StructuredListRow {
                    id: 2,
                    glyph: StructuredListGlyph::Info,
                    tone: StructuredListTone::Info,
                    flags: 0x00,
                    title: b"unused".to_vec(),
                    subtitle: Vec::new(),
                    badge: b"elixir".to_vec(),
                    meta: b"1:5".to_vec(),
                }],
            }),
            Command::GuiStructuredList(GuiStructuredList {
                surface_id: StructuredListSurface::Quickfix,
                placement: StructuredListPlacement::Drawer,
                offer: 9,
                focused: 0,
                flags: 0x06,
                selected_id: 1,
                current_id: 2,
                title: b"grep".to_vec(),
                hints: vec![hint],
                empty: EmptyList::default(),
                replace_rows: 1,
                rows: vec![StructuredListRow {
                    id: 1,
                    glyph: StructuredListGlyph::None,
                    tone: StructuredListTone::Accent,
                    flags: 0x03,
                    title: b"lib/a.ex:3".to_vec(),
                    subtitle: b"found".to_vec(),
                    badge: Vec::new(),
                    meta: Vec::new(),
                }],
            }),
            output(true, 1, &[1, 3]),
        ]));
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        // A delta that prunes row 1 and appends row 4, and moves the diagnostics selection without new rows.
        let mut delta = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 1);
        write_u32(&mut delta, 1);
        delta.extend(encoded(&[
            Command::GuiStructuredList(GuiStructuredList {
                surface_id: StructuredListSurface::Diagnostics,
                offer: 5,
                selected_id: 0,
                ..GuiStructuredList::default()
            }),
            output(false, 2, &[3, 4]),
        ]));
        delta.push(opcodes::COMMIT_FRAME);
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 0);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_structured_list(
                empty,
                0,
                &mut MingaStructuredList::default()
            ));
            assert!(!minga_chrome_snapshot_output_drawer(
                empty,
                &mut MingaOutputDrawer::default()
            ));
            let mut status = MingaFeedStatus::default();
            let mut snapshots = Vec::new();
            for bytes in [&frame, &delta] {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
                snapshots.push(minga_core_chrome_snapshot(handle));
            }
            let (first, second) = (snapshots[0], snapshots[1]);
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            let mut diagnostics = MingaStructuredList::default();
            assert!(minga_chrome_snapshot_structured_list(
                first,
                0,
                &mut diagnostics
            ));
            assert_eq!(
                (
                    diagnostics.surface_id,
                    diagnostics.offer,
                    diagnostics.focused,
                    diagnostics.flags,
                    diagnostics.selected_id,
                    text(diagnostics.title),
                    diagnostics.hint_count,
                    diagnostics.row_count
                ),
                (0, 5, 1, 0x01, 2, b"Diagnostics".to_vec(), 1, 1)
            );
            assert!(minga_chrome_snapshot_structured_list(
                second,
                0,
                &mut diagnostics
            ));
            assert_eq!(
                (
                    diagnostics.selected_id,
                    diagnostics.row_count,
                    diagnostics.hint_count
                ),
                (0, 1, 0)
            );
            let mut row = MingaStructuredListRow::default();
            assert!(minga_chrome_snapshot_structured_list_row(
                second, 0, 0, &mut row
            ));
            assert_eq!(
                (
                    row.id,
                    row.glyph,
                    row.tone,
                    text(row.title),
                    text(row.meta),
                    text(row.badge)
                ),
                (
                    2,
                    3,
                    4,
                    b"unused".to_vec(),
                    b"1:5".to_vec(),
                    b"elixir".to_vec()
                )
            );
            assert!(!minga_chrome_snapshot_structured_list_row(
                second, 0, 1, &mut row
            ));
            let mut hint = MingaStructuredListHint::default();
            assert!(minga_chrome_snapshot_structured_list_hint(
                first, 0, 0, &mut hint
            ));
            assert_eq!(
                (
                    text(hint.key),
                    text(hint.label),
                    text(hint.action_id),
                    text(hint.accessibility_label)
                ),
                (
                    b"q".to_vec(),
                    b"close".to_vec(),
                    b"close".to_vec(),
                    b"Close Diagnostics".to_vec()
                )
            );
            let mut list = MingaEmptyList::default();
            assert!(minga_chrome_snapshot_structured_list_empty(
                first, 0, &mut list
            ));
            assert_eq!(
                (text(list.title), list.action_count),
                (b"Nothing here.".to_vec(), 1)
            );
            let mut action = MingaEmptyListAction::default();
            assert!(minga_chrome_snapshot_structured_list_empty_action(
                first,
                0,
                0,
                &mut action
            ));
            assert_eq!(text(action.key), b"SPC f f".to_vec());

            let mut quickfix = MingaStructuredList::default();
            assert!(minga_chrome_snapshot_structured_list(
                second,
                1,
                &mut quickfix
            ));
            assert_eq!(
                (
                    quickfix.surface_id,
                    quickfix.offer,
                    quickfix.focused,
                    quickfix.flags,
                    quickfix.selected_id,
                    quickfix.current_id,
                    text(quickfix.title),
                    quickfix.hint_count,
                    quickfix.row_count
                ),
                (1, 9, 0, 0x06, 1, 2, b"grep".to_vec(), 1, 1)
            );
            assert!(minga_chrome_snapshot_structured_list_hint(
                second, 1, 0, &mut hint
            ));
            let mut entry = MingaStructuredListRow::default();
            assert!(minga_chrome_snapshot_structured_list_row(
                second, 1, 0, &mut entry
            ));
            assert_eq!(
                (text(entry.title), text(entry.subtitle)),
                (b"lib/a.ex:3".to_vec(), b"found".to_vec())
            );

            let mut drawer = MingaOutputDrawer::default();
            assert!(minga_chrome_snapshot_output_drawer(second, &mut drawer));
            assert_eq!(
                (
                    (
                        drawer.offer,
                        drawer.stream_instance,
                        drawer.focused,
                        text(drawer.title),
                        drawer.level_mask,
                        drawer.subsystem_mask,
                        text(drawer.query),
                        drawer.selected_id,
                        drawer.follow,
                    ),
                    (
                        drawer.height_percent,
                        drawer.first_retained_id,
                        drawer.row_count,
                        drawer.anchor_id,
                        drawer.resume_generation,
                        drawer.scroll_sequence,
                        text(drawer.level_label),
                        text(drawer.subsystem_label),
                        drawer.filters_changed
                    )
                ),
                (
                    (41, 7, 1, b"Messages".to_vec(), 14, 255, b"q".to_vec(), 3, 0),
                    (30, 2, 2, 3, 2, 4, b"Errors".to_vec(), b"LSP".to_vec(), 1)
                )
            );
            let mut message = MingaOutputDrawerRow::default();
            assert!(minga_chrome_snapshot_output_drawer_row(
                second,
                1,
                &mut message
            ));
            assert_eq!(
                (
                    message.id,
                    message.level,
                    message.subsystem,
                    message.ts_secs,
                    message.has_source,
                    text(message.text)
                ),
                (4, 3, 5, 3661, 1, b"m4".to_vec())
            );
            assert!(!minga_chrome_snapshot_output_drawer_row(
                second,
                2,
                &mut message
            ));

            for same in [
                minga_chrome_snapshot_same_output_drawer,
                minga_chrome_snapshot_same_output_drawer_rows,
            ] {
                assert!(same(second, second) && !same(second, empty));
            }
            for surface_id in [0u8, 1u8] {
                assert!(
                    minga_chrome_snapshot_same_structured_list(second, second, surface_id)
                        && !minga_chrome_snapshot_same_structured_list(second, empty, surface_id)
                );
                assert!(
                    minga_chrome_snapshot_same_structured_list_rows(second, second, surface_id)
                        && !minga_chrome_snapshot_same_structured_list_rows(
                            second, empty, surface_id
                        )
                );
            }
            assert!(minga_chrome_snapshot_same_output_drawer(empty, ptr::null()));
            // The metadata update keeps the diagnostics rows; the delta changed the output rows; quickfix was not sent.
            assert!(!minga_chrome_snapshot_same_structured_list(
                second, first, 0
            ));
            assert!(minga_chrome_snapshot_same_structured_list_rows(
                second, first, 0
            ));
            assert!(minga_chrome_snapshot_same_structured_list(second, first, 1));
            assert!(!minga_chrome_snapshot_same_output_drawer_rows(
                second, first
            ));

            minga_chrome_snapshot_free(first);
            minga_chrome_snapshot_free(second);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn outbound_surface_action_validates_popover_card_surfaces() {
        let valid = |surface_id: u8, offer: u64, action_id: &[u8], row_id: u64| {
            let mut u8s = [0u8; 4];
            u8s[0] = surface_id;
            let mut u64s = [0u64; 4];
            u64s[0] = offer;
            u64s[1] = row_id;
            let slots = crate::outbound::OutboundSlots {
                opcode: opcodes::GUI_ACTION,
                action: opcodes::GUI_ACTION_SURFACE_ACTION,
                kind: 0,
                u8s,
                flags: [false; 3],
                u16s: [0; 4],
                i32s: [0; 2],
                u32s: [0; 6],
                u64s,
                bytes: [action_id, &[], &[]],
                list: Vec::new(),
            };
            crate::outbound::build(&slots).is_some()
        };

        assert!(valid(128, 7, b"close", 0));
        assert!(!valid(128, 7, b"close", 1));
        assert!(valid(128, 7, b"link", 3));
        assert!(!valid(128, 7, b"link", 0));
        assert!(valid(131, 42, b"custom_action", 9));
        assert!(!valid(131, 0, b"custom_action", 0));
        assert!(!valid(127, 7, b"close", 0));
    }

    #[test]
    fn ffi_popover_card_accessors_borrow_from_the_snapshot() {
        use minga_wire::generated::enums::{
            PopoverBlockKind, PopoverCardSurface, PopoverExtentKind, PopoverPlacement, PopoverSize,
            PopoverTone,
        };
        use minga_wire::generated::messages::{
            GuiPopoverCard, PopoverAction, PopoverBlock, PopoverCell, PopoverSpan,
        };

        let card = GuiPopoverCard {
            surface_id: PopoverCardSurface::ExtensionPanel,
            card_id: 42,
            offer: 99,
            placement: PopoverPlacement::DockRight,
            size_hint: PopoverSize::Medium,
            extent_kind: PopoverExtentKind::Percent,
            extent_value: 30,
            anchor_row: 1,
            anchor_col: 2,
            focused: 1,
            flags: 0x05,
            scroll_offset: 3,
            title: b"Panel".to_vec(),
            subtitle: b"ext".to_vec(),
            badge: b"1/2".to_vec(),
            actions: vec![PopoverAction {
                action_id: b"refresh".to_vec(),
                label: b"Refresh".to_vec(),
                key: b"r".to_vec(),
                accessibility_label: b"Refresh panel".to_vec(),
                tone: PopoverTone::Accent,
            }],
            blocks: vec![PopoverBlock {
                kind: PopoverBlockKind::TableRow,
                tone: PopoverTone::Info,
                flags: 0x01,
                level: 0,
                value: 0,
                id: 5,
                label: b"".to_vec(),
                text: b"fallback".to_vec(),
                spans: vec![PopoverSpan {
                    tone: PopoverTone::SyntaxKeyword,
                    flags: 0x01,
                    link_id: 8,
                    text: b"def".to_vec(),
                }],
                cells: vec![PopoverCell {
                    text: b"cell0".to_vec(),
                }],
            }],
        };

        let mut payload = Vec::new();
        minga_wire::generated::encode::encode_gui_popover_card(&card, &mut payload).unwrap();
        let mut frame = Vec::new();
        frame.extend_from_slice(&crate::tests::begin_frame(1, 0, 1));
        frame.extend_from_slice(&crate::tests::full_theme_cmd());
        frame.push(opcodes::GUI_POPOVER_CARD);
        write_u32(&mut frame, payload.len() as u32);
        frame.extend_from_slice(&payload);
        frame.push(opcodes::COMMIT_FRAME);
        write_u32(&mut frame, 1);
        write_u32(&mut frame, 0);

        // SAFETY: pointers are valid and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let mut status = MingaFeedStatus::default();
            let packet = packet4(&frame);
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            let snap = minga_core_chrome_snapshot(handle);
            minga_core_free(handle);
            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            assert_eq!(minga_chrome_snapshot_popover_card_count(snap, 131), 1);
            let mut out = MingaPopoverCard::default();
            assert!(minga_chrome_snapshot_popover_card_at(
                snap, 131, 0, &mut out
            ));
            assert_eq!(
                (out.surface_id, out.card_id, out.offer, out.placement),
                (131, 42, 99, 4)
            );
            assert_eq!(text(out.title), b"Panel");
            assert_eq!((out.action_count, out.block_count), (1, 1));

            let mut act = MingaPopoverAction::default();
            assert!(minga_chrome_snapshot_popover_card_action(
                snap, 131, 42, 0, &mut act
            ));
            assert_eq!(text(act.action_id), b"refresh");

            let mut blk = MingaPopoverBlock::default();
            assert!(minga_chrome_snapshot_popover_card_block(
                snap, 131, 42, 0, &mut blk
            ));
            assert_eq!(
                (blk.kind, blk.tone, blk.span_count, blk.cell_count),
                (9, 5, 1, 1)
            );

            let mut sp = MingaPopoverSpan::default();
            assert!(minga_chrome_snapshot_popover_card_span(
                snap, 131, 42, 0, 0, &mut sp
            ));
            assert_eq!((sp.tone, sp.link_id), (16, 8));
            assert_eq!(text(sp.text), b"def");

            let mut cell = MingaBytes {
                ptr: ptr::null(),
                len: 0,
            };
            assert!(minga_chrome_snapshot_popover_card_cell(
                snap, 131, 42, 0, 0, &mut cell
            ));
            assert_eq!(text(cell), b"cell0");

            minga_chrome_snapshot_free(snap);
        }
    }

    #[test]
    fn ffi_install_output_drawer_accessors_borrow_from_the_snapshot() {
        use minga_wire::generated::enums::{InstallOutputAction, InstallStage};
        use minga_wire::generated::messages::{
            GuiInstallOutputDrawer, InstallOutputHint, InstallOutputLine,
        };
        use minga_wire::{Command, encode_command};

        fn drawer(replace: bool, first_retained_id: u32, selected_id: u32, ids: &[u32]) -> Vec<u8> {
            let mut out = Vec::new();
            encode_command(
                &Command::GuiInstallOutputDrawer(GuiInstallOutputDrawer {
                    offer: 7,
                    focused: 1,
                    name: b"minga_org".to_vec(),
                    stage: InstallStage::Failed,
                    stage_label: b"Failed".to_vec(),
                    caption: b"install output".to_vec(),
                    hints: vec![
                        InstallOutputHint {
                            action: InstallOutputAction::Retry,
                            key: b"r".to_vec(),
                            label: b"retry".to_vec(),
                        },
                        InstallOutputHint {
                            action: InstallOutputAction::Close,
                            key: b"q".to_vec(),
                            label: b"close".to_vec(),
                        },
                    ],
                    follow: 0,
                    selected_id,
                    marked_id: 2,
                    replace_lines: u8::from(replace),
                    first_retained_id,
                    lines: ids
                        .iter()
                        .map(|&id| InstallOutputLine {
                            id,
                            // Installer output that is not UTF-8 is held as sent.
                            text: [b"l".as_slice(), &[0xFF], id.to_string().as_bytes()].concat(),
                        })
                        .collect(),
                }),
                &mut out,
            )
            .unwrap();
            out
        }

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        frame.extend(drawer(true, 1, 2, &[1, 2]));
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);
        // A header update that moves the selection, then an append that prunes line 1 and adds line 3.
        let deltas: Vec<Vec<u8>> = [
            (2, drawer(false, 1, 1, &[])),
            (3, drawer(false, 2, 1, &[3])),
        ]
        .into_iter()
        .map(|(seq, command)| {
            let mut delta = vec![opcodes::BEGIN_FRAME];
            write_u32(&mut delta, seq);
            write_u32(&mut delta, seq - 1);
            write_u32(&mut delta, 1);
            delta.extend(command);
            delta.push(opcodes::COMMIT_FRAME);
            write_u32(&mut delta, seq);
            write_u32(&mut delta, 0);
            delta
        })
        .collect();

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_install_output_drawer(
                empty,
                &mut MingaInstallOutputDrawer::default()
            ));
            let mut status = MingaFeedStatus::default();
            let mut snapshots = Vec::new();
            for bytes in [&frame, &deltas[0], &deltas[1]] {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
                snapshots.push(minga_core_chrome_snapshot(handle));
            }
            let (first, selected, appended) = (snapshots[0], snapshots[1], snapshots[2]);
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            let mut header = MingaInstallOutputDrawer::default();
            assert!(minga_chrome_snapshot_install_output_drawer(
                first,
                &mut header
            ));
            assert_eq!(
                (
                    (
                        header.offer,
                        header.focused,
                        text(header.name),
                        header.stage,
                        text(header.stage_label),
                        text(header.caption),
                    ),
                    (
                        header.hint_count,
                        header.follow,
                        header.selected_id,
                        header.marked_id,
                        header.first_retained_id,
                        header.line_count
                    )
                ),
                (
                    (
                        7,
                        1,
                        b"minga_org".to_vec(),
                        5,
                        b"Failed".to_vec(),
                        b"install output".to_vec()
                    ),
                    (2, 0, 2, 2, 1, 2)
                )
            );
            let mut hint = MingaInstallOutputHint::default();
            assert!(minga_chrome_snapshot_install_output_drawer_hint(
                first, 1, &mut hint
            ));
            assert_eq!(
                (hint.action, text(hint.key), text(hint.label)),
                (0, b"q".to_vec(), b"close".to_vec())
            );
            assert!(!minga_chrome_snapshot_install_output_drawer_hint(
                first, 2, &mut hint
            ));

            assert!(minga_chrome_snapshot_install_output_drawer(
                appended,
                &mut header
            ));
            assert_eq!(
                (
                    header.selected_id,
                    header.first_retained_id,
                    header.line_count
                ),
                (1, 2, 2)
            );
            let mut line = MingaInstallOutputLine::default();
            assert!(minga_chrome_snapshot_install_output_drawer_line(
                appended, 1, &mut line
            ));
            assert_eq!((line.id, text(line.text)), (3, b"l\xFF3".to_vec()));
            assert!(!minga_chrome_snapshot_install_output_drawer_line(
                appended, 2, &mut line
            ));

            assert!(minga_chrome_snapshot_same_install_output_drawer(
                empty,
                ptr::null()
            ));
            assert!(minga_chrome_snapshot_same_install_output_drawer_lines(
                empty,
                ptr::null()
            ));
            assert!(!minga_chrome_snapshot_same_install_output_drawer(
                first, empty
            ));
            // The header update keeps the very lines; the append renews them.
            assert!(!minga_chrome_snapshot_same_install_output_drawer(
                selected, first
            ));
            assert!(minga_chrome_snapshot_same_install_output_drawer_lines(
                selected, first
            ));
            assert!(!minga_chrome_snapshot_same_install_output_drawer_lines(
                appended, selected
            ));

            minga_chrome_snapshot_free(first);
            minga_chrome_snapshot_free(selected);
            minga_chrome_snapshot_free(appended);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn ffi_shell_accessors_borrow_from_the_snapshot() {
        use minga_wire::codec::{write_string8, write_string16, write_u16, write_u32};
        use minga_wire::generated::enums::NotificationLevel;
        use minga_wire::generated::messages::{
            GuiNotifications, NotificationCard, NotificationCardAction,
        };
        use minga_wire::{Command, encode_command};

        // The wire crate encodes only some commands; the rest are built as the BEAM lays them out (`docs/GUI_PROTOCOL.md`).
        fn len16(opcode: u8, payload: &[u8]) -> Vec<u8> {
            let mut out = vec![opcode];
            write_u16(&mut out, payload.len() as u16);
            out.extend_from_slice(payload);
            out
        }
        fn s8(out: &mut Vec<u8>, text: &[u8]) {
            write_string8(out, text).unwrap();
        }
        fn s16(out: &mut Vec<u8>, text: &[u8]) {
            write_string16(out, text).unwrap();
        }

        let mut frame_commands = Vec::new();
        encode_command(
            &Command::GuiNotifications(GuiNotifications {
                version: 2,
                notifications: vec![NotificationCard {
                    id: b"n-1".to_vec(),
                    level: NotificationLevel::Warning,
                    flags: 1,
                    created_at: 7,
                    updated_at: 9,
                    auto_dismiss_ms: u32::MAX,
                    title: b"Build failed".to_vec(),
                    body: b"bad \xFF".to_vec(),
                    source: b"build".to_vec(),
                    repeat_count: 3,
                    actions: vec![NotificationCardAction {
                        id: b"retry".to_vec(),
                        label: b"Retry".to_vec(),
                        key: b"SPC r".to_vec(),
                    }],
                }],
            }),
            &mut frame_commands,
        )
        .unwrap();

        // gui_edit_timeline: visible, viewing index 1, one entry, one file, generation 5 and the entry's id.
        let mut timeline = vec![1];
        write_u16(&mut timeline, 1);
        timeline.extend_from_slice(&[1, 0, 9]);
        timeline.extend_from_slice(b"edit_file");
        write_u32(&mut timeline, 1200);
        timeline.push(1);
        s16(&mut timeline, b"lib/a.ex");
        timeline.push(1);
        write_u32(&mut timeline, 4);
        write_u32(&mut timeline, 2);
        timeline.push(1);
        write_u32(&mut timeline, 5);
        s16(&mut timeline, b"e-1");
        frame_commands.extend(len16(opcodes::GUI_EDIT_TIMELINE, &timeline));

        // gui_empty_state version 2: the header, one "next actions" section with one action.
        let mut home = vec![2];
        for text in [&b"minga"[..], b"~/src/minga", b"main", b""] {
            s16(&mut home, text);
        }
        s8(&mut home, b"find");
        home.extend_from_slice(&[1, 6]);
        s8(&mut home, b"Next");
        s16(&mut home, b"");
        home.extend_from_slice(&[1, 2]);
        s8(&mut home, b"find");
        for text in [&b"Find file"[..], b"", b""] {
            s16(&mut home, text);
        }
        for text in [&b""[..], b"", b""] {
            s8(&mut home, text);
        }
        write_u32(&mut home, 0x112233);
        s8(&mut home, b"");
        frame_commands.extend(len16(opcodes::GUI_EMPTY_STATE, &home));

        // gui_config_state: one option of each type, one theme preview, one keybinding.
        let mut config = Vec::new();
        write_u16(&mut config, 5);
        s8(&mut config, b"wrap");
        config.extend_from_slice(&[1, 1]);
        s8(&mut config, b"margin");
        config.push(2);
        write_u32(&mut config, (-3i32) as u32);
        s8(&mut config, b"font");
        config.push(3);
        s16(&mut config, b"Mono");
        s8(&mut config, b"theme");
        config.push(4);
        s16(&mut config, b"doom_one");
        s8(&mut config, b"spacing");
        config.push(5);
        config.extend_from_slice(&1.5f64.to_bits().to_be_bytes());
        write_u16(&mut config, 1);
        s8(&mut config, b"Doom One");
        s8(&mut config, b"doom_one");
        config.extend_from_slice(&[0x28, 0x2C, 0x34, 0xBB, 0xC2, 0xCF, 0x51, 0xAF, 0xEF]);
        write_u16(&mut config, 1);
        s8(&mut config, b"normal");
        for text in [&b"SPC f f"[..], b"find_file", b"Find file"] {
            s16(&mut config, text);
        }
        frame_commands.extend(len16(opcodes::GUI_CONFIG_STATE, &config));

        // gui_menu_bar: one command item.
        let mut menu = Vec::new();
        write_u16(&mut menu, 1);
        for text in [&b"f s"[..], b"Save", b"Files"] {
            s16(&mut menu, text);
        }
        menu.push(0);
        s16(&mut menu, b"save");
        s8(&mut menu, "\u{2318}S".as_bytes());
        frame_commands.extend(len16(opcodes::GUI_MENU_BAR, &menu));

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        frame.extend(frame_commands);
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        // A delta that hides the empty state and sends nothing else.
        let mut delta = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 1);
        write_u32(&mut delta, 1);
        delta.extend(len16(opcodes::GUI_EMPTY_STATE, &[0]));
        delta.push(opcodes::COMMIT_FRAME);
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 0);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_notifications(
                empty,
                &mut MingaNotifications::default()
            ));
            assert!(!minga_chrome_snapshot_theme(
                empty,
                &mut MingaTheme::default()
            ));
            assert!(!minga_chrome_snapshot_config_state(
                empty,
                &mut MingaConfigState::default()
            ));
            let mut status = MingaFeedStatus::default();
            let mut snapshots = Vec::new();
            for bytes in [&frame, &delta] {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
                snapshots.push(minga_core_chrome_snapshot(handle));
            }
            let (first, second) = (snapshots[0], snapshots[1]);
            let summary = minga_core_theme_summary(handle);
            minga_core_free(handle);

            // An option's unused text is the default, a NULL pointer of length 0.
            let text = |b: MingaBytes| {
                if b.len == 0 {
                    Vec::new()
                } else {
                    slice::from_raw_parts(b.ptr, b.len).to_vec()
                }
            };

            let mut list = MingaNotifications::default();
            assert!(minga_chrome_snapshot_notifications(second, &mut list));
            assert_eq!((list.version, list.count), (2, 1));
            let mut card = MingaNotification::default();
            assert!(minga_chrome_snapshot_notification(second, 0, &mut card));
            assert_eq!(
                (
                    card.level,
                    card.flags,
                    card.created_at,
                    card.updated_at,
                    card.auto_dismiss_ms,
                    card.repeat_count,
                    card.action_count
                ),
                (1, 1, 7, 9, u32::MAX, 3, 1)
            );
            assert_eq!(
                (
                    text(card.id),
                    text(card.title),
                    text(card.body),
                    text(card.source)
                ),
                (
                    b"n-1".to_vec(),
                    b"Build failed".to_vec(),
                    b"bad \xFF".to_vec(),
                    b"build".to_vec()
                )
            );
            assert!(!minga_chrome_snapshot_notification(second, 1, &mut card));
            let mut action = MingaNotificationAction::default();
            assert!(minga_chrome_snapshot_notification_action(
                second,
                0,
                0,
                &mut action
            ));
            assert_eq!(
                (text(action.id), text(action.key)),
                (b"retry".to_vec(), b"SPC r".to_vec())
            );
            assert!(!minga_chrome_snapshot_notification_action(
                second,
                0,
                1,
                &mut action
            ));

            let mut timeline = MingaEditTimeline::default();
            assert!(minga_chrome_snapshot_edit_timeline(first, &mut timeline));
            assert_eq!(
                (
                    timeline.visible,
                    timeline.viewing_index,
                    timeline.generation,
                    timeline.entry_count,
                    timeline.file_count
                ),
                (1, 1, 5, 1, 1)
            );
            let mut entry = MingaEditTimelineEntry::default();
            assert!(minga_chrome_snapshot_edit_timeline_entry(
                first, 0, &mut entry
            ));
            assert_eq!(
                (
                    entry.index,
                    text(entry.tool_name),
                    entry.timestamp_delta,
                    text(entry.entry_id)
                ),
                (0, b"edit_file".to_vec(), 1200, b"e-1".to_vec())
            );
            let mut file = MingaEditTimelineFile::default();
            assert!(minga_chrome_snapshot_edit_timeline_file(
                first, 0, &mut file
            ));
            assert_eq!(
                (
                    text(file.path),
                    file.entry_count,
                    file.lines_added,
                    file.lines_removed,
                    file.review_status
                ),
                (b"lib/a.ex".to_vec(), 1, 4, 2, 1)
            );

            let mut home = MingaEmptyState::default();
            assert!(minga_chrome_snapshot_empty_state(first, &mut home));
            assert_eq!(
                (
                    text(home.title),
                    text(home.path),
                    text(home.focused_id),
                    home.section_count
                ),
                (
                    b"minga".to_vec(),
                    b"~/src/minga".to_vec(),
                    b"find".to_vec(),
                    1
                )
            );
            let mut section = MingaEmptyStateSection::default();
            assert!(minga_chrome_snapshot_empty_state_section(
                first,
                0,
                &mut section
            ));
            assert_eq!(
                (section.section_id, text(section.title), section.item_count),
                (6, b"Next".to_vec(), 1)
            );
            let mut item = MingaEmptyStateItem::default();
            assert!(minga_chrome_snapshot_empty_state_item(
                first, 0, 0, &mut item
            ));
            assert_eq!(
                (item.kind, text(item.label), item.icon_color),
                (2, b"Find file".to_vec(), 0x112233)
            );
            // The delta hid it.
            assert!(!minga_chrome_snapshot_empty_state(second, &mut home));

            let mut config = MingaConfigState::default();
            assert!(minga_chrome_snapshot_config_state(second, &mut config));
            assert_eq!(
                (
                    config.option_count,
                    config.theme_preview_count,
                    config.keybinding_count
                ),
                (5, 1, 1)
            );
            let mut opts = Vec::new();
            for index in 0..5 {
                let mut o = MingaConfigOption::default();
                assert!(minga_chrome_snapshot_config_option(second, index, &mut o));
                opts.push((
                    text(o.name),
                    o.value_type,
                    o.bool_value,
                    o.int_value,
                    o.float_bits,
                    text(o.text),
                ));
            }
            assert_eq!(
                opts,
                vec![
                    (b"wrap".to_vec(), 1, true, 0, 0, Vec::new()),
                    (b"margin".to_vec(), 2, false, -3, 0, Vec::new()),
                    (b"font".to_vec(), 3, false, 0, 0, b"Mono".to_vec()),
                    (b"theme".to_vec(), 4, false, 0, 0, b"doom_one".to_vec()),
                    (
                        b"spacing".to_vec(),
                        5,
                        false,
                        0,
                        1.5f64.to_bits(),
                        Vec::new()
                    ),
                ]
            );
            let mut preview = MingaThemePreview::default();
            assert!(minga_chrome_snapshot_config_theme_preview(
                second,
                0,
                &mut preview
            ));
            assert_eq!(
                (text(preview.atom), preview.editor_bg, preview.accent),
                (b"doom_one".to_vec(), 0x282C34, 0x51AFEF)
            );
            let mut binding = MingaConfigKeybinding::default();
            assert!(minga_chrome_snapshot_config_keybinding(
                second,
                0,
                &mut binding
            ));
            assert_eq!(
                (text(binding.mode), text(binding.command)),
                (b"normal".to_vec(), b"find_file".to_vec())
            );

            let mut menu = MingaMenuBar::default();
            assert!(minga_chrome_snapshot_menu_bar(second, &mut menu));
            assert_eq!(menu.item_count, 1);
            let mut menu_item = MingaMenuBarItem::default();
            assert!(minga_chrome_snapshot_menu_bar_item(
                second,
                0,
                &mut menu_item
            ));
            assert_eq!(
                (
                    text(menu_item.path),
                    text(menu_item.section),
                    menu_item.kind,
                    text(menu_item.command),
                    text(menu_item.platform_key)
                ),
                (
                    b"f s".to_vec(),
                    b"Files".to_vec(),
                    0,
                    b"save".to_vec(),
                    "\u{2318}S".as_bytes().to_vec()
                )
            );

            let mut theme = MingaTheme::default();
            assert!(minga_chrome_snapshot_theme(second, &mut theme));
            // The committed model's theme, in ascending slot order.
            let mut color = MingaThemeColor::default();
            let mut colors = Vec::new();
            for index in 0..theme.slot_count {
                assert!(minga_chrome_snapshot_theme_color(second, index, &mut color));
                colors.push((color.slot, color.rgb));
            }
            assert!(!minga_chrome_snapshot_theme_color(
                second,
                theme.slot_count,
                &mut color
            ));
            assert!(colors.windows(2).all(|pair| pair[0].0 < pair[1].0));
            let slot = |slot: u8| colors.iter().find(|c| c.0 == slot).map(|c| c.1);
            assert!(summary.has_theme);
            assert_eq!(
                (slot(0x01), slot(0x02), slot(0x40)),
                (
                    Some(summary.editor_bg),
                    Some(summary.editor_fg),
                    Some(summary.accent)
                )
            );

            for same in [
                minga_chrome_snapshot_same_notifications,
                minga_chrome_snapshot_same_edit_timeline,
                minga_chrome_snapshot_same_empty_state,
                minga_chrome_snapshot_same_config_state,
                minga_chrome_snapshot_same_menu_bar,
                minga_chrome_snapshot_same_theme,
            ] {
                assert!(same(second, second) && !same(second, empty) && !same(second, ptr::null()));
            }
            assert!(minga_chrome_snapshot_same_theme(empty, ptr::null()));
            // The delta sent only the empty state.
            assert!(!minga_chrome_snapshot_same_empty_state(second, first));
            for same in [
                minga_chrome_snapshot_same_notifications,
                minga_chrome_snapshot_same_edit_timeline,
                minga_chrome_snapshot_same_config_state,
                minga_chrome_snapshot_same_menu_bar,
                minga_chrome_snapshot_same_theme,
            ] {
                assert!(same(second, first));
            }

            minga_chrome_snapshot_free(first);
            minga_chrome_snapshot_free(second);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn ffi_extension_accessors_borrow_from_the_snapshot() {
        use minga_wire::codec::{write_string8, write_string16, write_u16, write_u32};
        use minga_wire::generated::enums::ExtensionOverlayShape;
        use minga_wire::generated::messages::{ExtensionOverlayEntry, GuiExtensionOverlay};
        use minga_wire::{Command, encode_command};

        fn s8(out: &mut Vec<u8>, text: &[u8]) {
            write_string8(out, text).unwrap();
        }
        fn s16(out: &mut Vec<u8>, text: &[u8]) {
            write_string16(out, text).unwrap();
        }

        let mut frame_commands = Vec::new();
        encode_command(
            &Command::GuiExtensionOverlay(GuiExtensionOverlay {
                entries: vec![ExtensionOverlayEntry {
                    extension: b"jump".to_vec(),
                    overlay_id: b"hint".to_vec(),
                    window_id: 1,
                    row: 2,
                    col: 3,
                    shape: ExtensionOverlayShape::CursorWithLabel,
                    fg: 0x112233,
                    opacity: 200,
                    content: b"bad \xFF".to_vec(),
                }],
            }),
            &mut frame_commands,
        )
        .unwrap();

        // gui_extension_panel as the BEAM lays it out (`docs/GUI_PROTOCOL.md`): one right-hand panel, 12 lines, visible, with one block of each kind.
        let mut panel = vec![1];
        s8(&mut panel, b"todo");
        s8(&mut panel, b"list");
        s8(&mut panel, b"Todo");
        panel.extend_from_slice(&[1, 1, 12, 1, 9]);
        panel.push(0);
        s16(&mut panel, b"plain");
        panel.extend_from_slice(&[1, 1]);
        s16(&mut panel, b"bold");
        panel.extend_from_slice(&[0xAA, 0xBB, 0xCC, 1, 0]);
        // A table of two columns and two rows, the second selected.
        panel.extend_from_slice(&[2, 2]);
        write_u16(&mut panel, 2);
        write_u16(&mut panel, 1);
        for text in [&b"Name"[..], b"Size", b"a", b"1", b"b", b"2"] {
            s16(&mut panel, text);
        }
        panel.extend_from_slice(&[3, 1]);
        s16(&mut panel, b"key");
        s16(&mut panel, b"value");
        panel.push(4);
        panel.push(5);
        s16(&mut panel, b"Loading");
        write_u16(&mut panel, 42);
        // A tree of one leaf node.
        panel.push(6);
        let mut tree = vec![1];
        s16(&mut tree, b"root");
        tree.extend_from_slice(&[1, 0, 0]);
        write_u16(&mut panel, tree.len() as u16);
        panel.extend(tree);
        panel.push(255);
        // A table with no columns has its rows and no cells.
        panel.extend_from_slice(&[2, 0]);
        write_u16(&mut panel, 3);
        write_u16(&mut panel, 0xFFFF);
        frame_commands.push(opcodes::GUI_EXTENSION_PANEL);
        write_u16(&mut frame_commands, panel.len() as u16);
        frame_commands.extend(panel);

        // gui_extension_runtime: extension id, channel, payload.
        let mut runtime = Vec::new();
        s16(&mut runtime, b"board");
        s16(&mut runtime, b"open");
        runtime.extend_from_slice(&[0, 0xFF, 7]);
        frame_commands.push(opcodes::GUI_EXTENSION_RUNTIME);
        write_u32(&mut frame_commands, runtime.len() as u32);
        frame_commands.extend(runtime);

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        frame.extend(frame_commands);
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        // A delta that sends no extension chrome.
        let mut delta = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 1);
        write_u32(&mut delta, 1);
        delta.push(opcodes::COMMIT_FRAME);
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 0);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_extension_overlay(
                empty,
                &mut MingaExtensionOverlay::default()
            ));
            assert!(!minga_chrome_snapshot_extension_panels(
                empty,
                &mut MingaExtensionPanels::default()
            ));
            let text = |b: MingaBytes| {
                if b.len == 0 {
                    Vec::new()
                } else {
                    slice::from_raw_parts(b.ptr, b.len).to_vec()
                }
            };
            let mut status = MingaFeedStatus::default();
            let mut snapshots = Vec::new();
            let mut runtime_effects = Vec::new();
            for bytes in [&frame, &delta] {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
                snapshots.push(minga_core_chrome_snapshot(handle));
                let mut effect = MingaCoreEffect::default();
                let mut delivered = Vec::new();
                while minga_core_take_effect(handle, &mut effect) {
                    if effect.kind == 11 {
                        delivered.push((
                            text(MingaBytes {
                                ptr: effect.text_buf.ptr,
                                len: effect.text_buf.len,
                            }),
                            text(MingaBytes {
                                ptr: effect.detail_buf.ptr,
                                len: effect.detail_buf.len,
                            }),
                            text(MingaBytes {
                                ptr: effect.payload_buf.ptr,
                                len: effect.payload_buf.len,
                            }),
                        ));
                    }
                    minga_core_free_effect(effect);
                }
                runtime_effects.push(delivered);
            }
            let (first, second) = (snapshots[0], snapshots[1]);
            minga_core_free(handle);

            // The keyframe delivered its runtime message once, and the delta, which sent none, delivered nothing.
            assert_eq!(
                runtime_effects,
                vec![
                    vec![(b"board".to_vec(), b"open".to_vec(), vec![0, 0xFF, 7])],
                    vec![]
                ]
            );

            let mut overlay = MingaExtensionOverlay::default();
            assert!(minga_chrome_snapshot_extension_overlay(
                second,
                &mut overlay
            ));
            assert_eq!(overlay.count, 1);
            let mut entry = MingaExtensionOverlayEntry::default();
            assert!(minga_chrome_snapshot_extension_overlay_entry(
                second, 0, &mut entry
            ));
            assert_eq!(
                (
                    entry.window_id,
                    entry.row,
                    entry.col,
                    entry.shape,
                    entry.fg,
                    entry.opacity
                ),
                (1, 2, 3, 1, 0x112233, 200)
            );
            assert_eq!(
                (
                    text(entry.extension),
                    text(entry.overlay_id),
                    text(entry.content)
                ),
                (b"jump".to_vec(), b"hint".to_vec(), b"bad \xFF".to_vec())
            );
            assert!(!minga_chrome_snapshot_extension_overlay_entry(
                second, 1, &mut entry
            ));

            let mut panels = MingaExtensionPanels::default();
            assert!(minga_chrome_snapshot_extension_panels(second, &mut panels));
            assert_eq!(panels.count, 1);
            let mut p = MingaExtensionPanel::default();
            assert!(minga_chrome_snapshot_extension_panel(second, 0, &mut p));
            assert_eq!(
                (
                    p.position,
                    p.size_type,
                    p.size_value,
                    p.visible,
                    p.block_count
                ),
                (1, 1, 12, 1, 9)
            );
            assert_eq!(
                (text(p.extension), text(p.panel_id), text(p.title)),
                (b"todo".to_vec(), b"list".to_vec(), b"Todo".to_vec())
            );
            assert!(!minga_chrome_snapshot_extension_panel(second, 1, &mut p));

            let mut kinds = Vec::new();
            let mut block = MingaExtensionPanelBlock::default();
            for index in 0..9 {
                assert!(minga_chrome_snapshot_extension_panel_block(
                    second, 0, index, &mut block
                ));
                kinds.push(block.kind);
            }
            assert_eq!(kinds, vec![0, 1, 2, 3, 4, 5, 6, 255, 2]);
            assert!(!minga_chrome_snapshot_extension_panel_block(
                second, 0, 9, &mut block
            ));

            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 0, &mut block
            ));
            assert_eq!(text(block.text), b"plain".to_vec());

            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 1, &mut block
            ));
            assert_eq!(block.item_count, 1);
            let mut run = MingaExtensionStyledRun::default();
            assert!(minga_chrome_snapshot_extension_panel_styled_run(
                second, 0, 1, 0, &mut run
            ));
            assert_eq!(
                (text(run.text), run.fg, run.bold, run.italic),
                (b"bold".to_vec(), 0xAABBCC, 1, 0)
            );
            // A run of a block that is not styled text is no run.
            assert!(!minga_chrome_snapshot_extension_panel_styled_run(
                second, 0, 0, 0, &mut run
            ));

            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 2, &mut block
            ));
            assert_eq!(
                (block.item_count, block.row_count, block.selected),
                (2, 2, 1)
            );
            let mut cell = MingaBytes::default();
            let mut columns = Vec::new();
            for column in 0..2 {
                assert!(minga_chrome_snapshot_extension_panel_table_column(
                    second, 0, 2, column, &mut cell
                ));
                columns.push(text(cell));
            }
            assert_eq!(columns, vec![b"Name".to_vec(), b"Size".to_vec()]);
            let mut cells = Vec::new();
            for index in 0..4 {
                assert!(minga_chrome_snapshot_extension_panel_table_cell(
                    second, 0, 2, index, &mut cell
                ));
                cells.push(text(cell));
            }
            assert_eq!(
                cells,
                vec![b"a".to_vec(), b"1".to_vec(), b"b".to_vec(), b"2".to_vec()]
            );
            assert!(!minga_chrome_snapshot_extension_panel_table_cell(
                second, 0, 2, 4, &mut cell
            ));
            assert!(!minga_chrome_snapshot_extension_panel_table_column(
                second, 0, 3, 0, &mut cell
            ));

            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 3, &mut block
            ));
            assert_eq!(block.item_count, 1);
            let mut pair = MingaExtensionKeyValue::default();
            assert!(minga_chrome_snapshot_extension_panel_key_value(
                second, 0, 3, 0, &mut pair
            ));
            assert_eq!(
                (text(pair.key), text(pair.value)),
                (b"key".to_vec(), b"value".to_vec())
            );
            assert!(!minga_chrome_snapshot_extension_panel_key_value(
                second, 0, 2, 0, &mut pair
            ));

            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 5, &mut block
            ));
            assert_eq!((text(block.text), block.percent), (b"Loading".to_vec(), 42));
            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 6, &mut block
            ));
            assert_eq!(block.item_count, 1);
            assert!(minga_chrome_snapshot_extension_panel_block(
                second, 0, 8, &mut block
            ));
            assert_eq!(
                (block.item_count, block.row_count, block.selected),
                (0, 3, 0xFFFF)
            );

            for same in [
                minga_chrome_snapshot_same_extension_overlay,
                minga_chrome_snapshot_same_extension_panels,
            ] {
                assert!(same(second, second) && !same(second, empty) && !same(second, ptr::null()));
                // The delta sent neither.
                assert!(same(second, first));
                assert!(same(empty, ptr::null()));
            }

            minga_chrome_snapshot_free(first);
            minga_chrome_snapshot_free(second);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn extension_runtime_reaches_the_shell_only_from_a_published_frame() {
        use crate::MingaCore;
        use minga_frontend_core::Effect;
        use minga_wire::codec::{write_string16, write_u32};

        let runtime = |channel: &[u8]| {
            let mut body = Vec::new();
            write_string16(&mut body, b"board").unwrap();
            write_string16(&mut body, channel).unwrap();
            body.push(1);
            let mut out = vec![opcodes::GUI_EXTENSION_RUNTIME];
            write_u32(&mut out, body.len() as u32);
            out.extend(body);
            out
        };
        let frame = |frame_seq: u32, base: u32, channel: &[u8]| {
            let mut out = vec![opcodes::BEGIN_FRAME];
            write_u32(&mut out, frame_seq);
            write_u32(&mut out, base);
            write_u32(&mut out, 1);
            out.extend(runtime(channel));
            out.push(opcodes::COMMIT_FRAME);
            write_u32(&mut out, frame_seq);
            write_u32(&mut out, 0);
            out
        };
        let delivered = |core: &mut MingaCore| {
            let mut channels = Vec::new();
            while let Some(effect) = core.take_effect() {
                if let Effect::ExtensionRuntime(message) = effect {
                    channels.push(message.channel);
                }
            }
            channels
        };

        let mut core = MingaCore::new();
        // Outside a frame, a runtime message is ignored.
        core.feed_bytes(&packet4(&runtime(b"loose")));
        assert!(delivered(&mut core).is_empty());
        // A frame the core rejects delivers nothing.
        let summary = core.feed_bytes(&packet4(&frame(2, 1, b"rejected")));
        assert_eq!(summary.frames_rejected, 1);
        assert!(delivered(&mut core).is_empty());
        // A published frame delivers its message once.
        let keyframe = build_valid_keyframe();
        let mut published = keyframe[4..keyframe.len() - 9].to_vec();
        published.extend(runtime(b"published"));
        published.extend_from_slice(&keyframe[keyframe.len() - 9..]);
        let summary = core.feed_bytes(&packet4(&published));
        assert_eq!(summary.frames_committed, 1);
        assert_eq!(delivered(&mut core), vec![b"published".to_vec()]);
        assert!(delivered(&mut core).is_empty());
    }

    /// Extensions choose their names, ids, channels and text, so the core holds every one of them as sent, UTF-8 or not, and never refuses the frame for it: a refused frame is answered with a keyframe carrying the same bytes.
    #[test]
    fn extension_text_that_is_not_utf8_is_held_as_sent_and_never_refuses_the_frame() {
        use crate::MingaCore;
        use minga_frontend_core::Effect;
        use minga_wire::codec::{write_string8, write_string16, write_u16, write_u32};
        use minga_wire::hand::gui_extension_panel::Block;

        const BAD: &[u8] = b"bad \xFF\xFE text \xC0";
        let s8 = |out: &mut Vec<u8>| write_string8(out, BAD).unwrap();
        let s16 = |out: &mut Vec<u8>| write_string16(out, BAD).unwrap();

        // gui_extension_overlay: one entry whose extension, overlay id and content are BAD.
        let mut overlay = vec![1];
        s8(&mut overlay);
        s8(&mut overlay);
        write_u16(&mut overlay, 1);
        write_u16(&mut overlay, 0);
        write_u16(&mut overlay, 0);
        overlay.extend_from_slice(&[2, 0xAA, 0xBB, 0xCC, 0xFF]);
        s16(&mut overlay);
        // gui_extension_panel: one panel whose extension, id and title are BAD, with every text-bearing block kind holding BAD.
        let mut panel = vec![1];
        s8(&mut panel);
        s8(&mut panel);
        s8(&mut panel);
        panel.extend_from_slice(&[0, 0, 30, 1, 5]);
        panel.push(0);
        s16(&mut panel);
        panel.extend_from_slice(&[1, 1]);
        s16(&mut panel);
        panel.extend_from_slice(&[1, 2, 3, 0, 1]);
        panel.extend_from_slice(&[2, 1]);
        write_u16(&mut panel, 1);
        write_u16(&mut panel, 0);
        s16(&mut panel);
        s16(&mut panel);
        panel.extend_from_slice(&[3, 1]);
        s16(&mut panel);
        s16(&mut panel);
        panel.push(5);
        s16(&mut panel);
        write_u16(&mut panel, 50);
        // gui_extension_runtime: extension id and channel are BAD.
        let mut runtime = Vec::new();
        s16(&mut runtime);
        s16(&mut runtime);
        runtime.extend_from_slice(&[0, 0xFF]);

        let mut commands = vec![opcodes::GUI_EXTENSION_OVERLAY];
        write_u16(&mut commands, overlay.len() as u16);
        commands.extend(overlay);
        commands.push(opcodes::GUI_EXTENSION_PANEL);
        write_u16(&mut commands, panel.len() as u16);
        commands.extend(panel);
        commands.push(opcodes::GUI_EXTENSION_RUNTIME);
        write_u32(&mut commands, runtime.len() as u32);
        commands.extend(runtime);
        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        frame.extend(commands);
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        let mut core = MingaCore::new();
        let summary = core.feed_bytes(&packet4(&frame));
        assert_eq!((summary.frames_committed, summary.frames_rejected), (1, 0));

        let mut delivered = Vec::new();
        while let Some(effect) = core.take_effect() {
            if let Effect::ExtensionRuntime(message) = effect {
                delivered.push(message);
            }
        }
        assert_eq!(delivered.len(), 1);
        assert_eq!(
            (&delivered[0].extension_id[..], &delivered[0].channel[..]),
            (BAD, BAD)
        );
        assert_eq!(delivered[0].payload, vec![0, 0xFF]);

        let chrome = core.chrome();
        let entry = &chrome.extension_overlay().unwrap().entries[0];
        for text in [&entry.extension, &entry.overlay_id, &entry.content] {
            assert_eq!(&text[..], BAD);
        }
        let held = &chrome.extension_panel().unwrap().panels[0];
        for text in [&held.extension, &held.panel_id, &held.title] {
            assert_eq!(&text[..], BAD);
        }
        let mut texts: Vec<&[u8]> = Vec::new();
        for block in &held.blocks {
            match block {
                Block::Text(text) => texts.push(text),
                Block::StyledText(runs) => texts.extend(runs.iter().map(|run| &run.text[..])),
                Block::Table(table) => {
                    texts.extend(table.columns.iter().map(|c| &c[..]));
                    texts.extend(table.cells.iter().map(|c| &c[..]));
                }
                Block::KeyValue(pairs) => {
                    for pair in pairs {
                        texts.push(&pair.key);
                        texts.push(&pair.value);
                    }
                }
                Block::Progress { label, .. } => texts.push(label),
                other => panic!("unexpected block {other:?}"),
            }
        }
        assert_eq!(texts, vec![BAD; 7]);
    }

    #[test]
    fn ffi_sidebar_accessors_borrow_from_the_snapshot() {
        use minga_wire::codec::write_string8;
        use minga_wire::generated::enums::{
            GitFileStatus, GitRepoState, GitToastAction, GitToastLevel,
        };
        use minga_wire::generated::messages::{
            EmptyList, EmptyListAction, GitStatusEntry, GitToast, GuiGitStatus,
        };
        use minga_wire::{Command, encode_command};

        fn len32(opcode: u8, body: Vec<u8>) -> Vec<u8> {
            let mut out = vec![opcode];
            write_u32(&mut out, body.len() as u32);
            out.extend(body);
            out
        }

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        // gui_file_tree v4: ready, focused, generation 7, two rows, "a" selected.
        let mut tree = vec![4, 0x03, 3];
        write_u32(&mut tree, 7);
        write_string16(&mut tree, b"a").unwrap();
        write_string16(&mut tree, b"/project").unwrap();
        write_u16(&mut tree, 30);
        write_u16(&mut tree, 2);
        write_string16(&mut tree, b"").unwrap();
        for (id, flags, git) in [(&b"a"[..], 0x0001u16, 0u8), (b"b", 0x0020, 1)] {
            write_u32(&mut tree, 0xABCD);
            write_u16(&mut tree, flags);
            tree.extend_from_slice(&[1, git]);
            for count in [1, 2, 3, 4] {
                write_u16(&mut tree, count);
            }
            write_string8(&mut tree, &[1, 0]).unwrap();
            write_string16(&mut tree, id).unwrap();
            write_string16(&mut tree, b"/project/x").unwrap();
            write_string16(&mut tree, b"x").unwrap();
            write_string16(&mut tree, id).unwrap();
            write_string8(&mut tree, b"I").unwrap();
            tree.push(2);
            write_u32(&mut tree, 9);
            write_string16(&mut tree, b"renamed").unwrap();
            tree.extend_from_slice(&[0x11, 0x22, 0x33, 4]);
        }
        frame.extend(len32(opcodes::GUI_FILE_TREE, tree));
        frame.extend(
            [Command::GuiGitStatus(GuiGitStatus {
                repo_state: GitRepoState::Normal,
                syncing: 1,
                ahead: 2,
                behind: 3,
                branch: b"main".to_vec(),
                entries: vec![
                    GitStatusEntry {
                        path_hash: 5,
                        section: 1,
                        status: GitFileStatus::Modified,
                        path: b"lib/a.ex".to_vec(),
                    },
                    GitStatusEntry {
                        section: 9,
                        path: b"odd".to_vec(),
                        ..GitStatusEntry::default()
                    },
                ],
                toast: GitToast {
                    present: 1,
                    level: GitToastLevel::Error,
                    action: GitToastAction::PullAndRetry,
                    message: b"rejected".to_vec(),
                    id: 44,
                },
                entry_base_path: b"/project".to_vec(),
                last_commit_message: b"wip".to_vec(),
                stash_count: 1,
                panel_id: 8,
                commit_target_id: 6,
                empty: EmptyList {
                    title: b"Nothing to commit.".to_vec(),
                    actions: vec![EmptyListAction {
                        id: b"push".to_vec(),
                        key: b"P".to_vec(),
                        label: b"Push".to_vec(),
                    }],
                    ..EmptyList::default()
                },
                ..GuiGitStatus::default()
            })]
            .iter()
            .flat_map(|command| {
                let mut out = Vec::new();
                encode_command(command, &mut out).unwrap();
                out
            }),
        );
        // gui_sidebars v1: one visible git sidebar with no badge.
        let mut sidebars = vec![1];
        write_u16(&mut sidebars, 1);
        write_string16(&mut sidebars, b"git").unwrap();
        for text in [&b"git"[..], b"Git", b"git_status", b"G"] {
            write_string16(&mut sidebars, text).unwrap();
        }
        write_u16(&mut sidebars, 2);
        sidebars.push(0x01);
        write_u16(&mut sidebars, 40);
        write_u16(&mut sidebars, 0xFFFF);
        frame.extend(len32(opcodes::GUI_SIDEBARS, sidebars));
        // gui_observatory: a visible header, one node, and two sparklines for it of which the last wins.
        let mut observatory = vec![0x01];
        write_u16(&mut observatory, 3);
        observatory.push(1);
        write_u16(&mut observatory, 1);
        let mut node = Vec::new();
        write_string8(&mut node, b"<0.1.0>").unwrap();
        write_string8(&mut node, b"").unwrap();
        write_string16(&mut node, b"root").unwrap();
        node.extend_from_slice(&[0, 0]);
        write_u32(&mut node, 1024);
        write_u16(&mut node, 3);
        write_u32(&mut node, 77);
        observatory.push(0x02);
        write_u16(&mut observatory, node.len() as u16);
        observatory.extend(node);
        let mut sparklines = Vec::new();
        for sample in [1u16, 65535] {
            write_string8(&mut sparklines, b"<0.1.0>").unwrap();
            sparklines.push(1);
            write_u16(&mut sparklines, sample);
        }
        observatory.push(0x03);
        write_u16(&mut observatory, sparklines.len() as u16);
        observatory.extend(sparklines);
        frame.extend(len32(opcodes::GUI_OBSERVATORY, observatory));
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        // A delta that selects row b and drops focus.
        let mut delta = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 1);
        write_u32(&mut delta, 1);
        let mut selection = vec![0];
        write_u32(&mut selection, 7);
        write_string16(&mut selection, b"b").unwrap();
        delta.push(opcodes::GUI_FILE_TREE_SELECTION);
        write_u16(&mut delta, selection.len() as u16);
        delta.extend(selection);
        delta.push(opcodes::COMMIT_FRAME);
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 0);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            assert!(!minga_chrome_snapshot_file_tree(
                empty,
                &mut MingaFileTree::default()
            ));
            let mut status = MingaFeedStatus::default();
            let mut snapshots = Vec::new();
            for bytes in [&frame, &delta] {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
                snapshots.push(minga_core_chrome_snapshot(handle));
            }
            let (first, selected) = (snapshots[0], snapshots[1]);
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            let mut tree = MingaFileTree::default();
            assert!(minga_chrome_snapshot_file_tree(first, &mut tree));
            assert_eq!(
                (
                    tree.tree_flags,
                    tree.tree_state,
                    tree.generation,
                    text(tree.selected_id),
                    tree.focused,
                    text(tree.root),
                    tree.tree_width,
                    tree.row_count,
                    tree.has_empty
                ),
                (
                    0x03,
                    3,
                    7,
                    b"a".to_vec(),
                    true,
                    b"/project".to_vec(),
                    30,
                    2,
                    false
                )
            );
            assert!(minga_chrome_snapshot_file_tree(selected, &mut tree));
            assert_eq!(
                (text(tree.selected_id), tree.focused),
                (b"b".to_vec(), false)
            );
            let mut row = MingaFileTreeRow::default();
            assert!(minga_chrome_snapshot_file_tree_row(selected, 1, &mut row));
            assert_eq!(
                (
                    (
                        row.path_hash,
                        row.row_flags,
                        row.depth,
                        row.git_status,
                        [
                            row.diagnostic_error_count,
                            row.diagnostic_warning_count,
                            row.diagnostic_info_count,
                            row.diagnostic_hint_count
                        ],
                        slice::from_raw_parts(row.guides, row.guide_count).to_vec(),
                    ),
                    (
                        text(row.id),
                        text(row.rel_path),
                        text(row.icon),
                        row.editing_type,
                        row.editing_token,
                        text(row.editing_text),
                        row.icon_color,
                        row.heat_level
                    )
                ),
                (
                    (0xABCD, 0x0020, 1, 1, [1, 2, 3, 4], vec![1, 0],),
                    (
                        b"b".to_vec(),
                        b"x".to_vec(),
                        b"I".to_vec(),
                        2,
                        9,
                        b"renamed".to_vec(),
                        0x112233,
                        4
                    )
                )
            );
            assert!(!minga_chrome_snapshot_file_tree_row(selected, 2, &mut row));
            assert!(!minga_chrome_snapshot_file_tree_empty(
                selected,
                &mut MingaEmptyList::default()
            ));
            assert!(!minga_chrome_snapshot_file_tree_close_hint(
                selected,
                &mut MingaEmptyListAction::default()
            ));
            let mut picked = MingaFileTreeSelection::default();
            assert!(!minga_chrome_snapshot_file_tree_selection(
                first,
                &mut picked
            ));
            assert!(minga_chrome_snapshot_file_tree_selection(
                selected,
                &mut picked
            ));
            assert_eq!(
                (picked.focused, picked.generation, text(picked.selected_id)),
                (false, 7, b"b".to_vec())
            );

            let mut git = MingaGitStatus::default();
            assert!(minga_chrome_snapshot_git_status(selected, &mut git));
            assert_eq!(
                (
                    (
                        git.repo_state,
                        git.syncing,
                        git.ahead,
                        git.behind,
                        text(git.branch),
                        git.entry_count,
                        git.has_toast,
                        git.toast_level,
                        git.toast_action,
                        text(git.toast_message),
                    ),
                    (
                        git.toast_id,
                        text(git.entry_base_path),
                        text(git.last_commit_message),
                        git.stash_count,
                        git.panel_id,
                        git.commit_target_id,
                        git.warning_count
                    )
                ),
                (
                    (
                        0,
                        true,
                        2,
                        3,
                        b"main".to_vec(),
                        1,
                        true,
                        1,
                        1,
                        b"rejected".to_vec(),
                    ),
                    (44, b"/project".to_vec(), b"wip".to_vec(), 1, 8, 6, 1)
                )
            );
            let mut entry = MingaGitStatusEntry::default();
            assert!(minga_chrome_snapshot_git_status_entry(
                selected, 0, &mut entry
            ));
            assert_eq!(
                (
                    entry.path_hash,
                    entry.section,
                    entry.status,
                    text(entry.path)
                ),
                (5, 1, 1, b"lib/a.ex".to_vec())
            );
            let mut warning = MingaBytes::default();
            assert!(minga_chrome_snapshot_git_status_warning(
                selected,
                0,
                &mut warning
            ));
            assert_eq!(text(warning), b"Invalid git status section: 9".to_vec());
            let mut clean = MingaEmptyList::default();
            assert!(minga_chrome_snapshot_git_status_empty(selected, &mut clean));
            assert_eq!(
                (text(clean.title), clean.action_count),
                (b"Nothing to commit.".to_vec(), 1)
            );
            let mut action = MingaEmptyListAction::default();
            assert!(minga_chrome_snapshot_git_status_empty_action(
                selected,
                0,
                &mut action
            ));
            assert_eq!(text(action.key), b"P".to_vec());

            let mut host = MingaSidebars::default();
            assert!(minga_chrome_snapshot_sidebars(selected, &mut host));
            assert_eq!(
                (text(host.active_id), host.sidebar_count),
                (b"git".to_vec(), 1)
            );
            let mut sidebar = MingaSidebar::default();
            assert!(minga_chrome_snapshot_sidebar(selected, 0, &mut sidebar));
            assert_eq!(
                (
                    text(sidebar.id),
                    text(sidebar.display_name),
                    text(sidebar.semantic_kind),
                    text(sidebar.icon),
                    sidebar.order,
                    sidebar.flags,
                    sidebar.preferred_width,
                    sidebar.badge_count
                ),
                (
                    b"git".to_vec(),
                    b"Git".to_vec(),
                    b"git_status".to_vec(),
                    b"G".to_vec(),
                    2,
                    1,
                    40,
                    0xFFFF
                )
            );

            let mut count = 0usize;
            assert!(minga_chrome_snapshot_observatory(selected, &mut count));
            assert_eq!(count, 1);
            let mut node = MingaObservatoryNode::default();
            assert!(minga_chrome_snapshot_observatory_node(
                selected, 0, &mut node
            ));
            assert_eq!(
                (
                    text(node.pid),
                    text(node.name),
                    node.process_class,
                    node.memory,
                    node.message_queue_len,
                    node.reductions,
                    slice::from_raw_parts(node.samples, node.sample_count).to_vec()
                ),
                (
                    b"<0.1.0>".to_vec(),
                    b"root".to_vec(),
                    0,
                    1024,
                    3,
                    77,
                    vec![65535]
                )
            );

            for same in [
                minga_chrome_snapshot_same_file_tree,
                minga_chrome_snapshot_same_file_tree_selection,
                minga_chrome_snapshot_same_git_status,
                minga_chrome_snapshot_same_sidebars,
                minga_chrome_snapshot_same_observatory,
            ] {
                assert!(same(selected, selected) && !same(selected, empty));
            }
            assert!(minga_chrome_snapshot_same_file_tree(empty, ptr::null()));
            // The merged selection keeps the tree command; the surfaces the delta did not send are the very same.
            assert!(minga_chrome_snapshot_same_file_tree(selected, first));
            assert!(!minga_chrome_snapshot_same_file_tree_selection(
                selected, first
            ));
            assert!(minga_chrome_snapshot_same_git_status(selected, first));
            assert!(minga_chrome_snapshot_same_observatory(selected, first));

            minga_chrome_snapshot_free(first);
            minga_chrome_snapshot_free(selected);
            minga_chrome_snapshot_free(empty);
        }
    }

    #[test]
    fn ffi_agent_surface_accessors_borrow_from_the_snapshot() {
        use minga_wire::codec::write_string8;

        fn len32(out: &mut Vec<u8>, opcode: u8, body: &[u8]) {
            out.push(opcode);
            write_u32(out, body.len() as u32);
            out.extend_from_slice(body);
        }
        fn review(window: u16, offer: u64, replace: bool) -> Vec<u8> {
            let mut body = Vec::new();
            write_u16(&mut body, window);
            write_u64(&mut body, 3);
            write_u64(&mut body, offer);
            write_u32(&mut body, u32::MAX);
            write_u32(&mut body, 1);
            write_u32(&mut body, 0);
            body.push(u8::from(replace));
            write_u32(&mut body, u32::from(replace));
            if replace {
                write_string16(&mut body, b"file:a").unwrap();
                write_string16(&mut body, b"").unwrap();
                body.extend_from_slice(&[5]);
                write_u32(&mut body, 0);
                body.push(1);
                write_u16(&mut body, 1);
                body.extend_from_slice(&[4, 0, 2]);
                write_u32(&mut body, 0);
                write_u32(&mut body, 6);
                write_u32(&mut body, 6);
                body.extend_from_slice(b"lib/a\xCE");
            }
            let mut out = Vec::new();
            len32(&mut out, opcodes::GUI_TASK_REVIEW, &body);
            out
        }

        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        // gui_agent_help: version 1, one group with one binding.
        let mut help = vec![1, 1, 1];
        write_string16(&mut help, b"Review").unwrap();
        help.push(1);
        write_string8(&mut help, b"Tab").unwrap();
        write_string16(&mut help, b"Back").unwrap();
        len32(&mut frame, opcodes::GUI_AGENT_HELP, &help);
        // gui_surface_layout: the conversation (surface 4) at 2,45 sized 30x20.
        frame.extend_from_slice(&[opcodes::GUI_SURFACE_LAYOUT, 1, 1]);
        write_u16(&mut frame, 15);
        write_u16(&mut frame, 1);
        for value in [4, 2, 45, 30, 20, 1] {
            write_u16(&mut frame, value);
        }
        frame.push(2);
        // gui_agent_queue: one pending row with one attachment.
        let mut queue = vec![1, 1];
        write_u32(&mut queue, 7);
        for text in [&b"record"[..], b"*minga-queue*", b"1 queued", b""] {
            write_string16(&mut queue, text).unwrap();
        }
        write_u64(&mut queue, 9);
        queue.push(1);
        queue.push(7);
        write_string8(&mut queue, b"s").unwrap();
        write_string16(&mut queue, b"send now").unwrap();
        queue.push(1);
        write_u64(&mut queue, 9);
        write_u64(&mut queue, 2);
        queue.push(1);
        write_string8(&mut queue, b"1").unwrap();
        write_string16(&mut queue, b"preview").unwrap();
        write_u16(&mut queue, 1);
        write_u16(&mut queue, 3);
        queue.extend_from_slice(&[1, 1]);
        write_string16(&mut queue, b"a.ex").unwrap();
        queue.push(0);
        write_string8(&mut queue, b"").unwrap();
        write_string16(&mut queue, b"").unwrap();
        write_string16(&mut queue, b"").unwrap();
        queue.extend_from_slice(&[0, 0]);
        len32(&mut frame, opcodes::GUI_AGENT_QUEUE, &queue);
        // gui_tasks_drawer: one row with a detail line and an action, the list view, no empty state.
        let mut drawer = vec![1, 1];
        write_string8(&mut drawer, b"*minga-tasks*").unwrap();
        write_string16(&mut drawer, b"Agents").unwrap();
        write_string16(&mut drawer, b"").unwrap();
        drawer.push(1);
        drawer.push(2);
        write_u16(&mut drawer, 1);
        drawer.push(0);
        write_u16(&mut drawer, 1);
        write_string8(&mut drawer, b"t-1").unwrap();
        drawer.extend_from_slice(&[0, 2, 2]);
        write_string16(&mut drawer, b"Task").unwrap();
        write_string16(&mut drawer, b"needs you").unwrap();
        write_string8(&mut drawer, b"2m").unwrap();
        drawer.push(1);
        write_string16(&mut drawer, b"Create a.ex?").unwrap();
        write_u32(&mut drawer, 0);
        drawer.push(1);
        write_string8(&mut drawer, b"y").unwrap();
        write_string16(&mut drawer, b"Allow").unwrap();
        write_u64(&mut drawer, 77);
        drawer.push(0);
        write_string16(&mut drawer, b"").unwrap();
        write_u16(&mut drawer, 0);
        write_u16(&mut drawer, 0);
        write_string16(&mut drawer, b"").unwrap();
        drawer.push(0);
        write_string8(&mut drawer, b"").unwrap();
        write_string16(&mut drawer, b"").unwrap();
        write_string16(&mut drawer, b"").unwrap();
        drawer.extend_from_slice(&[0, 0]);
        write_u64(&mut drawer, 77);
        len32(&mut frame, opcodes::GUI_TASKS_DRAWER, &drawer);
        frame.extend(review(5, 1, true));
        frame.extend_from_slice(&keyframe[keyframe.len() - 9..]);

        // A delta that sends only review metadata.
        let mut delta = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 1);
        write_u32(&mut delta, 1);
        delta.extend(review(5, 2, false));
        delta.push(opcodes::COMMIT_FRAME);
        write_u32(&mut delta, 2);
        write_u32(&mut delta, 0);

        // SAFETY: every pointer is valid for this test, and borrows are read before the snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let empty = minga_core_chrome_snapshot(handle);
            let mut count = 0usize;
            assert!(!minga_chrome_snapshot_agent_help(empty, &mut count));
            assert!(!minga_chrome_snapshot_surface_layout(empty, &mut count));
            assert!(!minga_chrome_snapshot_task_review(
                empty,
                &mut MingaTaskReview::default()
            ));
            let mut status = MingaFeedStatus::default();
            let packet = packet4(&frame);
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!(status.frames_committed, 1);
            let snapshot = minga_core_chrome_snapshot(handle);
            let packet = packet4(&delta);
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
            let moved = minga_core_chrome_snapshot(handle);
            minga_core_free(handle);

            let text = |b: MingaBytes| slice::from_raw_parts(b.ptr, b.len).to_vec();

            assert!(minga_chrome_snapshot_agent_help(snapshot, &mut count));
            assert_eq!(count, 1);
            let mut group = MingaAgentHelpGroup::default();
            assert!(minga_chrome_snapshot_agent_help_group(
                snapshot, 0, &mut group
            ));
            assert_eq!(
                (text(group.title), group.binding_count),
                (b"Review".to_vec(), 1)
            );
            let mut binding = MingaAgentHelpBinding::default();
            assert!(minga_chrome_snapshot_agent_help_binding(
                snapshot,
                0,
                0,
                &mut binding
            ));
            assert_eq!(
                (text(binding.key), text(binding.description)),
                (b"Tab".to_vec(), b"Back".to_vec())
            );
            assert!(!minga_chrome_snapshot_agent_help_binding(
                snapshot,
                0,
                1,
                &mut binding
            ));

            assert!(minga_chrome_snapshot_surface_layout(snapshot, &mut count));
            assert_eq!(count, 1);
            let mut placement = MingaSurfacePlacement::default();
            assert!(minga_chrome_snapshot_surface_layout_placement(
                snapshot,
                0,
                &mut placement
            ));
            assert_eq!(
                (
                    placement.surface_id,
                    placement.row,
                    placement.col,
                    placement.width,
                    placement.height,
                    placement.z,
                    placement.hit_kind
                ),
                (4, 2, 45, 30, 20, 1, 2)
            );

            let mut queue = MingaAgentQueue::default();
            assert!(minga_chrome_snapshot_agent_queue(snapshot, &mut queue));
            assert_eq!(
                (
                    queue.focused,
                    queue.workspace_id,
                    queue.selected_id,
                    queue.hint_count,
                    queue.pending_count,
                    queue.removed_count
                ),
                (1, 7, 9, 1, 1, 0)
            );
            let mut hint = MingaAgentQueueHint::default();
            assert!(minga_chrome_snapshot_agent_queue_hint(
                snapshot, 0, &mut hint
            ));
            assert_eq!((hint.action, text(hint.key)), (7, b"s".to_vec()));
            let mut row = MingaAgentQueueRow::default();
            assert!(minga_chrome_snapshot_agent_queue_row(
                snapshot, false, 0, &mut row
            ));
            assert_eq!(
                (
                    row.id,
                    row.revision,
                    row.kind,
                    row.more_lines,
                    row.send_now,
                    row.attachment_label_count
                ),
                (9, 2, 1, 3, 1, 1)
            );
            assert!(!minga_chrome_snapshot_agent_queue_row(
                snapshot, true, 0, &mut row
            ));
            let mut label = MingaBytes::default();
            assert!(minga_chrome_snapshot_agent_queue_row_attachment(
                snapshot, false, 0, 0, &mut label
            ));
            assert_eq!(text(label), b"a.ex".to_vec());
            let mut empty_list = MingaEmptyList::default();
            assert!(minga_chrome_snapshot_agent_queue_empty(
                snapshot,
                &mut empty_list
            ));
            assert_eq!(empty_list.title.len, 0);

            let mut drawer = MingaTasksDrawer::default();
            assert!(minga_chrome_snapshot_tasks_drawer(snapshot, &mut drawer));
            assert_eq!(
                (
                    drawer.count_count,
                    drawer.hint_count,
                    drawer.row_count,
                    drawer.has_empty,
                    drawer.key_offer
                ),
                (1, 0, 1, false, 77)
            );
            let mut tally = MingaTasksDrawerCount::default();
            assert!(minga_chrome_snapshot_tasks_drawer_count(
                snapshot, 0, &mut tally
            ));
            assert_eq!((tally.state, tally.count), (2, 1));
            let mut drawer_row = MingaTasksDrawerRow::default();
            assert!(minga_chrome_snapshot_tasks_drawer_row(
                snapshot,
                0,
                &mut drawer_row
            ));
            assert_eq!(
                (
                    text(drawer_row.id),
                    drawer_row.flags,
                    drawer_row.state,
                    drawer_row.approval_offer
                ),
                (b"t-1".to_vec(), 2, 2, 77)
            );
            let mut line = MingaTasksDrawerLine::default();
            assert!(minga_chrome_snapshot_tasks_drawer_row_detail(
                snapshot, 0, 0, &mut line
            ));
            assert_eq!(text(line.text), b"Create a.ex?".to_vec());
            let mut action = MingaTasksDrawerHint::default();
            assert!(minga_chrome_snapshot_tasks_drawer_row_action(
                snapshot,
                0,
                0,
                &mut action
            ));
            assert_eq!(text(action.label), b"Allow".to_vec());
            assert!(!minga_chrome_snapshot_tasks_drawer_empty(
                snapshot,
                &mut empty_list
            ));

            // The review's bytes, including a field that is not UTF-8, come through as sent; the metadata update keeps the nodes.
            let mut review_meta = MingaTaskReview::default();
            assert!(minga_chrome_snapshot_task_review(moved, &mut review_meta));
            assert_eq!(
                (
                    review_meta.window_id,
                    review_meta.offer,
                    review_meta.closed_group_count,
                    review_meta.node_count
                ),
                (5, 2, 1, 1)
            );
            let mut node = MingaTaskReviewNode::default();
            assert!(minga_chrome_snapshot_task_review_node(moved, 0, &mut node));
            assert_eq!(
                (text(node.id), node.kind, node.flags, node.field_count),
                (b"file:a".to_vec(), 5, 1, 1)
            );
            let mut field = MingaTaskReviewField::default();
            assert!(minga_chrome_snapshot_task_review_field(
                moved, 0, 0, &mut field
            ));
            assert_eq!(
                (field.role, field.action, text(field.text)),
                (4, 2, b"lib/a\xCE".to_vec())
            );
            assert!(!minga_chrome_snapshot_same_task_review(moved, snapshot));
            assert!(minga_chrome_snapshot_same_task_review_nodes(
                moved, snapshot
            ));
            assert!(!minga_chrome_snapshot_same_task_review_nodes(
                snapshot, empty
            ));
            assert!(minga_chrome_snapshot_same_task_review_nodes(
                empty,
                ptr::null()
            ));

            for same in [
                minga_chrome_snapshot_same_tasks_drawer,
                minga_chrome_snapshot_same_agent_queue,
                minga_chrome_snapshot_same_agent_help,
                minga_chrome_snapshot_same_surface_layout,
            ] {
                assert!(
                    same(moved, snapshot) && !same(snapshot, empty) && !same(snapshot, ptr::null())
                );
            }

            minga_chrome_snapshot_free(moved);
            minga_chrome_snapshot_free(snapshot);
            minga_chrome_snapshot_free(empty);
        }
    }

    /// `gui_agent_chat` with `sections`, each an id and its payload, as the BEAM lays it out (`docs/GUI_PROTOCOL.md`).
    fn gui_agent_chat_cmd(sections: &[(u8, Vec<u8>)]) -> Vec<u8> {
        let mut out = vec![opcodes::GUI_AGENT_CHAT, sections.len() as u8];
        for (id, payload) in sections {
            out.push(*id);
            write_u16(&mut out, payload.len() as u16);
            out.extend_from_slice(payload);
        }
        out
    }

    fn s16(text: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        write_string16(&mut out, text).unwrap();
        out
    }

    /// A visible chat with every section the conversation snapshot exposes.
    fn every_section_chat(model: &[u8]) -> Vec<u8> {
        let cat = |parts: &[&[u8]]| parts.concat();
        let mut prompt = s16(b"line one\nline two");
        prompt.push(2);
        write_u16(&mut prompt, 1);
        write_u16(&mut prompt, 3);
        prompt.extend_from_slice(&[1, 4]);
        // A visible slash-command completion with one candidate matching two graphemes, then its note.
        let mut completion = vec![1, 1, 0];
        write_u16(&mut completion, 2);
        write_u16(&mut completion, 0xFFFF);
        completion.push(1);
        for field in [&b"clear"[..], b"Clear it", b"/clear", b"", b"Conversation"] {
            completion.extend(s16(field));
        }
        completion.push(2);
        write_u16(&mut completion, 0);
        write_u16(&mut completion, 1);
        completion.extend(s16(b"+3 more"));
        let mut draft = vec![2];
        write_u64(&mut draft, 77);
        // A focused two-step question on its second step, editing the typed answer.
        let mut question = Vec::new();
        write_u64(&mut question, u64::MAX);
        question.extend_from_slice(&[1, 1, 2]);
        question.extend(cat(&[&s16(b"Scope"), &[1], &s16(b"Tests"), &[0]]));
        question.extend(s16(b"Which tests?"));
        question.extend_from_slice(&[1, 1]);
        question.extend(cat(&[&s16(b"Unit"), &s16(b"Fast"), &[1, 1]]));
        question.push(1);
        question.extend(s16(b"only caf\xC3\xA9"));
        question.push(1);
        write_u16(&mut question, 4);
        question.extend(cat(&[&s16(b"Submit"), &s16(b"Queued")]));
        let mut queue = cat(&[&s16(b"session-1"), &s16(b"request-1")]);
        write_u64(&mut queue, 9);
        let lifecycle = cat(&[
            &[2],
            &s16(b"The key was rejected."),
            &[2],
            &s16(b"Set up provider"),
            &s16(b"SPC a p"),
            &s16(b"Agent could not start"),
            &s16(b"Your draft is saved."),
        ]);
        let mut pane_target = Vec::new();
        write_u16(&mut pane_target, 2);
        write_u64(&mut pane_target, 7);
        gui_agent_chat_cmd(&[
            (0x01, vec![1, 5]),
            (0x02, s16(model)),
            (0x03, prompt),
            (0x07, completion),
            (0x04, vec![0]),
            (0x08, s16(b"high")),
            (0x09, vec![1]),
            (0x0A, draft),
            (0x0B, question),
            (0x0C, cat(&[&s16(b"session-1"), &s16(b"request-1")])),
            (0x0D, {
                let mut generation = Vec::new();
                write_u64(&mut generation, 42);
                generation
            }),
            (0x0E, queue),
            (0x0F, lifecycle),
            (
                0x10,
                cat(&[
                    &[2],
                    &s16(b"esc"),
                    &s16(b"send"),
                    &s16(b"tab"),
                    &s16(b"queue"),
                ]),
            ),
            (0x11, cat(&[&s16(b"session-1"), &s16(b"request-0")])),
            (0x12, s16(b"Fix the \xCE\xBB parser")),
            (0x13, cat(&[&s16(b"62k"), &s16(b"60k reported")])),
            (0x14, s16(b"Next request: Sonnet")),
            (0x15, cat(&[&[1], &s16(b"off"), &s16(b"Off")])),
            (0x16, vec![1]),
            (0x17, s16(b"Sonnet 5")),
            (0x18, pane_target),
        ])
    }

    fn keyframe_with(seq: u32, commands: &[u8]) -> Vec<u8> {
        let keyframe = build_valid_keyframe();
        let mut frame = keyframe[4..keyframe.len() - 9].to_vec();
        frame[1..5].copy_from_slice(&seq.to_be_bytes());
        frame.extend_from_slice(commands);
        frame.push(opcodes::COMMIT_FRAME);
        write_u32(&mut frame, seq);
        write_u32(&mut frame, 0);
        frame
    }

    fn delta_with(seq: u32, base: u32, commands: &[u8]) -> Vec<u8> {
        let mut frame = vec![opcodes::BEGIN_FRAME];
        write_u32(&mut frame, seq);
        write_u32(&mut frame, base);
        write_u32(&mut frame, 1);
        frame.extend_from_slice(commands);
        frame.push(opcodes::COMMIT_FRAME);
        write_u32(&mut frame, seq);
        write_u32(&mut frame, 0);
        frame
    }

    /// Chat display text, the stop key hint and the Review shortcut that are not UTF-8 commit and are held as sent, so the shell can show U+FFFD; the core refuses no frame for them. The stop key hint is the last 0x1A in the chat, and the reply chrome the last 0x19 with its clock anchor.
    #[test]
    fn ffi_chat_text_that_is_not_utf8_is_held_as_sent_with_the_stop_key_hint_and_reply_chrome() {
        // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
        unsafe {
            let text = |b: MingaBytes| {
                if b.len == 0 {
                    Vec::new()
                } else {
                    slice::from_raw_parts(b.ptr, b.len).to_vec()
                }
            };
            let bad: &[u8] = b"caf\xC3 \xFF";
            let cat = |parts: &[&[u8]]| parts.concat();
            let mut prompt = s16(bad);
            prompt.push(1);
            write_u16(&mut prompt, 0);
            write_u16(&mut prompt, 0);
            prompt.extend_from_slice(&[0, 1]);
            let mut completion = vec![1, 0, 0];
            write_u16(&mut completion, 0);
            write_u16(&mut completion, 0);
            completion.push(1);
            for field in [bad, bad, b"\xFFid", bad, bad] {
                completion.extend(s16(field));
            }
            completion.push(0);
            completion.extend(s16(bad));
            let chat = gui_agent_chat_cmd(&[
                (0x01, vec![1, 2]),
                (0x02, s16(bad)),
                (0x03, prompt),
                (0x07, completion),
                (0x08, s16(b"\xFFhigh")),
                (0x0C, cat(&[&s16(b"session-1"), &s16(b"request-1")])),
                (0x12, s16(bad)),
                (0x13, cat(&[&s16(bad), &s16(bad)])),
                (0x14, s16(bad)),
                (0x15, cat(&[&[1], &s16(b"\xFFoff"), &s16(bad)])),
                (0x17, s16(bad)),
                (0x1A, s16(b"Esc")),
                (0x1A, s16(b"\xE2\x8C\x98\xFF")),
                (0x19, {
                    let mut reply = 1_800_000_000_000u64.to_be_bytes().to_vec();
                    reply.extend(s16(b"SPC \xFF"));
                    reply
                }),
            ]);
            let handle = minga_core_new();
            let mut status = MingaFeedStatus::default();
            let packet = packet4(&keyframe_with(1, &chat));
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
            let snapshot = minga_core_conversation_snapshot(handle);
            let mut held = MingaAgentChat::default();
            assert!(minga_conversation_snapshot_chat(snapshot, &mut held));
            assert!(held.visible);
            for field in [
                held.model,
                held.prompt,
                held.title,
                held.pending_model_change,
                held.model_pill,
            ] {
                assert_eq!(text(field), bad.to_vec());
            }
            assert_eq!(text(held.thinking_level), b"\xFFhigh".to_vec());
            assert_eq!(text(held.stop_key_hint), b"\xE2\x8C\x98\xFF".to_vec());
            assert_eq!(held.session_started_at_unix_ms, 1_800_000_000_000);
            assert_eq!(text(held.reply_review_key), b"SPC \xFF".to_vec());
            let mut candidate = MingaAgentChatCompletionCandidate::default();
            assert!(minga_conversation_snapshot_chat_completion_candidate(
                snapshot,
                0,
                &mut candidate
            ));
            assert_eq!(
                [
                    text(candidate.name),
                    text(candidate.detail),
                    text(candidate.id),
                    text(candidate.tag),
                    text(candidate.group)
                ],
                [
                    bad.to_vec(),
                    bad.to_vec(),
                    b"\xFFid".to_vec(),
                    bad.to_vec(),
                    bad.to_vec()
                ]
            );
            let mut pair = MingaAgentChatPair::default();
            assert!(minga_conversation_snapshot_chat_context_usage(
                snapshot, &mut pair
            ));
            assert_eq!(
                (text(pair.first), text(pair.second)),
                (bad.to_vec(), bad.to_vec())
            );
            assert!(minga_conversation_snapshot_chat_thinking_option(
                snapshot, 0, &mut pair
            ));
            assert_eq!(
                (text(pair.first), text(pair.second)),
                (b"\xFFoff".to_vec(), bad.to_vec())
            );
            minga_conversation_snapshot_free(snapshot);

            // A chat without 0x1A advertises no Stop shortcut, and one without 0x19 has no clock anchor and no Review shortcut.
            let packet = packet4(&delta_with(
                2,
                1,
                &gui_agent_chat_cmd(&[(0x01, vec![1, 2])]),
            ));
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!(status.frames_rejected, 0);
            let snapshot = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_chat(snapshot, &mut held));
            assert_eq!(held.stop_key_hint.len, 0);
            assert_eq!(held.session_started_at_unix_ms, 0);
            assert_eq!(held.reply_review_key.len, 0);
            assert_eq!(
                (
                    held.focused_entry_id,
                    held.focused_block_index,
                    held.rail_toggle_entry_id,
                    held.rail_toggle_gen,
                    held.scroll_cmd,
                    held.scroll_gen,
                ),
                (0, -1, 0, 0, 0, 0)
            );
            minga_conversation_snapshot_free(snapshot);
            minga_core_free(handle);
        }
    }

    #[test]
    fn ffi_transcript_focus_roundtrip_and_clear() {
        // SAFETY: every pointer is valid for this test.
        unsafe {
            let mut body_entry = Vec::new();
            body_entry.extend_from_slice(&12u32.to_be_bytes());
            body_entry.extend_from_slice(&u32::MAX.to_be_bytes());
            body_entry.extend_from_slice(&0u32.to_be_bytes());
            body_entry.extend_from_slice(&0u32.to_be_bytes());
            body_entry.push(0);
            body_entry.extend_from_slice(&0u32.to_be_bytes());

            let handle = minga_core_new();
            let mut status = MingaFeedStatus::default();
            let chat = gui_agent_chat_cmd(&[(0x01, vec![1, 2]), (0x1B, body_entry)]);
            let packet = packet4(&keyframe_with(1, &chat));
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!((status.frames_committed, status.frames_rejected), (1, 0));
            let snapshot = minga_core_conversation_snapshot(handle);
            let mut held = MingaAgentChat::default();
            assert!(minga_conversation_snapshot_chat(snapshot, &mut held));
            assert_eq!(
                (
                    held.focused_entry_id,
                    held.focused_block_index,
                    held.rail_toggle_entry_id,
                    held.rail_toggle_gen,
                    held.scroll_cmd,
                    held.scroll_gen,
                ),
                (12, -1, 0, 0, 0, 0)
            );
            minga_conversation_snapshot_free(snapshot);

            let mut body_block = Vec::new();
            body_block.extend_from_slice(&42u32.to_be_bytes());
            body_block.extend_from_slice(&2u32.to_be_bytes());
            body_block.extend_from_slice(&17u32.to_be_bytes());
            body_block.extend_from_slice(&3u32.to_be_bytes());
            body_block.push(2);
            body_block.extend_from_slice(&7u32.to_be_bytes());
            let chat = gui_agent_chat_cmd(&[(0x01, vec![1, 2]), (0x1B, body_block)]);
            let packet = packet4(&delta_with(2, 1, &chat));
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!(status.frames_rejected, 0);
            let snapshot = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_chat(snapshot, &mut held));
            assert_eq!(
                (
                    held.focused_entry_id,
                    held.focused_block_index,
                    held.rail_toggle_entry_id,
                    held.rail_toggle_gen,
                    held.scroll_cmd,
                    held.scroll_gen,
                ),
                (42, 2, 17, 3, 2, 7)
            );
            minga_conversation_snapshot_free(snapshot);

            let packet = packet4(&delta_with(
                3,
                2,
                &gui_agent_chat_cmd(&[(0x01, vec![1, 2])]),
            ));
            assert!(minga_core_feed_bytes(
                handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            assert_eq!(status.frames_rejected, 0);
            let snapshot = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_chat(snapshot, &mut held));
            assert_eq!(
                (
                    held.focused_entry_id,
                    held.focused_block_index,
                    held.rail_toggle_entry_id,
                    held.rail_toggle_gen,
                    held.scroll_cmd,
                    held.scroll_gen,
                ),
                (0, -1, 0, 0, 0, 0)
            );
            minga_conversation_snapshot_free(snapshot);
            minga_core_free(handle);
        }
    }

    #[test]
    fn ffi_conversation_snapshot_reads_the_committed_chat() {
        // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
        unsafe {
            let text = |b: MingaBytes| {
                if b.len == 0 {
                    Vec::new()
                } else {
                    slice::from_raw_parts(b.ptr, b.len).to_vec()
                }
            };
            let handle = minga_core_new();
            let empty = minga_core_conversation_snapshot(handle);
            let mut chat = MingaAgentChat::default();
            assert!(minga_conversation_snapshot_chat(empty, &mut chat));
            assert!(!chat.visible && chat.prompt_line_count == 1 && chat.prompt_visible_rows == 1);
            assert!(!minga_conversation_snapshot_chat_completion(
                empty,
                &mut MingaAgentChatCompletion::default()
            ));
            assert!(!minga_conversation_snapshot_chat(ptr::null(), &mut chat));
            assert!(!minga_conversation_snapshot_chat(empty, ptr::null_mut()));
            // A fresh session's hidden chat is the one NULL stands for.
            assert!(minga_conversation_snapshot_same_chat(empty, ptr::null()));

            let mut status = MingaFeedStatus::default();
            let mut feed = |bytes: &[u8]| {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                let mut packet_out = MingaByteBuffer::default();
                while minga_core_take_outbound(handle, &mut packet_out) {
                    minga_core_free_bytes(packet_out);
                }
                (status.frames_committed, status.frames_rejected)
            };

            assert_eq!(
                feed(&keyframe_with(1, &every_section_chat(b"claude-\xCE\xBB"))),
                (1, 0)
            );
            let first = minga_core_conversation_snapshot(handle);
            let chrome = minga_core_chrome_snapshot(handle);
            assert!(minga_conversation_snapshot_chat(first, &mut chat));
            assert!(chat.visible);
            assert_eq!(
                (
                    chat.status,
                    chat.prompt_line_count,
                    chat.prompt_cursor_line,
                    chat.prompt_cursor_col,
                    chat.prompt_vim_mode,
                    chat.prompt_visible_rows,
                    chat.input_focused,
                ),
                (5, 2, 1, 3, 1, 4, true)
            );
            assert_eq!(
                (
                    chat.draft_attachment_count,
                    chat.draft_attachment_offer,
                    chat.prompt_presentation,
                    chat.composer_hint_count,
                    chat.thinking_option_count,
                    chat.pane_label,
                ),
                (2, 77, 42, 2, 1, 2)
            );
            assert_eq!(
                [
                    text(chat.model),
                    text(chat.thinking_level),
                    text(chat.prompt),
                    text(chat.title),
                    text(chat.pending_model_change),
                    text(chat.model_pill),
                ],
                [
                    b"claude-\xCE\xBB".to_vec(),
                    b"high".to_vec(),
                    b"line one\nline two".to_vec(),
                    b"Fix the \xCE\xBB parser".to_vec(),
                    b"Next request: Sonnet".to_vec(),
                    b"Sonnet 5".to_vec(),
                ]
            );

            let mut completion = MingaAgentChatCompletion::default();
            assert!(minga_conversation_snapshot_chat_completion(
                first,
                &mut completion
            ));
            assert_eq!(
                (
                    completion.kind,
                    completion.selected,
                    completion.anchor_line,
                    completion.anchor_col,
                    completion.candidate_count,
                    text(completion.note)
                ),
                (1, 0, 2, 0xFFFF, 1, b"+3 more".to_vec())
            );
            let mut candidate = MingaAgentChatCompletionCandidate::default();
            assert!(minga_conversation_snapshot_chat_completion_candidate(
                first,
                0,
                &mut candidate
            ));
            assert_eq!(
                [
                    text(candidate.name),
                    text(candidate.detail),
                    text(candidate.id),
                    text(candidate.tag),
                    text(candidate.group)
                ],
                [
                    b"clear".to_vec(),
                    b"Clear it".to_vec(),
                    b"/clear".to_vec(),
                    Vec::new(),
                    b"Conversation".to_vec()
                ]
            );
            assert_eq!(
                slice::from_raw_parts(candidate.matches, candidate.match_count),
                &[0, 1]
            );
            assert!(!minga_conversation_snapshot_chat_completion_candidate(
                first,
                1,
                &mut candidate
            ));

            let mut question = MingaAgentQuestion::default();
            assert!(minga_conversation_snapshot_chat_question(
                first,
                &mut question
            ));
            assert_eq!(
                (
                    question.offer,
                    question.focused,
                    question.step,
                    question.step_count,
                    question.multi_select,
                    question.option_count,
                    question.highlight,
                    question.editing,
                    question.cursor
                ),
                (u64::MAX, true, 1, 2, true, 1, 1, true, 4)
            );
            assert_eq!(
                [
                    text(question.prompt),
                    text(question.typed),
                    text(question.submit_label),
                    text(question.queue_note)
                ],
                [
                    b"Which tests?".to_vec(),
                    b"only caf\xC3\xA9".to_vec(),
                    b"Submit".to_vec(),
                    b"Queued".to_vec()
                ]
            );
            let mut step = MingaAgentQuestionStep::default();
            assert!(minga_conversation_snapshot_chat_question_step(
                first, 1, &mut step
            ));
            assert_eq!(
                (text(step.header), step.answered),
                (b"Tests".to_vec(), false)
            );
            assert!(!minga_conversation_snapshot_chat_question_step(
                first, 2, &mut step
            ));
            let mut option = MingaAgentQuestionOption::default();
            assert!(minga_conversation_snapshot_chat_question_option(
                first,
                0,
                &mut option
            ));
            assert_eq!(
                (
                    text(option.label),
                    text(option.description),
                    option.recommended,
                    option.checked
                ),
                (b"Unit".to_vec(), b"Fast".to_vec(), true, true)
            );

            let mut target = MingaAgentTurnTarget::default();
            let mut targets = Vec::new();
            for read in [
                minga_conversation_snapshot_chat_stop_target,
                minga_conversation_snapshot_chat_continue_target,
                minga_conversation_snapshot_chat_queue_target,
            ] {
                assert!(read(first, &mut target));
                targets.push((
                    text(target.session_id),
                    text(target.request_id),
                    target.sequence,
                ));
            }
            assert_eq!(
                targets,
                vec![
                    (b"session-1".to_vec(), b"request-1".to_vec(), 0),
                    (b"session-1".to_vec(), b"request-0".to_vec(), 0),
                    (b"session-1".to_vec(), b"request-1".to_vec(), 9),
                ]
            );

            let mut lifecycle = MingaAgentChatLifecycle::default();
            assert!(minga_conversation_snapshot_chat_lifecycle(
                first,
                &mut lifecycle
            ));
            assert_eq!(
                (lifecycle.kind, lifecycle.remedy, text(lifecycle.reason)),
                (2, 2, b"The key was rejected.".to_vec())
            );
            assert_eq!(
                [
                    text(lifecycle.action_label),
                    text(lifecycle.key_hint),
                    text(lifecycle.headline),
                    text(lifecycle.note)
                ],
                [
                    b"Set up provider".to_vec(),
                    b"SPC a p".to_vec(),
                    b"Agent could not start".to_vec(),
                    b"Your draft is saved.".to_vec()
                ]
            );

            let mut pair = MingaAgentChatPair::default();
            let mut hints = Vec::new();
            for index in 0..2 {
                assert!(minga_conversation_snapshot_chat_composer_hint(
                    first, index, &mut pair
                ));
                hints.push((text(pair.first), text(pair.second)));
            }
            assert_eq!(
                hints,
                vec![
                    (b"esc".to_vec(), b"send".to_vec()),
                    (b"tab".to_vec(), b"queue".to_vec())
                ]
            );
            assert!(!minga_conversation_snapshot_chat_composer_hint(
                first, 2, &mut pair
            ));
            assert!(minga_conversation_snapshot_chat_thinking_option(
                first, 0, &mut pair
            ));
            assert_eq!(
                (text(pair.first), text(pair.second)),
                (b"off".to_vec(), b"Off".to_vec())
            );
            assert!(minga_conversation_snapshot_chat_context_usage(
                first, &mut pair
            ));
            assert_eq!(
                (text(pair.first), text(pair.second)),
                (b"62k".to_vec(), b"60k reported".to_vec())
            );

            // The pane target is the chrome's, from the same command.
            let mut pane = MingaAgentPaneTarget::default();
            assert!(minga_chrome_snapshot_agent_pane_target(chrome, &mut pane));
            assert_eq!((pane.window_id, pane.generation), (2, 7));

            assert!(minga_conversation_snapshot_same_chat(first, first));
            assert!(!minga_conversation_snapshot_same_chat(first, empty));
            assert!(!minga_conversation_snapshot_same_chat(first, ptr::null()));
            assert!(!minga_conversation_snapshot_same_chat(ptr::null(), first));

            // A delta that sends no chat keeps the very chat.
            assert_eq!(feed(&delta_with(2, 1, &[])), (1, 0));
            let kept = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_same_chat(kept, first));

            // A keyframe that sends no chat keeps it too, as macOS kept it.
            assert_eq!(feed(&keyframe_with(3, &[])), (1, 0));
            let after_keyframe = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_same_chat(after_keyframe, first));

            // A chat sent again, even unchanged, is a new one.
            assert_eq!(
                feed(&delta_with(4, 3, &every_section_chat(b"claude-\xCE\xBB"))),
                (1, 0)
            );
            let resent = minga_core_conversation_snapshot(handle);
            assert!(!minga_conversation_snapshot_same_chat(
                resent,
                after_keyframe
            ));

            // A frame the core rejects changes no chat.
            assert_eq!(
                feed(&delta_with(9, 1, &every_section_chat(b"rejected"))),
                (0, 1)
            );
            let after_rejection = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_same_chat(
                after_rejection,
                resent
            ));

            // A hidden chat is a new chat with every field at its default, and no pane target.
            assert_eq!(feed(&delta_with(5, 4, &gui_agent_chat_cmd(&[]))), (1, 0));
            let hidden = minga_core_conversation_snapshot(handle);
            let hidden_chrome = minga_core_chrome_snapshot(handle);
            assert!(!minga_conversation_snapshot_same_chat(hidden, resent));
            assert!(minga_conversation_snapshot_same_chat(hidden, ptr::null()));
            assert!(minga_conversation_snapshot_chat(hidden, &mut chat));
            assert!(!chat.visible && chat.model.len == 0 && chat.composer_hint_count == 0);
            assert!(!minga_conversation_snapshot_chat_question(
                hidden,
                &mut question
            ));
            assert!(!minga_chrome_snapshot_agent_pane_target(
                hidden_chrome,
                &mut pane
            ));

            // Snapshots outlive the session and keep what they held.
            minga_core_free(handle);
            assert!(minga_conversation_snapshot_chat(first, &mut chat));
            assert_eq!(text(chat.model), b"claude-\xCE\xBB".to_vec());

            for snapshot in [
                empty,
                first,
                kept,
                after_keyframe,
                resent,
                after_rejection,
                hidden,
            ] {
                minga_conversation_snapshot_free(snapshot);
            }
            minga_conversation_snapshot_free(ptr::null_mut());
            minga_chrome_snapshot_free(chrome);
            minga_chrome_snapshot_free(hidden_chrome);
        }
    }

    /// A visible chat whose only optional section is a one-step question card asking `prompt`.
    fn question_chat(prompt: &[u8]) -> Vec<u8> {
        let mut question = Vec::new();
        write_u64(&mut question, 90_000_000_001);
        question.extend_from_slice(&[0, 0, 1]);
        question.extend(s16(b"Question"));
        question.push(0);
        question.extend(s16(prompt));
        question.extend_from_slice(&[0, 1]);
        question.extend(s16(b"Use it"));
        question.extend(s16(b"The full explanation"));
        question.extend_from_slice(&[1, 0, 0]);
        question.extend(s16(b""));
        question.push(0);
        write_u16(&mut question, 0);
        question.extend(s16(b""));
        question.extend(s16(b""));
        let mut prompt_section = s16(b"Keep this draft");
        prompt_section.push(1);
        write_u16(&mut prompt_section, 0);
        write_u16(&mut prompt_section, 0);
        prompt_section.extend_from_slice(&[0, 1]);
        gui_agent_chat_cmd(&[
            (0x01, vec![1, 0]),
            (0x02, s16(b"")),
            (0x03, prompt_section),
            (0x0B, question),
        ])
    }

    #[test]
    fn ffi_conversation_snapshot_holds_a_question_prompt_at_exactly_the_limit() {
        // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
        unsafe {
            let handle = minga_core_new();
            let mut status = MingaFeedStatus::default();
            let mut feed = |bytes: &[u8]| {
                let packet = packet4(bytes);
                assert!(minga_core_feed_bytes(
                    handle,
                    packet.as_ptr(),
                    packet.len(),
                    &mut status
                ));
                let mut packet_out = MingaByteBuffer::default();
                while minga_core_take_outbound(handle, &mut packet_out) {
                    minga_core_free_bytes(packet_out);
                }
                (status.frames_committed, status.frames_rejected)
            };
            // 2,048 two-byte scalars: the largest prompt the BEAM sends, 4,096 UTF-8 bytes.
            let maximal = "\u{E9}".repeat(2_048);
            assert_eq!(maximal.len(), 4_096);
            assert_eq!(
                feed(&keyframe_with(1, &question_chat(maximal.as_bytes()))),
                (1, 0)
            );
            let accepted = minga_core_conversation_snapshot(handle);
            let mut question = MingaAgentQuestion::default();
            assert!(minga_conversation_snapshot_chat_question(
                accepted,
                &mut question
            ));
            assert_eq!(question.offer, 90_000_000_001);
            assert_eq!(
                slice::from_raw_parts(question.prompt.ptr, question.prompt.len),
                maximal.as_bytes()
            );

            // One byte more is refused, and the committed card stays.
            let over = format!("{maximal}a");
            assert_eq!(over.len(), 4_097);
            assert_eq!(
                feed(&delta_with(2, 1, &question_chat(over.as_bytes()))),
                (0, 1)
            );
            let after_refusal = minga_core_conversation_snapshot(handle);
            assert!(minga_conversation_snapshot_same_chat(
                after_refusal,
                accepted
            ));

            minga_conversation_snapshot_free(after_refusal);
            minga_conversation_snapshot_free(accepted);
            minga_core_free(handle);
        }
    }

    mod transcript;
}

#[cfg(test)]
mod settle_tests {
    use super::tests::{
        begin_frame, commit_frame, full_theme_cmd, gui_window_content_cmd, packet4, set_title_cmd,
    };
    use super::*;
    use crate::state::{SettleStep, SettledStatus, Settlement};
    use minga_frontend_core::{Effect, QuitPhase};
    use minga_wire::MAX_PACKET_BYTES;
    use minga_wire::generated::enums::FrameRejectionReason;
    use minga_wire::generated::opcodes;

    // --- The shared commit authority: the core settles every frame alone ---

    fn keyframe(frame_seq: u32, generation: u32) -> Vec<u8> {
        let mut kf = Vec::new();
        kf.extend(begin_frame(frame_seq, 0, generation));
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
        kf.extend(commit_frame(frame_seq, 0));
        kf
    }

    fn deliveries(payload: &[u8]) -> Vec<minga_model::connection::Delivery> {
        let mut framer = PacketAssembler::default();
        framer.push(&packet4(payload));
        framer
            .next_packet_deliveries()
            .unwrap()
            .expect("a whole packet")
    }

    fn settle(core: &mut MingaCore) -> Settlement {
        loop {
            match core.settle_step() {
                SettleStep::Settled(settlement) => return settlement,
                SettleStep::OutOfBand => continue,
                SettleStep::Exhausted => panic!("no frame to settle"),
            }
        }
    }

    #[test]
    fn a_frame_the_core_accepts_commits_and_is_acknowledged_once() {
        let mut core = MingaCore::new();
        core.receive(deliveries(&keyframe(1, 1)));
        let settled = settle(&mut core);
        assert_eq!(settled.status, SettledStatus::Applied);
        assert_eq!(core.settle_step(), SettleStep::Exhausted);
        assert_eq!(
            core.take_outbound(),
            Some(packet4(&[opcodes::FRAME_APPLIED, 0, 0, 0, 1, 0, 0, 0, 1]))
        );
        assert!(core.take_outbound().is_none());
    }

    #[test]
    fn a_settlement_carries_the_input_seq_its_commit_echoed() {
        let mut core = MingaCore::new();
        let mut kf = begin_frame(1, 0, 1);
        kf.extend(full_theme_cmd());
        kf.extend(gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]));
        kf.extend(commit_frame(1, 42));
        // A frame the framer could not read has no commit the core read, so no input_seq.
        let mut broken = begin_frame(2, 1, 1);
        broken.push(0xFF);
        kf.extend(broken);
        core.receive(deliveries(&kf));
        let applied = settle(&mut core);
        assert_eq!(applied.status, SettledStatus::Applied);
        assert_eq!(applied.input_seq, 42);
        let failed = settle(&mut core);
        assert_eq!(failed.frame_seq, 2);
        assert!(matches!(
            failed.status,
            SettledStatus::Rejected { reason, disposition: 1 } if reason == FrameRejectionReason::DecodeFailure.to_wire()
        ));
        assert_eq!(failed.input_seq, 0);
        assert_eq!(core.settle_step(), SettleStep::Exhausted);
    }

    #[test]
    fn an_identity_rejection_is_the_cores_alone() {
        let mut core = MingaCore::new();
        core.receive(deliveries(&keyframe(1, 1)));
        settle(&mut core);
        let mut delta = Vec::new();
        delta.extend(begin_frame(2, 99, 1));
        delta.extend(commit_frame(2, 0));
        core.receive(deliveries(&delta));
        let settled = settle(&mut core);
        assert!(matches!(
            settled.status,
            SettledStatus::Rejected { reason, .. } if reason == FrameRejectionReason::BaseSequenceMismatch.to_wire()
        ));
    }

    #[test]
    fn commands_outside_a_transaction_queue_effects_and_no_status() {
        let mut core = MingaCore::new();
        let mut packet = set_title_cmd(b"notes.md");
        packet.extend(commit_frame(7, 0));
        core.receive(deliveries(&packet));
        assert_eq!(core.settle_step(), SettleStep::OutOfBand);
        assert_eq!(core.settle_step(), SettleStep::Exhausted);
        assert!(
            core.take_outbound().is_none(),
            "a stray commit_frame is not answered"
        );
        assert!(matches!(core.take_effect(), Some(Effect::Title(title)) if title == "notes.md"));
    }

    #[test]
    fn a_truncated_frame_is_settled_before_the_frame_that_truncated_it() {
        let mut core = MingaCore::new();
        let mut packet = begin_frame(1, 0, 1);
        packet.extend(keyframe(2, 1));
        core.receive(deliveries(&packet));
        let truncated = settle(&mut core);
        assert!(matches!(
            truncated.status,
            SettledStatus::Rejected { reason, .. } if reason == FrameRejectionReason::Truncation.to_wire()
        ));
        let applied = settle(&mut core);
        assert_eq!(applied.status, SettledStatus::Applied);
    }

    #[test]
    fn a_review_delta_missing_its_retained_document_is_a_targeted_window_ref_miss() {
        let mut core = MingaCore::new();
        core.receive(deliveries(&keyframe(1, 1)));
        assert_eq!(settle(&mut core).status, SettledStatus::Applied);
        core.take_outbound();

        // gui_task_review for window 7 offering on a document the frontend never retained.
        let mut body = Vec::new();
        body.extend(7u16.to_be_bytes());
        body.extend(1u64.to_be_bytes());
        body.extend(50u64.to_be_bytes());
        body.extend(0u32.to_be_bytes());
        body.extend(0u32.to_be_bytes());
        body.push(0);
        body.extend(0u32.to_be_bytes());
        let mut review = vec![opcodes::GUI_TASK_REVIEW];
        review.extend((body.len() as u32).to_be_bytes());
        review.extend(body);
        let mut delta = begin_frame(2, 1, 1);
        delta.extend(review);
        delta.extend(commit_frame(2, 0));
        core.receive(deliveries(&delta));

        let settled = settle(&mut core);
        assert_eq!(settled.status, SettledStatus::RefMiss { window_id: 7 });
        let status = core.take_outbound().expect("the miss is answered");
        assert_eq!(status[4], opcodes::WINDOW_REF_MISS);
        assert!(core.take_outbound().is_none());
    }

    #[test]
    fn a_transaction_over_the_resource_limits_is_dropped_by_the_framer_and_refused_terminally() {
        let limits = weight::TransactionLimits {
            commands: 2,
            ..weight::TransactionLimits::DEFAULT
        };
        let mut framer = PacketAssembler::with_limits(MAX_PACKET_BYTES, limits);
        let mut core = MingaCore::new();
        // The transaction outgrows the limit in its first packet; its commit comes in the next.
        let mut a = begin_frame(1, 0, 1);
        for _ in 0..3 {
            a.extend(full_theme_cmd());
        }
        framer.push(&packet4(&a));
        let packet = framer.next_packet().unwrap().unwrap();
        assert_eq!(packet.over_budget, vec![(1, 1)]);
        core.receive_packet(packet.deliveries, packet.over_budget);
        let refused = settle(&mut core);
        assert_eq!(
            refused.status,
            SettledStatus::Rejected {
                reason: FrameRejectionReason::ResourcePolicy.to_wire(),
                disposition: 4,
            }
        );
        assert_eq!(
            core.take_outbound().map(|p| p[4]),
            Some(opcodes::FRAME_REJECTED)
        );

        let mut b = commit_frame(1, 0);
        b.extend(keyframe(2, 1));
        framer.push(&packet4(&b));
        core.receive(framer.next_packet_deliveries().unwrap().unwrap());
        let applied = settle(&mut core);
        assert_eq!(applied.status, SettledStatus::Applied);
        assert!(core.take_outbound().is_some());
        assert!(
            core.take_outbound().is_none(),
            "the abandoned frame is answered once"
        );
    }

    #[test]
    fn a_resource_refusal_waiting_when_the_connection_is_replaced_does_not_reach_the_new_one() {
        let limits = weight::TransactionLimits {
            commands: 2,
            ..weight::TransactionLimits::DEFAULT
        };
        let mut framer = PacketAssembler::with_limits(MAX_PACKET_BYTES, limits);
        let mut core = MingaCore::new();
        let mut a = begin_frame(1, 0, 1);
        for _ in 0..3 {
            a.extend(full_theme_cmd());
        }
        framer.push(&packet4(&a));
        let packet = framer.next_packet().unwrap().unwrap();
        assert_eq!(packet.over_budget, vec![(1, 1)]);
        core.receive_packet(packet.deliveries, packet.over_budget);
        // Replaced before the over-limit frame settled.
        core.replace_connection();

        // The new connection reuses the identity, and its frame fails to decode.
        let mut fresh = PacketAssembler::new(MAX_PACKET_BYTES);
        let mut b = begin_frame(1, 0, 1);
        b.push(0xFF);
        fresh.push(&packet4(&b));
        let packet = fresh.next_packet().unwrap().unwrap();
        assert!(packet.over_budget.is_empty());
        core.receive_packet(packet.deliveries, packet.over_budget);
        let refused = settle(&mut core);
        assert_eq!(
            refused.status,
            SettledStatus::Rejected {
                reason: FrameRejectionReason::DecodeFailure.to_wire(),
                disposition: 1,
            }
        );
        assert!(!core.has_pending());
    }

    /// Settles the frame and returns its status; `framer` must have been fed the packets already.
    fn settle_framed(framer: &mut PacketAssembler, core: &mut MingaCore) -> Vec<(u32, u32)> {
        let mut over = Vec::new();
        while let Some(packet) = framer.next_packet().unwrap() {
            over.extend(packet.over_budget.iter().copied());
            core.receive_packet(packet.deliveries, packet.over_budget);
        }
        over
    }

    #[test]
    fn structural_weight_counts_rows_spans_and_locators_as_swifts_decoder_does() {
        let content = gui_window_content_cmd(1, 0, 0, &[(1, 0, b"a"), (2, 1, b"b")]);
        let (command, _) = minga_wire::decode_command(&content, 0).unwrap();
        let weight = weight::StructuralWeight::of(&command);
        assert_eq!(
            weight,
            weight::StructuralWeight {
                rows: 2,
                spans: 1,
                overlays: 0,
                splice_entries: 0,
                locator_entries: 2,
            }
        );
    }

    #[test]
    fn rows_over_the_structural_limit_across_packets_are_refused_terminally() {
        // Rows are the only bound this transaction can reach: two commands, a few bytes of text.
        let frame = |rows_limit: usize| {
            let limits = weight::TransactionLimits {
                structural: weight::StructuralWeight {
                    rows: rows_limit,
                    ..weight::StructuralWeight::STAGING
                },
                ..weight::TransactionLimits::DEFAULT
            };
            let mut framer = PacketAssembler::with_limits(MAX_PACKET_BYTES, limits);
            let mut core = MingaCore::new();
            let mut a = begin_frame(1, 0, 1);
            a.extend(full_theme_cmd());
            a.extend(gui_window_content_cmd(
                1,
                0,
                0,
                &[(1, 0, b"a"), (2, 1, b"b")],
            ));
            framer.push(&packet4(&a));
            let mut b = gui_window_content_cmd(2, 0, 0, &[(3, 0, b"c"), (4, 1, b"d")]);
            b.extend(commit_frame(1, 0));
            framer.push(&packet4(&b));
            let over = settle_framed(&mut framer, &mut core);
            let settled = settle(&mut core);
            (over, settled.status)
        };

        // Exactly at the limit, the frame is kept and decided on its content.
        let (over, status) = frame(4);
        assert!(over.is_empty());
        assert_ne!(
            status,
            SettledStatus::Rejected {
                reason: FrameRejectionReason::ResourcePolicy.to_wire(),
                disposition: 4,
            }
        );
        // One row over, the second packet's rows are never retained and the frame is refused terminally.
        let (over, status) = frame(3);
        assert_eq!(over, vec![(1, 1)]);
        assert_eq!(
            status,
            SettledStatus::Rejected {
                reason: FrameRejectionReason::ResourcePolicy.to_wire(),
                disposition: 4,
            }
        );
    }

    #[test]
    fn a_transaction_over_the_advertised_frame_bytes_is_refused_before_its_next_command_is_decoded()
    {
        let mut a = begin_frame(1, 0, 1);
        a.extend(full_theme_cmd());
        let mut b = gui_window_content_cmd(1, 0, 0, &[(1, 0, b"hello")]);
        b.extend(commit_frame(1, 0));
        let frame_bytes = a.len() + b.len();
        let run = |wire_bytes: usize| {
            let limits = weight::TransactionLimits {
                wire_bytes,
                ..weight::TransactionLimits::DEFAULT
            };
            let mut framer = PacketAssembler::with_limits(MAX_PACKET_BYTES, limits);
            let mut core = MingaCore::new();
            framer.push(&packet4(&a));
            framer.push(&packet4(&b));
            let over = settle_framed(&mut framer, &mut core);
            (over, settle(&mut core).status)
        };
        // The BEAM sends a frame whose bytes are at most the limit, so one exactly at it applies.
        assert_eq!(run(frame_bytes), (vec![], SettledStatus::Applied));
        let (over, status) = run(frame_bytes - 1);
        assert_eq!(over, vec![(1, 1)]);
        assert_eq!(
            status,
            SettledStatus::Rejected {
                reason: FrameRejectionReason::ResourcePolicy.to_wire(),
                disposition: 4,
            }
        );
    }

    #[test]
    fn replacing_the_connection_forgets_frames_but_keeps_the_quit_handshake() {
        let mut core = MingaCore::new();
        core.receive(deliveries(&keyframe(1, 1)));
        settle(&mut core);
        let request = core.quit().begin(false).send_request.unwrap();
        core.receive(deliveries(&set_title_cmd(b"pending")));
        core.replace_connection();
        assert!(core.committed().identity().is_none());
        assert!(!core.has_pending());
        assert!(core.take_outbound().is_none());
        assert!(core.take_effect().is_none());
        assert_eq!(core.quit().phase(), QuitPhase::Awaiting(request));
    }

    #[test]
    fn the_framer_reports_the_transaction_it_holds_open_until_its_commit() {
        let mut framer = PacketAssembler::default();
        assert_eq!(framer.open_transaction(), None);
        let mut a = begin_frame(3, 0, 2);
        a.extend(full_theme_cmd());
        framer.push(&packet4(&a));
        framer.next_packet().unwrap().unwrap();
        assert_eq!(framer.open_transaction(), Some((2, 3)));
        framer.push(&packet4(&commit_frame(3, 0)));
        framer.next_packet().unwrap().unwrap();
        assert_eq!(framer.open_transaction(), None);
    }

    #[test]
    fn the_framer_refuses_a_packet_over_its_limit() {
        let mut framer = PacketAssembler::new(8);
        framer.push(&packet4(&[0; 9]));
        assert_eq!(
            framer.next_packet().unwrap_err(),
            StreamError::PacketTooLarge(9)
        );
        framer.push(&packet4(&[opcodes::COMMIT_FRAME]));
        let packet = framer.next_packet().unwrap().unwrap();
        assert_eq!(framer.payload(packet.payload), &[opcodes::COMMIT_FRAME]);
    }
}
