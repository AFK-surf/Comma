use std::env;
use std::path::{Path, PathBuf};

pub fn is_wsl_bash(path: &Path) -> bool {
    let path = path.to_string_lossy().replace('\\', "/").to_ascii_lowercase();
    let mut parts = path.split('/').filter(|part| !part.is_empty() && *part != ".");
    if parts.next_back() != Some("bash.exe") {
        return false;
    }
    matches!(
        parts.next_back(),
        Some("system32" | "syswow64" | "sysnative" | "windowsapps")
    ) || parts.any(|part| part == "windowsapps")
}

fn usable_bash(path: &Path, windows: bool) -> Result<(), &'static str> {
    const WSL: &str = "WSL launcher is not supported";
    const INVALID: &str = "file does not exist or is not executable";
    if windows && is_wsl_bash(path) {
        return Err(WSL);
    }
    if !path.is_file() {
        return Err(INVALID);
    }
    if windows {
        let resolved = path.canonicalize().map_err(|_| INVALID)?;
        if is_wsl_bash(&resolved) {
            return Err(WSL);
        }
        if !path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("exe")) {
            return Err(INVALID);
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if path.metadata().map_err(|_| INVALID)?.permissions().mode() & 0o111 == 0 {
            return Err(INVALID);
        }
    }
    Ok(())
}

pub fn resolve_bash(explicit: Option<PathBuf>, windows: bool) -> PathBuf {
    if let Some(path) = explicit.filter(|p| !p.as_os_str().is_empty()) {
        usable_bash(&path, windows).unwrap_or_else(|reason| panic!("COMMA_BASH={} rejected: {reason}", path.display()));
        return std::path::absolute(&path).unwrap_or_else(|err| panic!("COMMA_BASH={}: {err}", path.display()));
    }
    if !windows {
        return PathBuf::from("bash");
    }
    let dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default())
        .filter(|dir| !dir.as_os_str().is_empty())
        .filter_map(|dir| std::path::absolute(dir).ok())
        .collect();
    if let Some(path) = dirs
        .iter()
        .map(|dir| dir.join("bash.exe"))
        .find(|p| usable_bash(p, windows).is_ok())
    {
        return path;
    }

    // Git for Windows can expose only cmd or mingw64\bin on PATH.
    let git_roots = dirs
        .iter()
        .filter(|dir| dir.join("git.exe").is_file() || dir.join("git.cmd").is_file())
        .flat_map(|dir| dir.ancestors().skip(1).take(2).map(Path::to_path_buf));
    let installs = ["ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"]
        .into_iter()
        .filter_map(|name| {
            let dir = PathBuf::from(env::var_os(name).filter(|p| !p.is_empty())?);
            let root = if name == "LOCALAPPDATA" {
                dir.join("Programs")
            } else {
                dir
            };
            Some(root.join("Git"))
        });
    git_roots
        .chain(installs)
        .flat_map(|root| {
            [
                root.join("bin").join("bash.exe"),
                root.join("usr").join("bin").join("bash.exe"),
            ]
        })
        .chain([PathBuf::from(r"C:\msys64\usr\bin\bash.exe")])
        .find(|p| usable_bash(p, windows).is_ok())
        .expect("Install Git for Windows or set COMMA_BASH to the full path of Git Bash (Git/bin/bash.exe)")
}

pub fn bash_path(path: &Path, windows: bool) -> String {
    let path = path.to_str().expect("UTF-8 build path");
    if windows {
        path.replace('\\', "/")
    } else {
        path.to_owned()
    }
}
