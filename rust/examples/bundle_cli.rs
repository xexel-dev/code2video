//! CLI dev: bundle manifest JSON proyek -> JS di stdout.
//! Dipakai tools/test-bundle.mjs (transform sama dengan di HP).
fn main() {
    let path = std::env::args().nth(1).expect("pakai: bundle_cli <manifest.json>");
    if path == "--mesin-shim" {
        print!("{}", code2video_core::mesin::SHIM_JS.trim_end_matches('\0'));
        return;
    }
    let manifest = std::fs::read_to_string(&path).expect("manifest tidak terbaca");
    print!("{}", code2video_core::bundle::bundle_project(&manifest));
}
