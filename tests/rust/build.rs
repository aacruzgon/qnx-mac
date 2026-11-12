// Compiles c/qnx.c with the cc crate, which qnx-mac cargo points at qnx-clang for aarch64-unknown-qnx.
fn main() {
    println!("cargo:rerun-if-changed=c/qnx.c");
    cc::Build::new().file("c/qnx.c").compile("qnxcheck");
}
