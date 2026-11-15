// An integration test: its own test binary, run on QNX through qnx-mac cargo's runner.
#[test]
fn adds_from_outside() {
    assert_eq!(qnx_mac_rust_check::add(1, 1), 2);
}

// Leaks three blocks on purpose when QNX_MAC_CHECK_LEAK is set, for qnx-mac cargo test --memcheck
// (tests/cargo.sh): librcheck must find exactly these, of 100, 101 and 102 bytes.
#[test]
fn leaks_on_request() {
    if std::env::var_os("QNX_MAC_CHECK_LEAK").is_some() {
        for i in 0..3_usize {
            std::mem::forget(vec![u8::try_from(i).unwrap(); 100 + i]);
        }
    }
}
