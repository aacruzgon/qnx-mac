//! An integration test, a binary of its own: threads.

#[test]
fn threads_classify() {
    let handles: Vec<_> = (0..4)
        .map(|_| std::thread::spawn(|| (0..10).map(covspike::classify).sum::<u32>()))
        .collect();
    let total: u32 = handles.into_iter().map(|h| h.join().unwrap()).sum();
    assert_eq!(total, 4 * 19);
}
