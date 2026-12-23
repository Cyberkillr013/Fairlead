// A small RDP server for tests, on 127.0.0.1 only, built from the server half of FreeRDP.
// It draws a made-up picture; nothing of this Mac's screen is involved. Never shipped.
#ifndef FAKE_RDP_SERVER_H
#define FAKE_RDP_SERVER_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#define FAKE_USER "test-user-7f3a"
#define FAKE_PASSWORD "fake-password-91c2"
#define FAKE_BUFFER (20u * 1024 * 1024)

// Things only a hostile server does with the graphics pipeline.
enum {
	FAKE_ATTACK_NONE,
	FAKE_ATTACK_HUGE_SURFACE,
	FAKE_ATTACK_MANY_LARGE_SURFACES,
	FAKE_ATTACK_MANY_TINY_SURFACES,
	FAKE_ATTACK_SAME_SURFACE_AGAIN,
	FAKE_ATTACK_FULL_CACHE,
};

// One pasted file, as the client described it and as it arrived.
enum { FAKE_PASTED = 64 };
typedef struct {
	char path[1024]; // UTF-8, with backslashes
	uint64_t size, bytes, modified;
	uint32_t flags, attributes;
	uint8_t sha256[32];
	bool good;
} fake_pasted_file;

enum { FAKE_END_NONE, FAKE_END_RESET, FAKE_END_CLOSE, FAKE_END_LOGOFF, FAKE_END_OTHER_USER };

typedef struct {
	uint16_t port;
	uint8_t sha256[2][32]; // of the two certificates

	// Set these at any time.
	atomic_int certificate;         // 0 or 1, for the next connection
	atomic_int no_restricted_admin; // 1 = do not offer it
	atomic_int draw, redirect, end; // set to act once; `end` is FAKE_END_*

	// Picture and size, for the next connection:
	atomic_int no_display_control;
	atomic_int graphics;                    // use the graphics pipeline, as Windows does
	atomic_int first_width, first_height;   // desktop size, whatever the client asked for
	// at any time:
	atomic_int paint;        // 1 = fill the desktop at the start and after every new size
	atomic_int paint_ms;     // spread over this time
	atomic_int resize_delay; // milliseconds until a size request is answered
	atomic_int ignore_sizes; // drop this many size requests
	atomic_int force_width, force_height; // set the width last: change the size unasked, once
	atomic_int storm;        // change the size unasked this many times in a row
	atomic_int attack;       // FAKE_ATTACK_*

	// Clipboard: fill the buffer and length, then set the flag; it returns to 0 when done.
	atomic_int offer;        // announce `text` as the server's text (UTF-16 bytes)
	atomic_int ask_format;   // ask the client for this format; the answer lands in `answer`
	atomic_int ask_times;    // this many times at once, 0 = once
	atomic_int send_raw;     // send `raw` as one clipboard message
	atomic_int send_partial; // send `raw` as the first part of a message of this many bytes
	atomic_int ask_file;     // ask the client for part of a file: this many times `file_ask`
	uint32_t file_ask[7];    // stream, index, flags, offset (low, high), length, lock
	atomic_int file_ask_len; // bytes of it to send: 24, or 28 with the lock; 0 = a plain request
	atomic_int clip_flags;   // capabilities, for the next connection; 0 = as Windows
	atomic_int refuse_lists; // answer the client's format lists with a failure
	atomic_int hold_lists;   // do not answer them at all
	atomic_int paste;        // fetch the files on offer, as if they were pasted
	atomic_int paste_part;   // bytes in one request, 0 = 256 KB
	atomic_int paste_sample; // fetch only three parts of each file
	uint32_t text_len, raw_len;
	uint8_t text[FAKE_BUFFER], raw[FAKE_BUFFER];

	// What happened.
	atomic_int connections, logins, activated, disconnected;
	atomic_int mouse_x, mouse_y, wheel, key, key_released, unicode;
	atomic_int keys_down, keys_up, keys_held; // events, and keys down right now
	atomic_int asked_width, asked_height, asked_scale; // size the client asked for
	atomic_int size_requests, bad_size_requests;
	atomic_int shortest_gap; // milliseconds between two size requests
	atomic_int width, height, paints; // desktop now; how often it was painted to the end
	atomic_int clipboard_joined, clipboard_ready, offers, offered_text;
	atomic_int answers, answer_failed, file_answers, file_failed;
	atomic_int file_answer_len; // the data is in `answer`
	atomic_int file_answer_stream;
	atomic_int offered_files, client_clip_flags;
	atomic_int pastes, pasted, pasted_bad, bad_file_lists, mixed_up_answers;
	fake_pasted_file pasted_files[FAKE_PASTED]; // the first of `pasted`
	atomic_int text_requests;
	uint32_t answer_len;
	uint8_t answer[FAKE_BUFFER];
	int password_len; // the password the client handed over, in UTF-8 bytes
	uint32_t color_depth, performance_flags;
	bool console, sound_on_server;
	char program[128], folder[128];
} fake_server;

// Creates the certificates, the user list (in `folder`) and the listening socket.
// Returns the socket, or -1.
int fake_server_prepare(fake_server *server, const char *folder);

// Serves one connection after the other, forever. `talk` prints what happens to stdout.
void fake_server_run(fake_server *server, int listener, bool talk);

#endif
