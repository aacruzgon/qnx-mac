//! The memory-error spike in Rust (docs/design/memcheck.md): bugs only `unsafe` code can make,
//! and a leak that safe code can.
use std::alloc::{alloc, dealloc, Layout};

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_default();
    println!("rmem: {mode}");
    let layout = Layout::from_size_align(32, 8).unwrap();
    unsafe {
        match mode.as_str() {
            "double-free" => {
                let p = alloc(layout);
                dealloc(p, layout);
                dealloc(p, layout);
            }
            "overflow" => {
                let p = alloc(layout);
                std::ptr::write_bytes(p, b'x', 36);
                dealloc(p, layout);
            }
            "uaf" => {
                let p = alloc(layout);
                dealloc(p, layout);
                std::ptr::write_volatile(p.add(3), 7);
            }
            "leak" => {
                for i in 0..3 {
                    std::mem::forget(vec![i as u8; 100 + i]);
                }
            }
            _ => {}
        }
    }
    println!("rmem: {mode}: reached the end");
}
