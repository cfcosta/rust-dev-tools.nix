fn main() {
    print!("{}", include_str!("../../assets/message.txt"));
    println!("{}", rdt_source_macro::read_asset!());
}
