// Fairlead's own small interface to RDP. Nothing from FreeRDP appears here.
//
// One `fairlead_rdp` is one connection attempt: create, connect once, disconnect, free.
// Every callback except read_file() runs on that connection's private thread, one at a time,
// and pointers passed to a callback are valid only until it returns. See docs/rdp.md.
#ifndef FAIRLEAD_RDP_H
#define FAIRLEAD_RDP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct fairlead_rdp fairlead_rdp;

typedef enum {
	FAIRLEAD_RDP_OK = 0,
	FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT = 1,
	FAIRLEAD_RDP_ERROR_INTERNAL = 2,
	FAIRLEAD_RDP_ERROR_CANCELLED = 3,           // fairlead_rdp_disconnect or _free was called
	FAIRLEAD_RDP_ERROR_HOST_NOT_FOUND = 4,
	FAIRLEAD_RDP_ERROR_UNREACHABLE = 5,
	FAIRLEAD_RDP_ERROR_TIMEOUT = 6,
	FAIRLEAD_RDP_ERROR_SECURITY_REFUSED = 7,    // server does not offer the required security
	FAIRLEAD_RDP_ERROR_TLS = 8,                 // encryption could not be set up (e.g. only old TLS)
	FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED = 9, // decide() did not return ACCEPT_ONCE
	FAIRLEAD_RDP_ERROR_LOGIN = 10,              // wrong password, locked account, ...
	FAIRLEAD_RDP_ERROR_REDIRECT_REFUSED = 11,   // server wanted to send us to another computer
	FAIRLEAD_RDP_ERROR_CONNECTION_LOST = 12,
	FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER = 13,    // logged off, idle limit, session taken over, ...
	FAIRLEAD_RDP_ERROR_PICTURE_REFUSED = 14,    // server wants a desktop beyond the limits below
} fairlead_rdp_error;

typedef enum {
	FAIRLEAD_RDP_STATE_CONNECTING = 1,
	FAIRLEAD_RDP_STATE_AUTHENTICATING = 2, // certificate accepted, logging in
	FAIRLEAD_RDP_STATE_CONNECTED = 3,
	FAIRLEAD_RDP_STATE_CLOSED = 4, // always sent exactly once, and always the last callback
} fairlead_rdp_state;

// What decide() may answer. Anything that is not exactly ACCEPT_ONCE refuses.
enum {
	FAIRLEAD_RDP_CERT_REFUSE = 0,
	FAIRLEAD_RDP_CERT_ACCEPT_ONCE = 1, // for this connection only; nothing is remembered
};

// Problems seen in a certificate. No flags does NOT mean "trusted": whether a known
// authority issued it is not checked here, so a clean certificate can still be an
// attacker's. Compare the certificate with the one saved for this host.
enum {
	FAIRLEAD_RDP_CERT_FLAG_HOST_MISMATCH = 1u << 0,
	FAIRLEAD_RDP_CERT_FLAG_EXPIRED = 1u << 1,
	FAIRLEAD_RDP_CERT_FLAG_NOT_YET_VALID = 1u << 2,
	FAIRLEAD_RDP_CERT_FLAG_SELF_SIGNED = 1u << 3, // normal for Windows computers
};

typedef enum {
	FAIRLEAD_RDP_CURSOR_DEFAULT = 0,
	FAIRLEAD_RDP_CURSOR_HIDDEN = 1,
	FAIRLEAD_RDP_CURSOR_IMAGE = 2,
} fairlead_rdp_cursor_kind;

// The largest desktop, for requests and for what a server may choose. A server that goes
// beyond it is disconnected, so frame() and resize() never report more.
#define FAIRLEAD_RDP_MAX_SIDE 8192
#define FAIRLEAD_RDP_MAX_PIXELS (8192u * 4320)

typedef struct {
	const uint8_t *pixels; // the whole desktop; B, G, R, unused. The 4th byte is not alpha.
	uint32_t width, height, stride;
	uint32_t dirty_x, dirty_y, dirty_width, dirty_height; // always inside the desktop
	// False while parts of the picture are still black, after connecting or after resize();
	// true from the frame on that filled the last part. Keep showing the old picture until
	// then, but not for ever: a server may never paint some part.
	bool complete;
} fairlead_rdp_frame;

typedef struct {
	fairlead_rdp_cursor_kind kind;
	const uint8_t *pixels; // B, G, R, A (not premultiplied), stride = width * 4; NULL unless IMAGE
	uint32_t width, height, hotspot_x, hotspot_y;
} fairlead_rdp_cursor;

typedef struct {
	// Called for EVERY certificate, before any user name or password is sent. May block
	// while the user is asked; the connect timeout is paused meanwhile. After
	// fairlead_rdp_disconnect the answer is ignored, but decide() must still return.
	// NULL = every certificate is refused.
	int (*decide)(void *ctx, const char *host, uint16_t port, const uint8_t *der,
	              size_t der_len, uint32_t flags);
	// `message` is readable English, or "" when there is nothing to say.
	void (*state)(void *ctx, fairlead_rdp_state state, fairlead_rdp_error error,
	              const char *message);
	void (*frame)(void *ctx, const fairlead_rdp_frame *frame);
	// The desktop has a new size: once at the start, then whenever it really changed. Every
	// frame() after this has the new size, every one before it had the old one.
	void (*resize)(void *ctx, uint32_t width, uint32_t height);
	void (*cursor)(void *ctx, const fairlead_rdp_cursor *cursor);
	// New text on the server's clipboard, only with `share_clipboard`. Line ends are \n,
	// there is no terminator, and unpaired surrogates have become U+FFFD.
	void (*clipboard)(void *ctx, const uint16_t *utf16, size_t units);
	// Whether the server can change the desktop size. Comes with `true` shortly after
	// connecting, or never. Without it, scale the picture instead.
	void (*resizable)(void *ctx, bool can_resize);
	// Whether the server took the offer (its answer to our format list). Then paste. Comes
	// once for an offer, possibly before fairlead_rdp_offer_files has returned; not at all if
	// the app replaced or withdrew the offer first, or the connection ended.
	void (*files_offered)(void *ctx, uint32_t offer, bool accepted);
	// The server reads a part of an offered file. Returns the number of bytes, 0 at the end,
	// -1 on failure. Fewer than `size` is fine: the rest is asked for next. A file that ends
	// before its announced size makes the server's copy fail.
	// Never on the connection's thread, so that a slow disk doesn't stop the picture: these
	// calls come one at a time on a thread of their own. Not called for anything but the
	// current offer, an existing index that isn't a folder, and offset < size. A call may
	// still be running when the offer is replaced or withdrawn; its result is thrown away.
	// The same goes for STATE_CLOSED, which does not wait for a disk that hangs. Only
	// fairlead_rdp_free waits, so `ctx` must stay valid until that has returned. Never call
	// fairlead_rdp_free in here.
	// NULL = the server is told that files cannot be pasted.
	int64_t (*read_file)(void *ctx, uint32_t offer, uint32_t index, uint64_t offset,
	                     uint8_t *buffer, uint32_t size);
} fairlead_rdp_callbacks;

// Zero-initialise, then fill in. Every zero is the safe choice. Strings are copied.
typedef struct {
	const char *host; // name or IP address
	uint16_t port;    // 0 = 3389
	const char *username;
	const char *domain; // may be NULL
	uint32_t width, height;       // 0 = 1280 x 800
	uint32_t scale_percent;       // 0 = 100
	uint32_t keyboard_layout;     // Windows layout id, 0 = US (0x409)
	uint32_t connect_timeout_ms;  // 0 = 30000

	// Weaker security, only for a server that cannot do better, after warning the user.
	bool allow_no_nla; // accept TLS without Network Level Authentication
	bool allow_tls10;  // accept TLS 1.0 and 1.1, and the weak ciphers they need

	// Sharing with the server; all off by default.
	bool play_audio;
	bool share_printers;
	bool share_smartcards;
	const char *share_folder;      // full path of one folder, NULL = none
	const char *share_folder_name; // name shown on the server, NULL = "Mac"
	// Text in both directions, files only to the server; see fairlead_rdp_set_clipboard and
	// fairlead_rdp_offer_files.
	bool share_clipboard;

	// Stronger security: refuse servers without TLS 1.3. Not together with allow_tls10.
	bool require_tls13;
	// Prove the password but never send it to the server ("restricted admin"). Refuses
	// servers that do not support it. Not together with allow_no_nla. The session then has
	// no access to other computers as this user, and the account must be an administrator.
	bool restricted_admin;

	// Picture. Zero keeps the defaults named here.
	uint32_t color_depth;           // 0 = 32; 8, 15, 16, 24 or 32 bits
	uint32_t network_type;          // 0 = 6; 1 modem ... 6 LAN, a hint to the server
	bool disable_wallpaper;         // default: shown
	bool disable_themes;            // default: shown
	bool disable_font_smoothing;    // default: smooth
	bool enable_desktop_composition; // default: off
	bool enable_full_window_drag;    // default: only the outline moves
	bool enable_menu_animations;     // default: off
	bool disable_bitmap_cache;       // default: cached, in memory only

	// Session.
	bool admin_session;            // the console session, "mstsc /admin"
	const char *load_balance_info; // sent UNENCRYPTED, before the certificate is known
	const char *start_program;     // instead of the desktop, if the server permits it
	const char *start_folder;

	// Sound: play_audio plays here; this plays on the server instead. Not both.
	bool play_audio_on_server;
	uint32_t audio_quality; // 0 = high, 1 = medium, 2 = chosen by connection speed
	bool share_microphone;  // macOS asks the user; the app needs NSMicrophoneUsageDescription

	// Absolute path of a Unix socket that leads to the server, such as an SSH tunnel's end.
	// NULL = connect to host and port. `host` and `port` stay the real server: decide(), the
	// name check, TLS and NLA use them. There is never a direct connection instead.
	const char *connect_path;
} fairlead_rdp_options;

// NULL on failure, with the reason in *error (which may be NULL).
fairlead_rdp *fairlead_rdp_create(const fairlead_rdp_options *options,
                                  const fairlead_rdp_callbacks *callbacks, void *ctx,
                                  fairlead_rdp_error *error);

// Starts connecting in the background; can be called once. The password (UTF-8, no
// terminator needed) is copied before this returns, so the caller can wipe its own copy.
// If this returns an error, no callback will ever be called.
fairlead_rdp_error fairlead_rdp_connect(fairlead_rdp *rdp, const char *password,
                                        size_t password_len);

// Asks the connection to end. Returns at once; STATE_CLOSED follows. Safe at any time and
// from any thread, repeatedly.
void fairlead_rdp_disconnect(fairlead_rdp *rdp);

// Disconnects, waits for the connection's thread, and frees everything. No callback runs
// after this returns. It waits for a running callback, so do not call it from the main
// thread while decide() or read_file() waits for the main thread. Calling it inside a callback
// other than read_file() is fine; then the memory is freed when the thread ends. NULL is
// ignored.
void fairlead_rdp_free(fairlead_rdp *rdp);

// Input. Safe from any thread; ignored while not connected.
typedef enum {
	FAIRLEAD_RDP_BUTTON_LEFT = 0,
	FAIRLEAD_RDP_BUTTON_RIGHT = 1,
	FAIRLEAD_RDP_BUTTON_MIDDLE = 2,
	FAIRLEAD_RDP_BUTTON_BACK = 3,
	FAIRLEAD_RDP_BUTTON_FORWARD = 4,
} fairlead_rdp_button;

void fairlead_rdp_mouse_move(fairlead_rdp *rdp, uint32_t x, uint32_t y);
void fairlead_rdp_mouse_button(fairlead_rdp *rdp, fairlead_rdp_button button, bool down,
                               uint32_t x, uint32_t y);
// 120 = one notch. Positive is up / right.
void fairlead_rdp_scroll(fairlead_rdp *rdp, int32_t vertical, int32_t horizontal);
// Set 1 scancode, plus 0x100 for extended keys.
void fairlead_rdp_key(fairlead_rdp *rdp, uint16_t scancode, bool down, bool repeat);
// One UTF-16 unit; send a surrogate pair as two calls.
void fairlead_rdp_unicode(fairlead_rdp *rdp, uint16_t utf16_unit, bool down);
// Call when the view gets keyboard focus, so lock keys match and no key stays stuck.
void fairlead_rdp_focus(fairlead_rdp *rdp, bool caps_lock, bool num_lock);
// Scancode for an NSEvent.keyCode, or 0 if there is none.
uint16_t fairlead_rdp_scancode_for_mac_key(uint16_t mac_key_code);

// Asks the server for a new desktop size. Call it as often as you like, at any time: at most
// one request goes out every FAIRLEAD_RDP_RESIZE_INTERVAL_MS, and the newest size always
// wins in the end. While the size keeps changing, the next request also waits for the last
// one's answer and complete picture, but not for long. resize() reports what the
// server really did; a size the desktop already has gets no answer. The width is rounded
// down to an even number, and sizes are kept within 200 and the limits above. Remembered
// until the server can resize; without effect on servers that cannot.
#define FAIRLEAD_RDP_RESIZE_INTERVAL_MS 250
void fairlead_rdp_request_size(fairlead_rdp *rdp, uint32_t width, uint32_t height,
                               uint32_t scale_percent);

// What the last resizable() callback said; false before it.
bool fairlead_rdp_can_resize(fairlead_rdp *rdp);

// Gives the server the Mac's clipboard text, replacing what was given before; 0 units
// withdraws it. Either way files on offer are withdrawn. The server gets no other text. Text the server itself
// sent last is recognised and not sent back. Text ends at the first NUL. Returns false if
// the text was not taken: not connected, `share_clipboard` off, or longer than
// FAIRLEAD_RDP_CLIPBOARD_MAX_UNITS. Safe from any thread.
#define FAIRLEAD_RDP_CLIPBOARD_MAX_UNITS (4u * 1024 * 1024) // 8 MB
bool fairlead_rdp_set_clipboard(fairlead_rdp *rdp, const uint16_t *utf16, size_t units);

typedef struct {
	// Relative path in UTF-8 with / between parts, e.g. "folder/a.txt"; folders before what is
	// in them. The server sees this name, so never pass a path of the Mac.
	const char *name;
	bool folder;
	uint64_t size;    // 0 for folders
	int64_t modified; // seconds since 1970
} fairlead_rdp_file;

// Offers files, replacing what was on the clipboard. Returns the offer's number, or 0 if
// refused: not connected, no share_clipboard, no read_file(), the server can't take files (also
// in the first moments of a session), or a bad list. Names must work on Windows: at most 259
// UTF-16 units; no part that is empty, "." or "..", contains a control character or one of
// \ : * ? " < > |, ends with a dot or space, or names a device such as NUL or COM1.txt; no two
// names that differ only in case; and every folder in a name must be on the list. Files of 4 GB
// and more need a server that supports them. After a refusal the old clipboard stays.
// Everything is copied. The offer ends when it is replaced or withdrawn, when something is
// copied on the server, and with the connection. Safe from any thread.
#define FAIRLEAD_RDP_MAX_FILES 10000
uint32_t fairlead_rdp_offer_files(fairlead_rdp *rdp, const fairlead_rdp_file *files, size_t count);
// After this the server can read none of them any more. Does not wait for a read_file() that is
// running. Safe from any thread.
void fairlead_rdp_withdraw_files(fairlead_rdp *rdp);

// Short English text for an error; never NULL.
const char *fairlead_rdp_error_text(fairlead_rdp_error error);

#ifdef __cplusplus
}
#endif
#endif
