use std::{env, fs, path::PathBuf};

fn main() {
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let data = out.join("message.txt");
    fs::write(&data, "generated through an absolute path").unwrap();
    fs::write(out.join("generated.rs"), format!("include_str!({data:?})")).unwrap();
}
