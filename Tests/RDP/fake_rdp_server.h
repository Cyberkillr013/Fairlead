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

enum { FAKE_END_NONE, FAKE_END_RESET, FAKE_END_CLOSE, FAKE_END_LOGOFF, FAKE_END_OTHER_USER };

typedef struct {
	uint16_t port;
	uint8_t sha256[2][32]; // of the two certificates

	// Set these at any time.
	atomic_int certificate;         // 0 or 1, for the next connection
	atomic_int no_restricted_admin; // 1 = do not offer it
	atomic_int draw, redirect, end; // set to act once; `end` is FAKE_END_*

	// Clipboard: fill the buffer and length, then set the flag; it returns to 0 when done.
	atomic_int offer;        // announce `text` as the server's text (UTF-16 bytes)
	atomic_int ask_format;   // ask the client for this format; the answer lands in `answer`
	atomic_int send_raw;     // send `raw` as one clipboard message
	atomic_int send_partial; // send `raw` as the first part of a message of this many bytes
	atomic_int ask_file;     // ask the client for part of a file
	uint32_t text_len, raw_len;
	uint8_t text[FAKE_BUFFER], raw[FAKE_BUFFER];

	// What happened.
	atomic_int connections, logins, activated, disconnected;
	atomic_int mouse_x, mouse_y, wheel, key, key_released, unicode;
	atomic_int asked_width, asked_height, asked_scale; // size the client asked for
	atomic_int clipboard_joined, clipboard_ready, offers, offered_text;
	atomic_int answers, answer_failed, file_answers, file_failed;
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
