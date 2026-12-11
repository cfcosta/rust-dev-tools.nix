use proc_macro::TokenStream;
use std::{env, fs, path::PathBuf};

#[proc_macro]
pub fn read_asset(_: TokenStream) -> TokenStream {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap());
    let asset = fs::read_to_string(manifest.join("../assets/macro.txt")).unwrap();
    format!("{:?}", asset.trim_end()).parse().unwrap()
}
