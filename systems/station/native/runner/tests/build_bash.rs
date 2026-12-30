#[path = "../build_bash.rs"]
mod build_bash;

use build_bash::{bash_path, is_wsl_bash, resolve_bash};
use std::path::{Path, PathBuf};

#[test]
fn skips_windows_launchers() {
    for path in [
        r"C:\Windows\System32\bash.exe",
        "D:/WINDOWS/SysWOW64/BASH.EXE",
        r"C:\Windows\Sysnative\bash.exe",
        r"C:\Users\me\AppData\Local\Microsoft\WindowsApps\bash.exe",
        r"C:\Program Files\WindowsApps\Ubuntu\bash.exe",
    ] {
        assert!(is_wsl_bash(Path::new(path)), "{path}");
    }
}

#[test]
fn accepts_git_and_msys_paths() {
    for path in [
        r"C:\Program Files\Git\bin\bash.exe",
        r"C:\Program Files\Git\usr\bin\bash.exe",
        r"C:\msys64\usr\bin\bash.exe",
    ] {
        assert!(!is_wsl_bash(Path::new(path)), "{path}");
    }
}

#[test]
fn empty_override_uses_default() {
    assert_eq!(resolve_bash(Some(PathBuf::new()), false), Path::new("bash"));
}

#[test]
fn executable_override_wins() {
    let exe = std::env::current_exe().unwrap();
    assert_eq!(resolve_bash(Some(exe.clone()), cfg!(windows)), exe);
}

#[test]
#[should_panic(expected = "COMMA_BASH=missing-bash.exe rejected: file does not exist or is not executable")]
fn missing_override_stops_the_build() {
    resolve_bash(Some("missing-bash.exe".into()), cfg!(windows));
}

#[test]
#[should_panic(expected = r"COMMA_BASH=C:\Windows\System32\bash.exe rejected: WSL launcher")]
fn wsl_override_stops_the_build() {
    resolve_bash(Some(r"C:\Windows\System32\bash.exe".into()), true);
}

#[test]
fn converts_only_windows_paths_for_bash() {
    let path = Path::new(r"C:\build dir\fetch.sh");
    assert_eq!(bash_path(path, true), "C:/build dir/fetch.sh");
    assert_eq!(bash_path(path, false), r"C:\build dir\fetch.sh");
}
