#!/bin/bash
# Builds OpenSSL and FreeRDP from pinned, checksummed official source into static
# libraries under Generated/rdp/{lib,include}. Skips the work when that is already done.
#
# The build happens outside the repository, because both build systems have trouble with
# spaces in paths. Set FAIRLEAD_RDP_BUILD_DIR to choose where (no spaces). Old build
# folders are never deleted by this script; the default is in the per-user temp folder,
# which macOS cleans up by itself. FAIRLEAD_RDP_JOBS limits the number of parallel jobs.
#
# To update: change the version AND the hash. Take the hash from the publisher's own
# .sha256 file (release page) and compare it with the second origin given below.
set -euo pipefail

# FreeRDP 3.35.0, 2026-12-18 (newest stable; the 2026 advisories are fixed in <= 3.34.0).
# https://github.com/FreeRDP/FreeRDP/releases and https://pub.freerdp.com/releases/
FREERDP_VERSION=3.35.0
FREERDP_SHA256=573106e98d0a5cc74d7321ac0966bc0a73a5e02f2c0acca72a2de30fbe39acb8
FREERDP_URL="https://github.com/FreeRDP/FreeRDP/releases/download/$FREERDP_VERSION/freerdp-$FREERDP_VERSION.tar.gz"

# OpenSSL 3.5.10, 2026-12-01 (3.5 is the long-term support series).
# https://github.com/openssl/openssl/releases and https://www.openssl.org/source/
OPENSSL_VERSION=3.5.10
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"

DEPLOYMENT_TARGET=26.0
# Both libraries look for configuration files here. /var/empty is owned by root and stays
# empty, so there is never anything to find. It is also the install prefix the libraries
# are told, so that no path from the building Mac ends up in them.
NO_CONFIG_DIR=/var/empty/fairlead-rdp

script="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
root="$(cd "$(dirname "$script")/.." && pwd)"
out="$root/Generated/rdp"

[ "$(uname -s)/$(uname -m)" = Darwin/arm64 ] || { echo "Needs an Apple silicon Mac" >&2; exit 1; }

key="$( { cat "$script"; clang --version | head -1; } | shasum -a 256 | cut -c1-16)"
if [ "$(cat "$out/stamp" 2>/dev/null || true)" = "$key" ]; then
	echo "OpenSSL $OPENSSL_VERSION and FreeRDP $FREERDP_VERSION are already built"
	exit 0
fi

cmake="${CMAKE:-}"
if [ -z "$cmake" ]; then
	cmake="$(command -v cmake || true)"
	[ -n "$cmake" ] || cmake="$HOME/Library/Developer/FairleadTools/CMake.app/Contents/bin/cmake"
fi
[ -x "$cmake" ] || { echo "CMake not found; set CMAKE=/path/to/cmake" >&2; exit 1; }

build="${FAIRLEAD_RDP_BUILD_DIR:-$(getconf DARWIN_USER_TEMP_DIR)fairlead-rdp-build}"
case "$build" in
	*[[:space:]]*) echo "FAIRLEAD_RDP_BUILD_DIR must not contain spaces: $build" >&2; exit 1 ;;
	/*) ;;
	*) echo "FAIRLEAD_RDP_BUILD_DIR must be an absolute path" >&2; exit 1 ;;
esac
mkdir -p "$build/downloads"
work="$(mktemp -d "$build/$key.XXXXXX")"

jobs="${FAIRLEAD_RDP_JOBS:-$(( $(sysctl -n hw.ncpu) - 2 ))}"
[ "$jobs" -ge 1 ] || jobs=1

# Nothing from the caller's environment may change the result.
unset CCC_OVERRIDE_OPTIONS CFLAGS CPPFLAGS CXXFLAGS LDFLAGS OBJCFLAGS CC CXX CPATH C_INCLUDE_PATH LIBRARY_PATH
unset MAKEFLAGS CMAKE_PREFIX_PATH PKG_CONFIG_PATH OPENSSL_CONF OPENSSL_ROOT_DIR
export SOURCE_DATE_EPOCH=1766016000 ZERO_AR_DATE=1 LC_ALL=C

# fetch <file> <url> <sha256>: verified before anything reads it, on every run
fetch() {
	local file="$build/downloads/$1"
	if [ ! -f "$file" ]; then
		echo "Downloading $1"
		curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
			--tlsv1.2 --output "$file.part" "$2"
		mv "$file.part" "$file"
	fi
	if ! echo "$3  $file" | shasum -a 256 --check --status; then
		mv "$file" "$file.rejected"
		echo "CHECKSUM MISMATCH for $1; kept as $file.rejected, not unpacked" >&2
		exit 1
	fi
}
fetch "openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_URL" "$OPENSSL_SHA256"
fetch "freerdp-$FREERDP_VERSION.tar.gz" "$FREERDP_URL" "$FREERDP_SHA256"

mkdir "$work/src-openssl" "$work/src-freerdp" "$work/stage" "$work/build-freerdp"
tar -xzf "$build/downloads/openssl-$OPENSSL_VERSION.tar.gz" -C "$work/src-openssl" --strip-components 1
tar -xzf "$build/downloads/freerdp-$FREERDP_VERSION.tar.gz" -C "$work/src-freerdp" --strip-components 1

# Included before every source file of both libraries, so the source stays unpatched.
# - Environment variables (WLOG_*, SSL_CERT_FILE, OPENSSL_*, FREERDP_*, https_proxy, ...)
#   read as "not set". FreeRDP needs HOME to start; the wrapper then replaces that path.
# - Nothing is loaded from disk, except Apple's smart card framework.
# - No shell commands.
# - In FreeRDP, looking at an event without waiting is made thirty times faster. It does that
#   about ten times for every packet, which slowed down large pictures.
# - In FreeRDP, small memory blocks are wiped when freed: it clears only some of its
#   copies of the password. (rdp_session_tests.c counts what is left.)
cat > "$work/fairlead_confine.h" <<'HEADER'
#ifndef FAIRLEAD_CONFINE_H
#define FAIRLEAD_CONFINE_H
#ifndef __ASSEMBLER__
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static inline __attribute__((unused)) char *fairlead_getenv(const char *name)
{
#ifdef FAIRLEAD_FREERDP
	if (name && (strcmp(name, "HOME") == 0 || strcmp(name, "TMPDIR") == 0))
		return (getenv)(name);
#endif
	(void)name;
	return NULL;
}
static inline __attribute__((unused)) void *fairlead_dlopen(const char *path, int mode)
{
	static const char pcsc[] = "/System/Library/Frameworks/PCSC.framework/PCSC";
	return (path && strcmp(path, pcsc) == 0) ? (dlopen)(path, mode) : NULL;
}
static inline __attribute__((unused)) FILE *fairlead_popen(const char *command, const char *mode)
{
	(void)command;
	(void)mode;
	return NULL;
}
#ifdef FAIRLEAD_FREERDP
#include <malloc/malloc.h>
/* Not inlined: malloc_size is often larger than what the caller asked for, and the
   compiler must not compare the two. */
static __attribute__((unused, noinline)) void fairlead_free(void *block)
{
	const size_t size = block ? malloc_size(block) : 0;
	if (size > 0 && size <= 65536) {
		memset(block, 0, size);
		__asm__ volatile("" : : "r"(block) : "memory"); /* keep the memset */
	}
	free(block);
}
#define free fairlead_free /* also where it is passed as a function pointer */
#endif
#ifdef FAIRLEAD_FREERDP
#include <poll.h>
#include <sys/select.h>
/* poll() with a timeout of 0. macOS lets the thread sleep for some microseconds then, select()
   does not. Anything unusual goes to the real poll(). */
static inline __attribute__((unused)) int fairlead_poll(struct pollfd *fds, nfds_t count, int timeout)
{
	if (timeout != 0 || count > 64)
		return (poll)(fds, count, timeout);
	fd_set readable, writable;
	FD_ZERO(&readable);
	FD_ZERO(&writable);
	int top = -1;
	for (nfds_t i = 0; i < count; i++) {
		const int fd = fds[i].fd;
		if (fd < 0 || fd >= FD_SETSIZE || (fds[i].events & ~(POLLIN | POLLOUT)))
			return (poll)(fds, count, timeout);
		if (fds[i].events & POLLIN)
			FD_SET(fd, &readable);
		if (fds[i].events & POLLOUT)
			FD_SET(fd, &writable);
		top = fd > top ? fd : top;
	}
	struct timeval none = { 0, 0 };
	if (select(top + 1, &readable, &writable, NULL, &none) < 0)
		return (poll)(fds, count, timeout);
	int ready = 0;
	for (nfds_t i = 0; i < count; i++) {
		fds[i].revents = (short)((FD_ISSET(fds[i].fd, &readable) ? POLLIN : 0) |
		                         (FD_ISSET(fds[i].fd, &writable) ? POLLOUT : 0));
		ready += fds[i].revents != 0;
	}
	return ready;
}
#define poll(fds, count, timeout) fairlead_poll(fds, count, timeout)
#endif
#define getenv(name) fairlead_getenv(name)
#define dlopen(path, mode) fairlead_dlopen(path, mode)
#define popen(command, mode) fairlead_popen(command, mode)
#endif
#endif
HEADER

hardening="-fstack-protector-strong -D_FORTIFY_SOURCE=2 -ftrivial-auto-var-init=zero"
hardening="$hardening -fvisibility=hidden -fno-common -Wformat -Werror=format-security"
common="-O2 -arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET $hardening"
# Both libraries keep a copy of their compiler flags as text. The flags that contain a path
# are therefore given to clang through its environment ("#" stops it from announcing them).
# The nm check at the end notices if they were not used.
export CCC_OVERRIDE_OPTIONS="# +-ffile-prefix-map=$work=/fairlead +-include +$work/fairlead_confine.h"

run() { # run <log name> <command...>
	local step="$1" log="$work/$1.log"
	shift
	if ! "$@" > "$log" 2>&1; then
		tail -40 "$log" >&2
		echo "FAILED: $step (full log: $log)" >&2
		exit 1
	fi
}

echo "Building OpenSSL $OPENSSL_VERSION in $work"
# TLS 1.0/1.1 stay compiled in: FreeRDP's minimum is 1.2, lowered only by allow_tls10.
cd "$work/src-openssl"
run openssl-configure /usr/bin/perl Configure darwin64-arm64-cc \
	no-shared no-module no-dso no-engine no-legacy no-autoload-config \
	no-apps no-docs no-tests no-quic no-comp no-ssl3 no-srp no-srtp no-psk no-cms no-cmp \
	no-ts no-ct no-ocsp no-http no-gost no-ui-console no-ssl-trace \
	--prefix="$NO_CONFIG_DIR" --libdir=lib --openssldir="$NO_CONFIG_DIR" \
	CFLAGS="$common"
run openssl-build make -j"$jobs" build_libs
run openssl-install make install_dev DESTDIR="$work/stage"
installed="$work/stage$NO_CONFIG_DIR"

echo "Building FreeRDP $FREERDP_VERSION"
# WITH_UNICODE_BUILTIN: otherwise text, also the password, is converted through NSString,
# which leaves copies in memory.
channels=(
	-DCHANNEL_DRDYNVC=ON -DCHANNEL_DRDYNVC_CLIENT=ON   # carries the dynamic channels below
	-DCHANNEL_DISP=ON -DCHANNEL_DISP_CLIENT=ON         # dynamic resolution
	-DCHANNEL_CLIPRDR=ON -DCHANNEL_CLIPRDR_CLIENT=ON   # clipboard
	-DCHANNEL_RDPGFX=ON -DCHANNEL_RDPGFX_CLIENT=ON     # graphics pipeline
	-DCHANNEL_RDPSND=ON -DCHANNEL_RDPSND_CLIENT=ON     # audio out
	-DCHANNEL_AUDIN=ON -DCHANNEL_AUDIN_CLIENT=ON       # microphone
	-DCHANNEL_RDPDR=ON -DCHANNEL_RDPDR_CLIENT=ON       # carries the device channels below
	-DCHANNEL_DRIVE=ON -DCHANNEL_DRIVE_CLIENT=ON
	-DCHANNEL_PRINTER=ON -DCHANNEL_PRINTER_CLIENT=ON
	-DCHANNEL_SMARTCARD=ON -DCHANNEL_SMARTCARD_CLIENT=ON
)
for name in AINPUT ECHO ENCOMSP GEOMETRY GFXREDIR LOCATION PARALLEL RAIL RDACCESS \
	RDP2TCP RDPEAR RDPECAM RDPECI RDPEI RDPEMSC RDPEWA REMDESK SERIAL SSHAGENT TELEMETRY \
	TSMF URBDRC VIDEO; do
	channels+=("-DCHANNEL_$name=OFF")
done
run freerdp-configure "$cmake" -G "Unix Makefiles" -S "$work/src-freerdp" -B "$work/build-freerdp" \
	-DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
	-DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
	-DCMAKE_C_FLAGS="$common -DFAIRLEAD_FREERDP" \
	-DCMAKE_CXX_FLAGS="$common -DFAIRLEAD_FREERDP" \
	-DCMAKE_OBJC_FLAGS="$common -DFAIRLEAD_FREERDP" \
	-DCMAKE_INSTALL_PREFIX="$NO_CONFIG_DIR" -DCMAKE_INSTALL_LIBDIR=lib \
	-DCMAKE_INSTALL_SYSCONFDIR="$NO_CONFIG_DIR" \
	-DCMAKE_FIND_FRAMEWORK=LAST -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
	-DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local;/opt/local" \
	-DOPENSSL_ROOT_DIR="$installed" -DOPENSSL_USE_STATIC_LIBS=ON \
	-DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF \
	-DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DWITH_LIBRARY_VERSIONING=ON \
	-DWITH_CLIENT_COMMON=ON -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_X11=OFF \
	-DWITH_SERVER=OFF -DWITH_SHADOW=OFF -DWITH_PROXY=OFF -DWITH_SAMPLE=OFF \
	-DWITH_PLATFORM_SERVER=OFF -DWITH_WINPR_TOOLS=OFF -DWITH_MANPAGES=OFF \
	-DWITH_CLIENT_CHANNELS=ON "${channels[@]}" \
	-DWITH_OPENSSL=ON -DWITH_MBEDTLS=OFF \
	-DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_MD5=ON -DWITH_INTERNAL_RC4=ON \
	-DWITH_KRB5=OFF -DWITH_PKCS11=OFF -DWITH_AAD=OFF -DWITH_JSON_DISABLED=ON \
	-DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF -DWITH_OPENH264=OFF \
	-DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_OPUS=OFF -DWITH_FUSE=OFF -DWITH_URIPARSER=OFF \
	-DWITH_RDPEUDP=OFF -DWITH_SMARTCARD_EMULATE=OFF -DWITH_SMARTCARD_PCSC=ON \
	-DWITH_CUPS=ON -DWITH_MACAUDIO=ON \
	-DWITH_FREERDP_DEPRECATED=OFF -DWITH_FREERDP_DEPRECATED_COMMANDLINE=OFF \
	-DWITHOUT_FREERDP_3x_DEPRECATED=ON -DWITH_VERBOSE_WINPR_ASSERT=ON \
	-DWITH_UNICODE_BUILTIN=ON \
	-DWITH_CCACHE=OFF -DWITH_CLANG_FORMAT=OFF -DCMAKE_VERBOSE_MAKEFILE=OFF
run freerdp-build "$cmake" --build "$work/build-freerdp" --parallel "$jobs"
run freerdp-install env DESTDIR="$work/stage" "$cmake" --install "$work/build-freerdp"

stage="$work/result"
mkdir -p "$stage/lib"
cp "$installed/lib/"*.a "$stage/lib/"
cp -R "$installed/include" "$stage/include"
mkdir "$stage/licenses"
cp "$work/src-openssl/LICENSE.txt" "$stage/licenses/OpenSSL.txt"
cp "$work/src-freerdp/LICENSE" "$stage/licenses/FreeRDP.txt"
# A few FreeRDP and WinPR files come from elsewhere and ask that their notice is kept.
for file in winpr/libwinpr/crt/unicode_builtin.c include/freerdp/codec/region.h \
	winpr/libwinpr/crypto/md4.h winpr/libwinpr/crypto/md5.h; do
	printf '== %s ==\n\n' "$file"
	# The first comment block of the file.
	awk '/^\/\*/ { on = 1 } on { print } on && /\*\// { exit }' "$work/src-freerdp/$file"
	echo
done > "$stage/licenses/FreeRDP-notices.txt"
for words in 'Unicode, Inc. hereby grants' 'Thincast Technologies' 'MD4 Message-Digest' 'MD5 Message-Digest'; do
	grep -qF "$words" "$stage/licenses/FreeRDP-notices.txt" || { echo "A notice is missing: $words" >&2; exit 1; }
done
printf 'OpenSSL %s\nFreeRDP %s\n' "$OPENSSL_VERSION" "$FREERDP_VERSION" > "$stage/versions.txt"
echo "$key" > "$stage/stamp"

# The confinement header must have reached every file: only WinPR's own two wrappers (which
# go through the header's filters) may still refer to these functions.
for lib in "$stage"/lib/*.a; do
	allowed=0
	[ "$(basename "$lib")" != libwinpr3.a ] || allowed=2
	found="$(nm -A "$lib" 2>/dev/null | grep -cE ' U _(getenv|secure_getenv|dlopen|popen|system)$' || true)"
	if [ "$found" -gt "$allowed" ]; then
		echo "$(basename "$lib") still reads the environment or loads code from disk" >&2
		exit 1
	fi
done

# No path from this Mac may be left in the libraries.
for lib in "$stage"/lib/*.a; do
	if strings -a - "$lib" | grep -F -e "$work" -e "$HOME"; then
		echo "$(basename "$lib") contains paths from this Mac" >&2
		exit 1
	fi
done

mkdir -p "$root/Generated"
[ ! -e "$out" ] || mv "$out" "$work/previous-result"
mv "$stage" "$out"
echo "Built into Generated/rdp"
ls -l "$out/lib"
