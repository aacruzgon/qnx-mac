//! The one conversion the crate's counts need (docs/rust-style.md, rule 11).

/// A byte count, a length or a limit held as `usize`, as the `u64` that tool outputs and MI
/// commands carry. No value is lost and none is substituted: `usize` has at most 64 bits, which
/// the assertion below checks when the crate is compiled, so a build for a wider `usize` fails
/// instead of saturating.
pub const fn u64_of(n: usize) -> u64 {
    const _: () = assert!(usize::BITS <= u64::BITS);
    #[expect(
        clippy::as_conversions,
        reason = "widening, never lossy: usize has at most 64 bits, checked above at compile time"
    )]
    let wide = n as u64;
    wide
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_keep_their_value() {
        assert_eq!(u64_of(0), 0);
        assert_eq!(u64_of(4096), 4096);
        assert_eq!(u64_of(usize::MAX), u64::try_from(usize::MAX).unwrap());
    }
}
