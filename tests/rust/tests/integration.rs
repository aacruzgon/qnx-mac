// An integration test: its own test binary, run on QNX through qnx-mac cargo's runner.
#[test]
fn adds_from_outside() {
    assert_eq!(qnx_mac_rust_check::add(1, 1), 2);
}
