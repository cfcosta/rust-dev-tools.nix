use std::{env, process::Command};

#[test]
fn finds_the_cli_next_to_the_deps_directory() {
    let executable = env::current_exe().unwrap();
    let deps = executable.parent().unwrap();
    assert_eq!(deps.file_name().unwrap(), "deps");
    let cli = deps.parent().unwrap().join("layout-probe");
    let result = Command::new(cli).output().unwrap();
    assert!(result.status.success());
    assert_eq!(result.stdout, b"layout-ok\n");
}
