fn main() {
    // Link libvlc. Prefer pkg-config (portable); otherwise fall back to the
    // libs extracted into vendor/vlc/lib (see scripts: no system VLC install
    // needed) and the usual Homebrew prefixes.
    if pkg_config::Config::new().probe("libvlc").is_err() {
        println!("cargo:rustc-link-lib=vlc");
        let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap_or_default();
        let vendor = format!("{manifest}/vendor/vlc/lib");
        for p in [vendor.as_str(), "/opt/homebrew/lib", "/usr/local/lib"] {
            if std::path::Path::new(p).exists() {
                println!("cargo:rustc-link-search=native={p}");
                println!("cargo:rustc-link-arg=-Wl,-rpath,{p}");
            }
        }
    }

    // The Apple Event + run-loop calls used for "Open With" file associations.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rustc-link-lib=framework=CoreServices");
        println!("cargo:rustc-link-lib=framework=CoreFoundation");
        // CATransform3DMakeRotation / CATransaction for rotating the video view.
        println!("cargo:rustc-link-lib=framework=QuartzCore");
        println!("cargo:rustc-link-lib=framework=UniformTypeIdentifiers");
        build_cloud_browser();
    }
}

/// Compile the cloud browser window (Swift, in macos/CloudBrowser; see
/// src/cloud_browser.rs) into a static library and link it in. The library
/// asks the linker for the Swift runtime itself; this only says where the
/// SDK and toolchain keep it. The binary then loads it from /usr/lib/swift,
/// where macOS keeps it, by absolute path, so no rpath is needed.
fn build_cloud_browser() {
    use std::path::{Path, PathBuf};
    use std::process::Command;

    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let out = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let src = manifest.join("macos/CloudBrowser");
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed={}", src.display());
    println!("cargo:rerun-if-env-changed=MACOSX_DEPLOYMENT_TARGET");

    let xcrun = |args: &[&str]| -> String {
        let output = Command::new("xcrun")
            .args(args)
            .output()
            .expect("xcrun (Xcode) is needed");
        assert!(output.status.success(), "xcrun {args:?} failed");
        String::from_utf8(output.stdout).unwrap().trim().to_string()
    };

    let arch = match std::env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
        "aarch64" => "arm64".to_string(),
        other => other.to_string(),
    };
    let min_os = std::env::var("MACOSX_DEPLOYMENT_TARGET").unwrap_or_else(|_| "27.0".into());
    let mut sources: Vec<PathBuf> = std::fs::read_dir(&src)
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "swift"))
        .collect();
    sources.sort();

    let profile_flags: &[&str] = if std::env::var("PROFILE").as_deref() == Ok("release") {
        &["-O", "-whole-module-optimization"]
    } else {
        &["-Onone", "-g"]
    };
    let lib = out.join("libkagami_browser.a");
    let status = Command::new("xcrun")
        .args(["swiftc", "-emit-library", "-static", "-parse-as-library"])
        .args(["-module-name", "KagamiBrowser", "-swift-version", "6"])
        .args(["-target", &format!("{arch}-apple-macos{min_os}")])
        .args(profile_flags)
        .arg("-I")
        .arg(src.join("KagamiHost"))
        .arg("-module-cache-path")
        .arg(out.join("swift-module-cache"))
        .arg("-o")
        .arg(&lib)
        .args(&sources)
        .status()
        .expect("failed to run swiftc");
    assert!(status.success(), "swiftc failed to build the cloud browser");

    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=kagami_browser");
    let sdk = xcrun(&["--show-sdk-path"]);
    println!("cargo:rustc-link-search=native={sdk}/usr/lib/swift");
    let swiftc = PathBuf::from(xcrun(&["-f", "swiftc"]));
    if let Some(toolchain) = swiftc.parent().and_then(Path::parent) {
        let compat = toolchain.join("lib/swift/macosx");
        println!("cargo:rustc-link-search=native={}", compat.display());
    }
}
