# Source this before cross-building the native module with zig as the C
# compiler and linker (no MinGW or Apple SDK needed for these targets):
#
#   . scripts/cross-env.sh
#   moon run package -- x86_64-linux-gnu x86_64-windows-gnu aarch64-macos
#
# Needs `zig` on PATH and `rustup target add x86_64-pc-windows-gnu
# aarch64-apple-darwin x86_64-apple-darwin`. Writes small wrappers to
# target/zig-cross/ and points Cargo and the cc crate at them.
_zig_cross_dir="$(pwd)/target/zig-cross"
mkdir -p "$_zig_cross_dir"
_zig_cross_wrapper() { # name zig-target
	cat > "$_zig_cross_dir/$1" <<WRAP
#!/bin/sh
# zig cc for $2; drops the GNU-toolchain flags rustc passes that zig does not take.
for arg do
	shift
	case "\$arg" in
	-lgcc_eh) case "$2" in *windows*) set -- "\$@" -lunwind ;; esac; continue ;;
	-lgcc_s|-lgcc|-l:libpthread.a|-Wl,--disable-auto-image-base|--target=*|-mmacosx-version-min=*) continue ;;
	-lwindows|*.def|-lmsvcrt) continue ;;
	-liconv) case "$2" in *macos*) continue ;; esac ;;
	-lsynchronization) set -- "\$@" "$_zig_cross_dir/libsynchronization.a"; continue ;;
	esac
	set -- "\$@" "\$arg"
done
exec zig cc -target $2 -L"$_zig_cross_dir" "\$@"
WRAP
	chmod +x "$_zig_cross_dir/$1"
}
_zig_cross_wrapper cc-x86_64-windows-gnu x86_64-windows-gnu
_zig_cross_wrapper cc-aarch64-macos aarch64-macos
_zig_cross_wrapper cc-x86_64-macos x86_64-macos
# rustc's raw-dylib imports (mlua's lua51.dll, windows-sys) call the MinGW dlltool.
printf '#!/bin/sh\nexec zig dlltool "$@"\n' > "$_zig_cross_dir/x86_64-w64-mingw32-dlltool"
chmod +x "$_zig_cross_dir/x86_64-w64-mingw32-dlltool"
case ":$PATH:" in *":$_zig_cross_dir:"*) ;; *) export PATH="$_zig_cross_dir:$PATH" ;; esac
# Rust's std links "synchronization" (WaitOnAddress & co.), which zig's MinGW
# libraries lack: build that import library from its API set.
printf 'LIBRARY api-ms-win-core-synch-l1-2-0.dll\nEXPORTS\nWaitOnAddress\nWakeByAddressAll\nWakeByAddressSingle\n' > "$_zig_cross_dir/synchronization.def"
zig dlltool -m i386:x86-64 -d "$_zig_cross_dir/synchronization.def" -l "$_zig_cross_dir/libsynchronization.a"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="$_zig_cross_dir/cc-x86_64-windows-gnu"
export CC_x86_64_pc_windows_gnu="$_zig_cross_dir/cc-x86_64-windows-gnu"
export AR_x86_64_pc_windows_gnu="zig ar"
export CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="$_zig_cross_dir/cc-aarch64-macos"
export CC_aarch64_apple_darwin="$_zig_cross_dir/cc-aarch64-macos"
export CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER="$_zig_cross_dir/cc-x86_64-macos"
export CC_x86_64_apple_darwin="$_zig_cross_dir/cc-x86_64-macos"
unset _zig_cross_dir
