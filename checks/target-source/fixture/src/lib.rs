pub fn message() -> String {
    format!("lib {}", include_str!("../asset.txt").trim_end())
}
