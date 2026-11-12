// The program half of the check, for qnx-mac cargo run and qnx-mac run. Line numbers matter:
// tests/debug-tests.sh sets a breakpoint on the line marked "breakpoint", found by its text.
use std::process::ExitCode;

extern "C" {
    fn qnx_mac_add(a: i32, b: i32) -> i32;
    fn qnx_mac_channel_works() -> i32;
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        None => {
            println!("hello from Rust on {}", std::env::consts::OS);
            println!("threads: {}", qnx_mac_rust_check::threaded_sum(1000, 4));
            ExitCode::SUCCESS
        }
        Some("c") => {
            // SAFETY: plain C functions from c/qnx.c, with no pointers.
            let (sum, channel) = unsafe { (qnx_mac_add(2, 3), qnx_mac_channel_works()) };
            println!("c: add {sum}, channel {channel}");
            ExitCode::SUCCESS
        }
        Some("catch") => {
            let caught = std::panic::catch_unwind(|| panic!("caught on purpose"));
            println!("caught: {}", caught.is_err());
            ExitCode::SUCCESS
        }
        Some("panic") => panic!("panicked on purpose"),
        Some("env") => {
            for name in &args[2..] {
                println!("env {name} [{}]", std::env::var(name).unwrap_or_else(|_| "(unset)".into()));
            }
            ExitCode::SUCCESS
        }
        Some("vec") => {
            let worker = std::thread::Builder::new().name("vec-worker".into()).spawn(|| {
                let values: Vec<u32> = vec![10, 20, 30];
                let total: u32 = values.iter().sum(); // breakpoint
                total
            });
            let total = worker.unwrap().join().unwrap();
            println!("vec: {total}");
            ExitCode::from(u8::try_from(total % 256).unwrap_or(0))
        }
        Some(other) => {
            eprintln!("unknown mode {other}");
            ExitCode::from(2)
        }
    }
}
