//! The composition lifecycle over every signal order the input methods use. Each test ends by routing its commit through `keys::commit`.

use super::{CommitAs, Composition, Step, route};
use crate::shell::keys::{Commit, CommitOwner};

const A: CommitOwner = CommitOwner::Document {
    window_id: Some(1),
    presentation_id: Some(9),
};
const B: CommitOwner = CommitOwner::Document {
    window_id: Some(2),
    presentation_id: Some(9),
};

fn document(text: &str) -> Option<Commit> {
    Some(Commit::Document {
        window_id: 1,
        presentation_id: 9,
        text: text.to_string(),
    })
}

/// A key press in `owner` that needs no cancel.
fn press(composition: &mut Composition, owner: CommitOwner) {
    assert_eq!(composition.key_pressed(owner), Step::Continue);
}

fn changed(composition: &mut Composition, text: &str) {
    assert_eq!(
        composition.preedit_changed(text, text.chars().count(), A),
        Step::Continue
    );
}

fn commit(composition: &mut Composition, text: &str, owner: CommitOwner) -> Option<Commit> {
    let commit = composition.committed(owner);
    assert_eq!(
        composition,
        &Composition::default(),
        "a commit always finishes idle"
    );
    route(text, commit, owner)
}

#[test]
fn a_dead_key_from_the_simple_input_method_commits_to_the_document() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "´");
    press(&mut c, A);
    // The simple input method's order inside the second key's filtering.
    changed(&mut c, "");
    c.preedit_ended();
    assert_eq!(commit(&mut c, "é", A), document("é"));
}

#[test]
fn a_compose_sequence_commits_to_the_document() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "⎄");
    press(&mut c, A);
    changed(&mut c, "⎄'");
    press(&mut c, A);
    changed(&mut c, "");
    c.preedit_ended();
    assert_eq!(commit(&mut c, "é", A), document("é"));
}

#[test]
fn a_ctrl_shift_u_code_commits_to_the_document_on_a_key_or_on_the_release() {
    for on_release in [false, true] {
        let mut c = Composition::default();
        press(&mut c, A);
        changed(&mut c, "u");
        for typed in ["ue", "ue9"] {
            press(&mut c, A);
            changed(&mut c, typed);
        }
        if !on_release {
            // Space or Return ends the code; on the release no key press comes first.
            press(&mut c, A);
        }
        changed(&mut c, "");
        c.preedit_ended();
        assert_eq!(
            commit(&mut c, "é", A),
            document("é"),
            "on release: {on_release}"
        );
    }
}

#[test]
fn every_order_of_clear_end_and_commit_after_a_preedit_commits_to_the_document() {
    // 0 clears the preedit, 1 ends it, 2 commits.
    let orders = [
        [0, 1, 2],
        [0, 2, 1],
        [1, 0, 2],
        [1, 2, 0],
        [2, 0, 1],
        [2, 1, 0],
    ];
    for order in orders {
        let mut c = Composition::default();
        press(&mut c, A);
        changed(&mut c, "ねこ");
        let mut routed = None;
        for step in order {
            match step {
                0 => changed(&mut c, ""),
                1 => c.preedit_ended(),
                _ => routed = route("猫", c.committed(A), A),
            }
        }
        assert_eq!(routed, document("猫"), "order {order:?}");
        assert_eq!(c.preedit(), None);
    }
}

#[test]
fn continuous_input_keeps_composing_after_a_commit_in_the_same_key() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ねこ");
    press(&mut c, A);
    assert_eq!(commit(&mut c, "猫", A), document("猫"));
    changed(&mut c, "ね");
    assert_eq!(commit(&mut c, "ね", A), document("ね"));
}

#[test]
fn a_dead_key_cancelled_with_escape_leaves_the_next_key_typed() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "´");
    press(&mut c, A);
    changed(&mut c, "");
    c.preedit_ended();
    press(&mut c, A);
    assert_eq!(commit(&mut c, "j", A), Some(Commit::Keys(vec!['j'])));
}

#[test]
fn an_ibus_hide_before_commit_across_dispatches_commits_to_the_document() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ねこ");
    c.preedit_ended();
    assert_eq!(commit(&mut c, "猫", A), document("猫"));
}

#[test]
fn a_key_between_an_ibus_preedit_end_and_its_commit_degrades_to_typed() {
    // The accepted race: a late commit after the next key press is typed, never the other way round.
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ねこ");
    c.preedit_ended();
    press(&mut c, A);
    assert_eq!(c.committed(A), CommitAs::Typed);
}

#[test]
fn plain_typing_is_keys_or_ordered_text() {
    let mut c = Composition::default();
    press(&mut c, A);
    assert_eq!(commit(&mut c, "a", A), Some(Commit::Keys(vec!['a'])));
    press(&mut c, A);
    assert_eq!(commit(&mut c, "ab", A), Some(Commit::Ordered("ab".into())));
}

#[test]
fn a_target_change_cancels_the_composition_and_ignores_what_the_reset_emits() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ね");
    assert!(c.target_changed(B));
    c.cancel();
    assert_eq!(c.preedit(), None);
    // What the input method emits while it is reset.
    assert_eq!(c.preedit_changed("", 0, B), Step::Continue);
    c.preedit_ended();
    assert_eq!(route("ね", c.committed(B), B), None);
    press(&mut c, B);
    assert_eq!(commit(&mut c, "a", B), Some(Commit::Keys(vec!['a'])));
}

#[test]
fn a_key_press_in_another_target_needs_a_cancel_first() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ね");
    assert_eq!(c.key_pressed(B), Step::NeedsCancel);
    c.cancel();
    press(&mut c, B);
    assert_eq!(c.preedit_changed("か", 1, B), Step::Continue);
    assert_eq!(c.preedit_changed("かな", 2, A), Step::NeedsCancel);
}

#[test]
fn a_commit_for_a_target_that_is_gone_is_dropped() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ねこ");
    assert_eq!(commit(&mut c, "猫", B), None);
}

#[test]
fn an_ended_composition_needs_no_cancel_but_drops_a_late_commit_in_another_target() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ねこ");
    c.preedit_ended();
    assert!(!c.target_changed(B));
    assert_eq!(commit(&mut c, "猫", B), None);
}

#[test]
fn losing_focus_ends_the_composition_and_its_commit_still_lands() {
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ねこ");
    c.focus_lost();
    assert_eq!(c.preedit(), None);
    assert_eq!(commit(&mut c, "猫", A), document("猫"));

    press(&mut c, A);
    changed(&mut c, "ねこ");
    c.focus_lost();
    press(&mut c, A);
    assert_eq!(commit(&mut c, "a", A), Some(Commit::Keys(vec!['a'])));
}

#[test]
fn the_preedit_cursor_is_counted_in_characters() {
    let mut c = Composition::default();
    press(&mut c, A);
    assert_eq!(c.preedit_changed("ねこ", 1, A), Step::Continue);
    assert_eq!(c.preedit().map(|p| p.cursor), Some("ね".len()));
    assert_eq!(c.preedit_changed("ねこ", 7, A), Step::Continue);
    assert_eq!(c.preedit().map(|p| p.cursor), Some("ねこ".len()));
}

#[test]
fn a_new_presentation_of_the_same_window_is_a_different_target() {
    // The whole owner is compared, so a frame that replaces window 1's presentation cancels a composition started in the old one.
    let a_again = CommitOwner::Document {
        window_id: Some(1),
        presentation_id: Some(10),
    };
    let mut c = Composition::default();
    press(&mut c, A);
    changed(&mut c, "ね");
    assert!(c.target_changed(a_again));
    assert_eq!(c.key_pressed(a_again), Step::NeedsCancel);

    let mut ended = Composition::default();
    press(&mut ended, A);
    changed(&mut ended, "ねこ");
    ended.preedit_ended();
    assert_eq!(commit(&mut ended, "猫", a_again), None);
}
