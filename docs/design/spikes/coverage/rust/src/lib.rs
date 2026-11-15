//! The coverage spike's Rust crate (docs/design/coverage.md). The comments that start with
//! "count:" give the count each line must have after `cargo test`, both test binaries' profiles merged; check-counts.pl reads them.

/// Sorts a number into one of three kinds.
pub fn classify(i: u32) -> u32 {
    if i % 2 == 0 {
        return 2; // count: even 520
    }
    if i % 3 == 0 {
        return 3; // count: odd-three 175
    }
    1 // count: other 345
}

/// Never called: its lines must show as not covered.
pub fn unused(x: u32) -> u32 {
    x * 2 // count: unused 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies() {
        let total: u32 = (0..1000).map(classify).sum();
        assert_eq!(total, 1834);
    }
}
