//! The library half of the check: a function with unit tests and a doctest, run on QNX by
//! `qnx-mac cargo test`.

/// Adds two numbers.
///
/// ```
/// assert_eq!(qnx_mac_rust_check::add(2, 3), 5);
/// assert_eq!(std::env::consts::OS, "qnx");
/// ```
pub fn add(a: u64, b: u64) -> u64 {
    a + b
}

/// The sum of `0..n`, computed by `threads` threads, each named `worker-<i>`.
pub fn threaded_sum(n: u64, threads: u64) -> u64 {
    let total = std::sync::Arc::new(std::sync::Mutex::new(0u64));
    let handles: Vec<_> = (0..threads)
        .map(|i| {
            let total = total.clone();
            std::thread::Builder::new()
                .name(format!("worker-{i}"))
                .spawn(move || {
                    let sum: u64 = (0..n).filter(|v| v % threads == i).sum();
                    *total.lock().unwrap() += sum;
                })
                .unwrap()
        })
        .collect();
    for handle in handles {
        handle.join().unwrap();
    }
    let sum = *total.lock().unwrap();
    sum
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adds() {
        assert_eq!(add(40, 2), 42);
    }

    #[test]
    fn sums_in_threads() {
        assert_eq!(threaded_sum(100, 4), 4950);
    }

    #[test]
    fn runs_on_qnx() {
        assert_eq!(std::env::consts::OS, "qnx");
    }

    #[test]
    #[ignore]
    fn ignored() {}

    /// Fails only when QNX_MAC_CHECK_FAIL is set: qnx-mac cargo --env reaches test binaries.
    #[test]
    fn fails_when_asked() {
        assert!(std::env::var_os("QNX_MAC_CHECK_FAIL").is_none(), "QNX_MAC_CHECK_FAIL is set");
    }
}
