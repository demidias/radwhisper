#!/usr/bin/env python3
"""Corrige tract-linalg (moteur de calcul de DeepFilterNet) : n'utiliser les
instructions Apple AMX (non documentées) que sur les puces qui les exécutent.

Les puces récentes (M4 et suivantes, qui ont SME) s'arrêtent sur
« Illegal instruction » dans apple_amx_mmm_f32_32x32. On désactive AMX quand
hw.optional.arm.FEAT_SME vaut 1, ou si TRACT_NO_AMX est défini.

    patch-tract-amx.py <dossier tract-linalg>
"""
import pathlib
import re
import sys

src = pathlib.Path(sys.argv[1]) / "src" / "arm64.rs"
code = src.read_text()
# has_amx() macOS : « true » (0.21.4) ou test « (Virtual) » (0.21.6+)
pattern = re.compile(r'#\[cfg\(target_os = "macos"\)\]\npub fn has_amx\(\) -> bool \{\n.*?\n\}', re.S)
new = '''#[cfg(target_os = "macos")]
fn apple_sysctl_i32(key: &str) -> i32 {
    use std::ffi::{c_char, c_void, CString};
    extern "C" {
        #[link_name = "sysctlbyname"]
        fn sysctlbyname_i32(
            name: *const c_char,
            oldp: *mut c_void,
            oldlenp: *mut usize,
            newp: *mut c_void,
            newlen: usize,
        ) -> i32;
    }
    let name = CString::new(key).unwrap();
    let mut value: i32 = 0;
    let mut len = std::mem::size_of::<i32>();
    let r = unsafe {
        sysctlbyname_i32(name.as_ptr(), &mut value as *mut i32 as *mut c_void, &mut len, std::ptr::null_mut(), 0)
    };
    if r == 0 { value } else { 0 }
}

// RadWhisper : AMX (instructions Apple non documentées) absent des puces avec SME.
#[cfg(target_os = "macos")]
pub fn has_amx() -> bool {
    std::env::var_os("TRACT_NO_AMX").is_none()
        && apple_sysctl_i32("hw.optional.arm.FEAT_SME") != 1
}'''
if "RadWhisper" in code:
    print("tract-linalg déjà corrigé")
    sys.exit(0)
code, n = pattern.subn(lambda _: new, code, count=1)
if n != 1:
    sys.exit("has_amx() introuvable : version de tract-linalg inattendue")
src.write_text(code)
print(f"✓ tract-linalg corrigé : {src}")
