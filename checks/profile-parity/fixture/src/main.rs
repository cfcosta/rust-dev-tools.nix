fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let overflows = std::panic::catch_unwind(|| std::hint::black_box(u8::MAX) + 1).is_err();
    println!("debug={} overflow={overflows}", cfg!(debug_assertions));
}
