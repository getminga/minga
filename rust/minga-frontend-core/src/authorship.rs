//! Who wrote which lines: the authored regions of `gui_gutter` (sections 0x06 to 0x08 and the unit labels), resolved into the strands the gutter draws.
//!
//! This ports the macOS model (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolTypes.swift`, `GutterAuthorship`): regions sorted by first line, each with the largest last line so far, so the strand on a line is a binary search away; and a snapshot, retain or patch applied against the previous committed set exactly as `docs/GUI_PROTOCOL.md` ("gui_gutter", authorship) says.

use std::collections::{HashMap, HashSet};

use minga_wire::generated::messages::{GuiGutter, GutterAuthoredLabel, GutterAuthoredRegion};

/// What an authored region stands for (`role:u8`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum AuthorRole {
    /// Minga's text waiting for review.
    Pending = 0,
    /// A deletion Minga made, anchored on one line.
    Deletion = 1,
    /// Minga's text the user kept.
    Kept = 2,
    /// The user's own uncommitted change.
    You = 3,
    /// A line both changed.
    Shared = 4,
}

impl AuthorRole {
    pub fn from_wire(role: u8) -> Option<AuthorRole> {
        Some(match role {
            0 => AuthorRole::Pending,
            1 => AuthorRole::Deletion,
            2 => AuthorRole::Kept,
            3 => AuthorRole::You,
            4 => AuthorRole::Shared,
            _ => return None,
        })
    }
}

/// One authored region; lines are inclusive and zero-based, the column a source byte offset.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct AuthoredRegion {
    pub role: AuthorRole,
    pub unit: u64,
    pub first_line: u32,
    pub first_column: u32,
    pub last_line: u32,
}

impl AuthoredRegion {
    pub fn from_wire(region: &GutterAuthoredRegion) -> Option<AuthoredRegion> {
        let role = AuthorRole::from_wire(region.role)?;
        if region.first_line > region.last_line {
            return None;
        }
        let expects_zero_unit = matches!(
            role,
            AuthorRole::Kept | AuthorRole::You | AuthorRole::Shared
        );
        if expects_zero_unit != (region.unit == 0) {
            return None;
        }
        if role == AuthorRole::Deletion && region.first_line != region.last_line {
            return None;
        }
        Some(AuthoredRegion {
            role,
            unit: region.unit,
            first_line: region.first_line,
            first_column: region.first_column,
            last_line: region.last_line,
        })
    }

    fn order(&self) -> (u32, u32, AuthorRole, u64, u32) {
        (
            self.first_line,
            self.first_column,
            self.role,
            self.unit,
            self.last_line,
        )
    }
}

/// The strand on one line: its region, whether this line shows the region's head, and whether the user's edit shares it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AuthorMark {
    pub region: AuthoredRegion,
    pub head: bool,
    pub shared: bool,
}

/// One window's committed authored regions.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Authorship {
    /// The source the set belongs to: the gutter's window and its resident content epoch, or `None` for a dense gutter. A retain or patch applies only to a set from the same source.
    pub source: Option<(u16, u32)>,
    pub revision: u64,
    /// Regions in order, each with the largest last line up to it.
    index: Vec<(AuthoredRegion, u32)>,
    pub unit_labels: HashMap<u64, String>,
}

/// Why an authorship update was refused; the frame keeps its previous authorship as the protocol asks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AuthorshipError {
    /// A retain or patch whose base is not the committed revision.
    WrongBase,
    /// A removal of a region the set does not have, a duplicate, or an unknown role.
    BadRegion,
    UnknownKind,
    /// A retain or patch against a set from another window or content epoch, or in a dense gutter, which has no identity to retain against.
    OtherSource,
    /// A region whose last line is at or past the resident gutter's line count.
    PastLastLine,
    /// A unit label for unit 0, an empty or non-UTF-8 label, or a second label for one unit. The label table is wire text, so this is a malformed command rather than a stale reference.
    BadLabel,
}

const SNAPSHOT: u8 = 0;
const RETAIN: u8 = 1;
const PATCH: u8 = 2;

/// The unit labels of section 0x0D: each names a nonzero unit once, with a nonempty UTF-8 label, or the gutter is refused.
fn unit_labels(labels: &[GutterAuthoredLabel]) -> Result<HashMap<u64, String>, AuthorshipError> {
    let mut map = HashMap::with_capacity(labels.len());
    for label in labels {
        if label.unit == 0 || label.label.is_empty() {
            return Err(AuthorshipError::BadLabel);
        }
        let text = String::from_utf8(label.label.clone()).map_err(|_| AuthorshipError::BadLabel)?;
        if map.insert(label.unit, text).is_some() {
            return Err(AuthorshipError::BadLabel);
        }
    }
    Ok(map)
}

impl Authorship {
    /// Builds a set from regions in any order, with no source identity.
    pub fn new(revision: u64, regions: &[AuthoredRegion]) -> Option<Authorship> {
        Authorship::replacing(revision, &[], regions, &[], HashMap::new())
    }

    /// The largest last line of any region.
    fn max_last(&self) -> Option<u32> {
        self.index.last().map(|(_, m)| *m)
    }

    pub fn is_empty(&self) -> bool {
        self.index.is_empty()
    }

    /// Applies `gutter`'s authorship sections to `previous`, the window's committed set. `Ok(None)` means the gutter carries no authorship.
    ///
    /// The checks the protocol asks for come from `gutter` itself, so a caller cannot leave them out (`ProtocolTypes.swift`, `WindowGutter` and `GutterAuthorshipUpdate.resolved`): `previous` counts only when it belongs to the same window and resident content epoch, and every region must end before the resident line count. A refusal means the frame is rejected; the caller keeps its committed set.
    pub fn resolve(
        previous: Option<&Authorship>,
        gutter: &GuiGutter,
    ) -> Result<Option<Authorship>, AuthorshipError> {
        let Some(update) = &gutter.authorship else {
            if gutter.authorship_added.is_some()
                || gutter.authorship_removed.is_some()
                || gutter.authorship_labels.is_some()
            {
                return Err(AuthorshipError::BadRegion);
            }
            return Ok(None);
        };
        let source = gutter
            .resident
            .as_ref()
            .zip(gutter.window.as_ref())
            .map(|(r, w)| (w.window_id, r.content_epoch));
        let line_count = gutter.resident.as_ref().map(|r| r.line_count);
        let same_source = previous.filter(|p| source.is_some() && p.source == source);
        let fits = |set: &Authorship| match (set.max_last(), line_count) {
            (Some(last), Some(count)) if last >= count => Err(AuthorshipError::PastLastLine),
            _ => Ok(()),
        };
        let convert = |list: &Option<Vec<GutterAuthoredRegion>>| {
            list.iter()
                .flatten()
                .map(|r| AuthoredRegion::from_wire(r).ok_or(AuthorshipError::BadRegion))
                .collect::<Result<Vec<_>, _>>()
        };
        let added = convert(&gutter.authorship_added)?;
        let removed = convert(&gutter.authorship_removed)?;
        let labels = match &gutter.authorship_labels {
            None => None,
            Some(labels) => Some(unit_labels(labels)?),
        };
        let based = |base: u64| match (previous, same_source) {
            (_, Some(p)) if p.revision == base => Ok(p),
            (Some(_), None) => Err(AuthorshipError::OtherSource),
            _ => Err(AuthorshipError::WrongBase),
        };
        let mut next = match update.kind {
            SNAPSHOT => {
                if update.base_revision != 0
                    || update.revision == 0
                    || gutter.authorship_removed.is_some()
                {
                    return Err(AuthorshipError::BadRegion);
                }
                Authorship::replacing(
                    update.revision,
                    &[],
                    &added,
                    &[],
                    labels.unwrap_or_default(),
                )
                .ok_or(AuthorshipError::BadRegion)?
            }
            RETAIN => {
                if update.base_revision == 0
                    || update.revision != update.base_revision
                    || gutter.authorship_added.is_some()
                    || gutter.authorship_removed.is_some()
                    || gutter.authorship_labels.is_some()
                {
                    return Err(AuthorshipError::BadRegion);
                }
                based(update.revision)?.clone()
            }
            PATCH => {
                if update.base_revision == 0 || update.revision <= update.base_revision {
                    return Err(AuthorshipError::BadRegion);
                }
                let previous = based(update.base_revision)?;
                let labels = labels.unwrap_or_else(|| previous.unit_labels.clone());
                Authorship::replacing(update.revision, &previous.index, &added, &removed, labels)
                    .ok_or(AuthorshipError::BadRegion)?
            }
            _ => return Err(AuthorshipError::UnknownKind),
        };
        fits(&next)?;
        next.source = source;
        Ok(Some(next))
    }

    /// Merges sorted additions into `previous` less `removed`, as macOS's `replacing` does: every removal must name a region present, and no region may repeat.
    fn replacing(
        revision: u64,
        previous: &[(AuthoredRegion, u32)],
        added: &[AuthoredRegion],
        removed: &[AuthoredRegion],
        unit_labels: HashMap<u64, String>,
    ) -> Option<Authorship> {
        let mut removals: HashSet<AuthoredRegion> = removed.iter().copied().collect();
        if removals.len() != removed.len() || removed.len() > previous.len() {
            return None;
        }
        let mut additions = added.to_vec();
        additions.sort_by_key(AuthoredRegion::order);
        let mut index: Vec<(AuthoredRegion, u32)> =
            Vec::with_capacity(previous.len() + added.len());
        let mut append = |region: AuthoredRegion| {
            if index.last().is_some_and(|(r, _)| *r == region) {
                return false;
            }
            let max_last = region.last_line.max(index.last().map_or(0, |(_, m)| *m));
            index.push((region, max_last));
            true
        };
        let mut next = 0;
        for (region, _) in previous {
            if removals.remove(region) {
                continue;
            }
            while next < additions.len() && additions[next].order() < region.order() {
                if !append(additions[next]) {
                    return None;
                }
                next += 1;
            }
            if !append(*region) {
                return None;
            }
        }
        if !removals.is_empty() {
            return None;
        }
        for region in &additions[next..] {
            if !append(*region) {
                return None;
            }
        }
        Some(Authorship {
            source: None,
            revision,
            index,
            unit_labels,
        })
    }

    /// The strand on source `line` (`region(at:pin:continuation:)` on macOS). `pin` is true for the first source row the pane shows, where a region that started above keeps its head; `continuation` for a wrapped row's later part.
    pub fn mark(&self, line: u32, pin: bool, continuation: bool) -> Option<AuthorMark> {
        let low = self.index.partition_point(|(_, max_last)| *max_last < line);
        let mut best = None;
        let mut priority = 0;
        let mut you = false;
        for (region, _) in &self.index[low..] {
            if region.first_line > line {
                break;
            }
            if region.last_line < line || (continuation && region.role == AuthorRole::Deletion) {
                continue;
            }
            let rank = match region.role {
                AuthorRole::You => {
                    you = true;
                    1
                }
                AuthorRole::Kept => 2,
                AuthorRole::Shared => {
                    you = true;
                    3
                }
                AuthorRole::Pending | AuthorRole::Deletion => {
                    if region.first_line == line && !continuation {
                        6
                    } else if pin {
                        5
                    } else {
                        4
                    }
                }
            };
            if rank > priority {
                best = Some(*region);
                priority = rank;
            }
        }
        best.map(|region| AuthorMark {
            region,
            head: priority >= 5,
            shared: you && priority >= 3,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::generated::messages::{
        GuiGutterAuthorship, GuiGutterResident, GuiGutterWindow,
    };

    /// A resident gutter for window `window` at `epoch` with `lines` lines.
    fn resident(window: u16, epoch: u32, lines: u32) -> GuiGutter {
        GuiGutter {
            window: Some(GuiGutterWindow {
                window_id: window,
                ..GuiGutterWindow::default()
            }),
            resident: Some(GuiGutterResident {
                content_epoch: epoch,
                line_count: lines,
                retain_overrides: 0,
            }),
            ..GuiGutter::default()
        }
    }

    fn region(role: AuthorRole, first: u32, last: u32) -> AuthoredRegion {
        AuthoredRegion {
            role,
            unit: if role == AuthorRole::Pending { 7 } else { 0 },
            first_line: first,
            first_column: 0,
            last_line: last,
        }
    }

    fn wire(r: &AuthoredRegion) -> GutterAuthoredRegion {
        GutterAuthoredRegion {
            role: r.role as u8,
            unit: r.unit,
            first_line: r.first_line,
            first_column: r.first_column,
            last_line: r.last_line,
        }
    }

    #[test]
    fn a_pending_region_has_its_head_on_its_first_line_or_pinned_at_the_top() {
        let set = Authorship::new(
            1,
            &[
                region(AuthorRole::Pending, 233, 236),
                region(AuthorRole::You, 238, 240),
            ],
        )
        .unwrap();
        let head = set.mark(233, false, false).unwrap();
        assert!(head.head && head.region.role == AuthorRole::Pending);
        assert!(!set.mark(235, false, false).unwrap().head);
        assert!(set.mark(235, true, false).unwrap().head);
        assert_eq!(
            set.mark(239, false, false).unwrap().region.role,
            AuthorRole::You
        );
        assert_eq!(set.mark(237, false, false), None);
        // The user's strand never has a head, so it is never pinned and never gets the pinned head's shadow (macOS returns before the shadow for it too).
        assert!(!set.mark(239, true, false).unwrap().head);
    }

    #[test]
    fn a_human_edit_inside_pending_text_shares_the_strand() {
        let set = Authorship::new(
            1,
            &[
                region(AuthorRole::Pending, 10, 20),
                region(AuthorRole::You, 12, 12),
            ],
        )
        .unwrap();
        let mark = set.mark(12, false, false).unwrap();
        assert_eq!(mark.region.role, AuthorRole::Pending);
        assert!(mark.shared);
        assert!(!set.mark(13, false, false).unwrap().shared);
    }

    #[test]
    fn snapshots_retains_and_patches_follow_the_protocol() {
        let a = region(AuthorRole::Pending, 1, 3);
        let b = region(AuthorRole::Kept, 5, 6);
        let snapshot = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: SNAPSHOT,
                base_revision: 0,
                revision: 4,
            }),
            authorship_added: Some(vec![wire(&b), wire(&a)]),
            ..resident(1, 9, 100)
        };
        let first = Authorship::resolve(None, &snapshot).unwrap().unwrap();
        assert_eq!(first.mark(5, false, false).unwrap().region, b);

        let patch = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: PATCH,
                base_revision: 4,
                revision: 5,
            }),
            authorship_removed: Some(vec![wire(&b)]),
            ..resident(1, 9, 100)
        };
        let second = Authorship::resolve(Some(&first), &patch).unwrap().unwrap();
        assert_eq!(second.mark(5, false, false), None);
        assert_eq!(second.mark(2, false, false).unwrap().region, a);
        // The same patch against the wrong base, or removing what is gone, is refused.
        assert_eq!(
            Authorship::resolve(Some(&second), &patch),
            Err(AuthorshipError::WrongBase)
        );
        let mut again = patch.clone();
        again.authorship.as_mut().unwrap().base_revision = 5;
        again.authorship.as_mut().unwrap().revision = 6;
        assert_eq!(
            Authorship::resolve(Some(&second), &again),
            Err(AuthorshipError::BadRegion)
        );

        let retain = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: RETAIN,
                base_revision: 5,
                revision: 5,
            }),
            ..resident(1, 9, 100)
        };
        assert_eq!(
            Authorship::resolve(Some(&second), &retain)
                .unwrap()
                .as_ref(),
            Some(&second)
        );
        assert_eq!(Authorship::resolve(None, &GuiGutter::default()), Ok(None));
    }

    fn snapshot_of(regions: &[AuthoredRegion], gutter: GuiGutter) -> GuiGutter {
        GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: SNAPSHOT,
                base_revision: 0,
                revision: 1,
            }),
            authorship_added: Some(regions.iter().map(wire).collect()),
            ..gutter
        }
    }

    fn retain_of(revision: u64, gutter: GuiGutter) -> GuiGutter {
        GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: RETAIN,
                base_revision: revision,
                revision,
            }),
            ..gutter
        }
    }

    #[test]
    fn a_region_past_the_resident_line_count_is_refused() {
        let past = region(AuthorRole::Kept, 5, 10);
        // Snapshot: line 10 is not below 10 lines.
        assert_eq!(
            Authorship::resolve(None, &snapshot_of(&[past], resident(1, 1, 10))),
            Err(AuthorshipError::PastLastLine)
        );
        let set = Authorship::resolve(None, &snapshot_of(&[past], resident(1, 1, 11)))
            .unwrap()
            .unwrap();
        // Retain: the document shrank under the committed set.
        assert_eq!(
            Authorship::resolve(Some(&set), &retain_of(1, resident(1, 1, 10))),
            Err(AuthorshipError::PastLastLine)
        );
        // Patch: an added region ends past the end.
        let patch = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: PATCH,
                base_revision: 1,
                revision: 2,
            }),
            authorship_added: Some(vec![wire(&region(AuthorRole::You, 0, 11))]),
            ..resident(1, 1, 11)
        };
        assert_eq!(
            Authorship::resolve(Some(&set), &patch),
            Err(AuthorshipError::PastLastLine)
        );
    }

    #[test]
    fn a_set_from_another_window_or_epoch_is_not_a_base() {
        let set = Authorship::resolve(
            None,
            &snapshot_of(&[region(AuthorRole::Kept, 1, 2)], resident(1, 1, 50)),
        )
        .unwrap()
        .unwrap();
        assert_eq!(set.source, Some((1, 1)));
        assert!(Authorship::resolve(Some(&set), &retain_of(1, resident(1, 1, 50))).is_ok());
        assert_eq!(
            Authorship::resolve(Some(&set), &retain_of(1, resident(2, 1, 50))),
            Err(AuthorshipError::OtherSource)
        );
        assert_eq!(
            Authorship::resolve(Some(&set), &retain_of(1, resident(1, 2, 50))),
            Err(AuthorshipError::OtherSource)
        );
        // A dense gutter has no identity, so nothing can be retained in it.
        assert_eq!(
            Authorship::resolve(Some(&set), &retain_of(1, GuiGutter::default())),
            Err(AuthorshipError::OtherSource)
        );
    }

    #[test]
    fn malformed_authorship_headers_and_regions_are_refused() {
        let base_gutter = resident(1, 1, 50);
        let valid_kept = GutterAuthoredRegion {
            role: AuthorRole::Kept as u8,
            unit: 0,
            first_line: 1,
            first_column: 0,
            last_line: 2,
        };

        // 1. Zero snapshot revision.
        let zero_rev = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: SNAPSHOT,
                base_revision: 0,
                revision: 0,
            }),
            ..base_gutter.clone()
        };
        assert_eq!(
            Authorship::resolve(None, &zero_rev),
            Err(AuthorshipError::BadRegion)
        );

        // 2. Nonzero snapshot base.
        let nonzero_base = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: SNAPSHOT,
                base_revision: 1,
                revision: 2,
            }),
            ..base_gutter.clone()
        };
        assert_eq!(
            Authorship::resolve(None, &nonzero_base),
            Err(AuthorshipError::BadRegion)
        );

        // 3. Pending region with unit 0.
        assert_eq!(
            AuthoredRegion::from_wire(&GutterAuthoredRegion {
                role: AuthorRole::Pending as u8,
                unit: 0,
                first_line: 0,
                first_column: 0,
                last_line: 0,
            }),
            None
        );

        // 4. Inverted range (first_line > last_line).
        assert_eq!(
            AuthoredRegion::from_wire(&GutterAuthoredRegion {
                role: AuthorRole::Kept as u8,
                unit: 0,
                first_line: 5,
                first_column: 0,
                last_line: 3,
            }),
            None
        );

        // 5. Multiline deletion.
        assert_eq!(
            AuthoredRegion::from_wire(&GutterAuthoredRegion {
                role: AuthorRole::Deletion as u8,
                unit: 7,
                first_line: 2,
                first_column: 0,
                last_line: 4,
            }),
            None
        );

        // 6. Kept region with nonzero unit.
        assert_eq!(
            AuthoredRegion::from_wire(&GutterAuthoredRegion {
                role: AuthorRole::Kept as u8,
                unit: 7,
                first_line: 1,
                first_column: 0,
                last_line: 2,
            }),
            None
        );

        // 7. Additions without an authorship header.
        let added_no_header = GuiGutter {
            authorship_added: Some(vec![valid_kept.clone()]),
            ..base_gutter.clone()
        };
        assert_eq!(
            Authorship::resolve(None, &added_no_header),
            Err(AuthorshipError::BadRegion)
        );

        // 8. Removals on a snapshot.
        let removed_on_snapshot = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: SNAPSHOT,
                base_revision: 0,
                revision: 1,
            }),
            authorship_removed: Some(vec![valid_kept]),
            ..base_gutter.clone()
        };
        assert_eq!(
            Authorship::resolve(None, &removed_on_snapshot),
            Err(AuthorshipError::BadRegion)
        );

        // Retain with zero base or attached regions, and non-advancing patch.
        let valid_snapshot = snapshot_of(&[region(AuthorRole::Kept, 1, 2)], base_gutter.clone());
        let committed = Authorship::resolve(None, &valid_snapshot).unwrap().unwrap();
        let bad_retain = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: RETAIN,
                base_revision: 1,
                revision: 1,
            }),
            authorship_added: Some(Vec::new()),
            ..base_gutter.clone()
        };
        assert_eq!(
            Authorship::resolve(Some(&committed), &bad_retain),
            Err(AuthorshipError::BadRegion)
        );

        let non_advancing_patch = GuiGutter {
            authorship: Some(GuiGutterAuthorship {
                kind: PATCH,
                base_revision: 1,
                revision: 1,
            }),
            ..base_gutter
        };
        assert_eq!(
            Authorship::resolve(Some(&committed), &non_advancing_patch),
            Err(AuthorshipError::BadRegion)
        );

        // Unit labels name a nonzero unit once, with a nonempty UTF-8 label.
        let label = |unit: u64, text: &[u8]| GutterAuthoredLabel {
            unit,
            label: text.to_vec(),
        };
        for labels in [
            vec![label(0, b"agent")],
            vec![label(7, b"")],
            vec![label(7, b"\xFF\xFE")],
            vec![label(7, b"agent"), label(7, b"other")],
        ] {
            let labelled = GuiGutter {
                authorship_labels: Some(labels.clone()),
                ..valid_snapshot.clone()
            };
            assert_eq!(
                Authorship::resolve(None, &labelled),
                Err(AuthorshipError::BadLabel),
                "{labels:?}"
            );
        }
        let labelled = GuiGutter {
            authorship_labels: Some(vec![label(7, b"agent"), label(8, b"other")]),
            ..valid_snapshot
        };
        let resolved = Authorship::resolve(None, &labelled).unwrap().unwrap();
        assert_eq!(
            resolved.unit_labels.get(&7).map(String::as_str),
            Some("agent")
        );
    }

    fn push_gutter_section(packet: &mut Vec<u8>, id: u8, body: &[u8]) {
        packet.push(id);
        let len = u16::try_from(body.len()).expect("section fits in u16");
        packet.extend_from_slice(&len.to_be_bytes());
        packet.extend_from_slice(body);
    }

    fn decode_gutter_packet(sections: &[(u8, Vec<u8>)]) -> GuiGutter {
        use minga_wire::generated::command::{Command, decode_command};
        use minga_wire::generated::opcodes;

        let mut packet = Vec::new();
        packet.push(opcodes::GUI_GUTTER);
        packet.push(u8::try_from(sections.len()).expect("section count fits in u8"));
        for (id, body) in sections {
            push_gutter_section(&mut packet, *id, body);
        }
        let (cmd, end) = decode_command(&packet, 0).expect("multi-chunk gui_gutter decodes");
        assert_eq!(end, packet.len());
        match cmd {
            Command::GuiGutter(gutter) => gutter,
            _ => panic!("expected GuiGutter"),
        }
    }

    #[test]
    fn multi_chunk_wire_snapshot_and_patch_preserve_all_regions() {
        use minga_wire::generated::encode::{
            encode_gui_gutter_authorship, encode_gui_gutter_authorship_added,
            encode_gui_gutter_authorship_removed, encode_gui_gutter_resident,
            encode_gui_gutter_window,
        };
        use minga_wire::generated::messages::{GuiGutterResident, GuiGutterWindow};

        let mut win_body = Vec::new();
        encode_gui_gutter_window(
            &GuiGutterWindow {
                window_id: 1,
                ..GuiGutterWindow::default()
            },
            &mut win_body,
        )
        .unwrap();
        let mut res_body = Vec::new();
        encode_gui_gutter_resident(
            &GuiGutterResident {
                content_epoch: 7,
                line_count: 10_000,
                retain_overrides: 0,
            },
            &mut res_body,
        )
        .unwrap();

        // Snapshot with 3,300 regions split across two 0x07 chunks (3,120 + 180).
        let snap_regions: Vec<AuthoredRegion> = (0..3300_u32)
            .map(|line| region(AuthorRole::Pending, line, line))
            .collect();
        let snap_wire: Vec<GutterAuthoredRegion> = snap_regions.iter().map(wire).collect();
        let (s1, s2) = snap_wire.split_at(3120);

        let mut snap_hdr = Vec::new();
        encode_gui_gutter_authorship(
            &GuiGutterAuthorship {
                kind: SNAPSHOT,
                base_revision: 0,
                revision: 1,
            },
            &mut snap_hdr,
        )
        .unwrap();
        let mut added1 = Vec::new();
        encode_gui_gutter_authorship_added(s1, &mut added1).unwrap();
        let mut added2 = Vec::new();
        encode_gui_gutter_authorship_added(s2, &mut added2).unwrap();

        let snap_gutter = decode_gutter_packet(&[
            (0x01, win_body.clone()),
            (0x04, res_body.clone()),
            (0x06, snap_hdr),
            (0x07, added1),
            (0x07, added2),
        ]);
        let snapshot = Authorship::resolve(None, &snap_gutter)
            .expect("snapshot resolves")
            .expect("snapshot present");
        assert_eq!(
            snapshot.mark(0, false, false).unwrap().region,
            snap_regions[0]
        );
        assert_eq!(
            snapshot.mark(3119, false, false).unwrap().region,
            snap_regions[3119]
        );
        assert_eq!(
            snapshot.mark(3120, false, false).unwrap().region,
            snap_regions[3120]
        );
        assert_eq!(
            snapshot.mark(3299, false, false).unwrap().region,
            snap_regions[3299]
        );

        // Patch removing 3,200 regions across two 0x08 chunks (3,120 + 80) and adding 2 across two 0x07 chunks.
        let (r1, r2) = snap_wire[..3200].split_at(3120);
        let new_a = region(AuthorRole::Kept, 4000, 4005);
        let new_b = region(AuthorRole::Kept, 5000, 5002);

        let mut patch_hdr = Vec::new();
        encode_gui_gutter_authorship(
            &GuiGutterAuthorship {
                kind: PATCH,
                base_revision: 1,
                revision: 2,
            },
            &mut patch_hdr,
        )
        .unwrap();
        let mut add_p1 = Vec::new();
        encode_gui_gutter_authorship_added(&[wire(&new_a)], &mut add_p1).unwrap();
        let mut add_p2 = Vec::new();
        encode_gui_gutter_authorship_added(&[wire(&new_b)], &mut add_p2).unwrap();
        let mut rem_p1 = Vec::new();
        encode_gui_gutter_authorship_removed(r1, &mut rem_p1).unwrap();
        let mut rem_p2 = Vec::new();
        encode_gui_gutter_authorship_removed(r2, &mut rem_p2).unwrap();

        let patch_gutter = decode_gutter_packet(&[
            (0x01, win_body),
            (0x04, res_body),
            (0x06, patch_hdr),
            (0x07, add_p1),
            (0x07, add_p2),
            (0x08, rem_p1),
            (0x08, rem_p2),
        ]);
        let patched = Authorship::resolve(Some(&snapshot), &patch_gutter)
            .expect("patch resolves")
            .expect("patched authorship present");
        assert_eq!(patched.mark(0, false, false), None);
        assert_eq!(patched.mark(3199, false, false), None);
        assert_eq!(
            patched.mark(3200, false, false).unwrap().region,
            snap_regions[3200]
        );
        assert_eq!(patched.mark(4002, false, false).unwrap().region, new_a);
        assert_eq!(patched.mark(5001, false, false).unwrap().region, new_b);
    }
}
