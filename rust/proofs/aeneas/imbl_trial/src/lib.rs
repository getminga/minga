//! The row splice over `imbl::Vector`, the persistent vector the model crate will keep rows in.
//!
//! Aeneas cannot see inside `imbl`: Charon extracts the calls below as opaque external functions,
//! and Aeneas asks for a hand-written Lean model of each one (`FunsExternal_Template.lean`). The
//! trial instead proves the splice over `Vec` (`../trial/src/splice.rs`) and checks here, by an
//! exhaustive test over small inputs, that this version returns the same rows.

use imbl::Vector;

/// One display row, as in `../trial/src/splice.rs`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Row {
    pub id: u32,
    pub version: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpliceError {
    OutOfRange,
}

/// Replaces `delete` rows at `start` with `inserted`, returning the new rows.
pub fn splice_rows(
    rows: &Vector<Row>,
    start: usize,
    delete: usize,
    inserted: &Vector<Row>,
) -> Result<Vector<Row>, SpliceError> {
    if start > rows.len() {
        return Err(SpliceError::OutOfRange);
    }
    if delete > rows.len() - start {
        return Err(SpliceError::OutOfRange);
    }
    let mut head = rows.clone();
    let mut tail = head.split_off(start);
    let rest = tail.split_off(delete);
    head.append(inserted.clone());
    head.append(rest);
    Ok(head)
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_proof_trial::splice as proven;

    fn row(id: u32) -> Row {
        Row {
            id,
            version: id * 7,
        }
    }

    fn proven_row(r: &Row) -> proven::Row {
        proven::Row {
            id: r.id,
            version: r.version,
        }
    }

    /// Every splice of every row list up to 6 rows, with 0 to 3 inserted rows, gives the same
    /// result as the `Vec` splice the Lean proof covers.
    #[test]
    fn matches_the_proven_vec_splice() {
        for len in 0..=6u32 {
            let rows: Vector<Row> = (0..len).map(row).collect();
            let plain: Vec<proven::Row> = rows.iter().map(proven_row).collect();
            for ins in 0..=3u32 {
                let inserted: Vector<Row> = (100..100 + ins).map(row).collect();
                let plain_inserted: Vec<proven::Row> = inserted.iter().map(proven_row).collect();
                for start in 0..=len as usize + 1 {
                    for delete in 0..=len as usize + 1 {
                        let got = splice_rows(&rows, start, delete, &inserted)
                            .map(|v| v.iter().map(proven_row).collect::<Vec<_>>())
                            .map_err(|_| ());
                        let want = proven::splice_rows(&plain, start, delete, &plain_inserted)
                            .map_err(|_| ());
                        assert_eq!(
                            got, want,
                            "len {len} ins {ins} start {start} delete {delete}"
                        );
                    }
                }
            }
        }
    }
}
