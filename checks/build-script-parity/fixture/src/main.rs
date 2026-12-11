fn main() {
    println!("{}", include!(concat!(env!("OUT_DIR"), "/generated.rs")));
}
