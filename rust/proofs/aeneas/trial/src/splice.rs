//! A window row splice over `Vec`, the shape of applying a row delta in the model crate.

/// One display row, reduced to the identity fields a delta names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Row {
    pub id: u32,
    pub version: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpliceError {
    /// `start` or `start + delete` lies past the end of the rows.
    OutOfRange,
}

/// Replaces `delete` rows at `start` with `inserted`, returning the new rows.
pub fn splice_rows(
    rows: &[Row],
    start: usize,
    delete: usize,
    inserted: &[Row],
) -> Result<Vec<Row>, SpliceError> {
    if start > rows.len() {
        return Err(SpliceError::OutOfRange);
    }
    if delete > rows.len() - start {
        return Err(SpliceError::OutOfRange);
    }
    let mut out = Vec::new();
    let mut i = 0;
    while i < start {
        out.push(rows[i]);
        i += 1;
    }
    let mut j = 0;
    while j < inserted.len() {
        out.push(inserted[j]);
        j += 1;
    }
    let mut k = start + delete;
    while k < rows.len() {
        out.push(rows[k]);
        k += 1;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: u32) -> Row {
        Row { id, version: 0 }
    }

    #[test]
    fn splices_like_vec_splice() {
        let rows: Vec<Row> = (0..6).map(row).collect();
        let inserted = [row(10), row(11)];
        for start in 0..=rows.len() {
            for delete in 0..=rows.len() - start {
                let mut expected = rows.clone();
                expected.splice(start..start + delete, inserted);
                assert_eq!(splice_rows(&rows, start, delete, &inserted), Ok(expected));
            }
        }
        assert_eq!(
            splice_rows(&rows, 7, 0, &inserted),
            Err(SpliceError::OutOfRange)
        );
        assert_eq!(
            splice_rows(&rows, 4, 3, &inserted),
            Err(SpliceError::OutOfRange)
        );
    }
}
