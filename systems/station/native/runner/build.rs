//! Builds the LAN script runtime (lan-script/, the firmware's components/lan_script with Micro QuickJS) into the runner.
//! Micro QuickJS keeps its standard library as tables a host program makes from lan_script_stdlib.c: that program is
//! built with this machine's compiler and run here, for the target's word size.

use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

mod build_bash;
use build_bash::{bash_path, resolve_bash};

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let spec_dir = manifest_dir.join("lan-script");
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let dir = out.join("lan-script");
    let q = dir.join("mquickjs");
    println!("cargo:rerun-if-changed=lan-script/HARDWARE_COMMIT");
    println!("cargo:rerun-if-changed=lan-script/SHA256SUMS");
    println!("cargo:rerun-if-changed=lan-script/fetch.sh");
    println!("cargo:rerun-if-env-changed=LAN_SCRIPT_SRC");
    println!("cargo:rerun-if-env-changed=COMMA_TOOL_CACHE");

    println!("cargo:rerun-if-changed=build_bash.rs");
    println!("cargo:rerun-if-env-changed=COMMA_BASH");
    if cfg!(windows) {
        for name in ["PATH", "ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"] {
            println!("cargo:rerun-if-env-changed={name}");
        }
    }
    let bash = resolve_bash(env::var_os("COMMA_BASH").map(PathBuf::from), cfg!(windows));
    let mut fetch = Command::new(&bash);
    // A direct usr/bin/bash.exe invocation also needs dirname, tar and sha256sum.
    if cfg!(windows) {
        let paths = env::var_os("PATH").unwrap_or_default();
        let dirs = bash.parent().into_iter().map(Path::to_path_buf).chain(env::split_paths(&paths));
        fetch.env("PATH", env::join_paths(dirs).expect("Git Bash PATH"));
    }
    let fetch_status = fetch
        .arg(bash_path(&spec_dir.join("fetch.sh"), cfg!(windows)))
        .arg(format!("OUT={}", bash_path(&dir, cfg!(windows))))
        .status()
        .expect("bash to run lan-script/fetch.sh");
    assert!(fetch_status.success(), "fetching pinned lan-script sources failed");

    let host = env::var("HOST").unwrap();
    let host_cc = cc::Build::new().target(&host).host(&host).opt_level(2).cargo_metadata(false).get_compiler();
    let generator = out.join(if host.contains("windows") { "stdlib_gen.exe" } else { "stdlib_gen" });
    let status = host_cc
        .to_command()
        .args(["-D_GNU_SOURCE", "-I"])
        .arg(&q)
        .arg("-o")
        .arg(&generator)
        .arg(dir.join("lan_script_stdlib.c"))
        .arg(q.join("mquickjs_build.c"))
        .status()
        .expect("the host C compiler");
    assert!(status.success(), "building the Micro QuickJS stdlib generator failed");
    let word32 = env::var("CARGO_CFG_TARGET_POINTER_WIDTH").unwrap() == "32";
    for (flag, file) in [(Some("-a"), "mquickjs_atom.h"), (None, "lan_script_stdlib.h")] {
        let mut cmd = Command::new(&generator);
        cmd.args(flag).args(word32.then_some("-m32"));
        let output = cmd.output().expect("the stdlib generator");
        assert!(output.status.success(), "the stdlib generator failed");
        std::fs::write(out.join(file), output.stdout).unwrap();
    }

    let mut build = cc::Build::new();
    build
        .include(&out)
        .include(&q)
        .include(dir.join("include"))
        .define("_GNU_SOURCE", None)
        .flag_if_supported("-fno-math-errno")
        .flag_if_supported("-fno-trapping-math")
        .warnings(false)
        .file(dir.join("lan_script.c"));
    for f in ["mquickjs.c", "cutils.c", "dtoa.c", "libm.c"] {
        build.file(q.join(f));
    }
    build.compile("lan_script");

    if env::var_os("CARGO_FEATURE_CODE_ACT_QJS").is_some() {
        build_code_act(&manifest_dir);
    }
}

fn build_code_act(manifest_dir: &std::path::Path) {
    let code_act_dir = manifest_dir.join("code-act");
    let qjsng_dir = code_act_dir.join("qjsng");
    let shim_c = code_act_dir.join("code_act_shim.c");
    let prefix_h = code_act_dir.join("qjsng_prefix.h");

    // Guardrail: never bundle OS/FS/network stdlib modules into the Code-Act sandbox.
    assert!(
        !qjsng_dir.join("quickjs-libc.c").exists(),
        "quickjs-libc.c must never be vendored into code-act/qjsng"
    );

    println!("cargo:rerun-if-changed=code-act/code_act_shim.c");
    println!("cargo:rerun-if-changed=code-act/qjsng_prefix.h");
    println!("cargo:rerun-if-changed=code-act/vm_setup.js");
    println!("cargo:rerun-if-changed=code-act/qjsng/SHA256SUMS");

    let qjsng_headers = [
        "builtin-array-fromasync.h",
        "builtin-iterator-zip-keyed.h",
        "builtin-iterator-zip.h",
        "cutils.h",
        "dtoa.h",
        "libregexp-opcode.h",
        "libregexp.h",
        "libunicode-table.h",
        "libunicode.h",
        "list.h",
        "quickjs-atom.h",
        "quickjs-c-atomics.h",
        "quickjs-opcode.h",
        "quickjs.h",
    ];
    let qjsng_sources = ["dtoa.c", "libregexp.c", "libunicode.c", "quickjs.c"];
    for file in qjsng_headers.iter().chain(qjsng_sources.iter()) {
        let path = qjsng_dir.join(file);
        assert!(path.is_file(), "missing vendored QuickJS-NG file: {}", path.display());
        println!("cargo:rerun-if-changed=code-act/qjsng/{file}");
    }

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();

    let mut build = cc::Build::new();
    build
        .include(&qjsng_dir)
        .define("QUICKJS_NG_BUILD", None)
        .warnings(false)
        .file(&shim_c);

    if target_env == "msvc" {
        build
            .flag(format!("/FI{}", prefix_h.display()))
            .flag_if_supported("/std:c11")
            .flag_if_supported("/experimental:c11atomics")
            .define("WIN32_LEAN_AND_MEAN", None)
            .define("_WIN32_WINNT", Some("0x0601"))
            .define("_CRT_SECURE_NO_WARNINGS", None)
            .define("_CRT_NONSTDC_NO_DEPRECATE", None);
    } else {
        build
            .flag("-include")
            .flag(prefix_h.to_str().expect("UTF-8 path to qjsng_prefix.h"))
            .flag_if_supported("-std=gnu11")
            .flag_if_supported("-funsigned-char")
            .flag_if_supported("-fvisibility=hidden")
            .define("_GNU_SOURCE", None);
        if target_os == "windows" {
            build
                .define("WIN32_LEAN_AND_MEAN", None)
                .define("_WIN32_WINNT", Some("0x0601"));
        }
    }

    for src in qjsng_sources {
        build.file(qjsng_dir.join(src));
    }
    build.compile("code_act_qjsng");

    if target_os != "windows" {
        println!("cargo:rustc-link-lib=m");
    }
}
