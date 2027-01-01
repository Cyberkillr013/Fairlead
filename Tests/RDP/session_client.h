// The client side shared by the tests that use fake_rdp_server.c: records what the wrapper
// reports. Included once per test program.
#ifndef SESSION_CLIENT_H
#define SESSION_CLIENT_H

#include "fairlead_rdp.h"
#include "fake_rdp_server.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <openssl/sha.h>

static int failures, checks;
#define CHECK(condition)                                                                    \
	do {                                                                                    \
		checks++;                                                                           \
		if (!(condition)) {                                                                 \
			failures++;                                                                     \
			printf("FAIL line %d: %s\n", __LINE__, #condition);                             \
		}                                                                                   \
	} while (0)

static fake_server *server;

// Set before a session that shares files; otherwise the wrapper gets NULL.
static void (*session_files_offered)(void *ctx, uint32_t offer, bool accepted);
static int64_t (*session_read_file)(void *ctx, uint32_t offer, uint32_t index, uint64_t offset,
                                    uint8_t *buffer, uint32_t size);

// MARK: Client

typedef struct {
	atomic_int decided, connected, closed, frames, resizes, width, height, copies;
	atomic_int wrong_thread;
	pthread_t thread;
	fairlead_rdp_error error;
	char message[256];
	uint8_t sha256[32], pixel[4];
	char host[64];
	uint16_t port;
	uint32_t flags;
	fairlead_rdp_frame last;
	atomic_int pictures; // how often the picture became complete
	atomic_int complete_frames, wrong_size_frames, black_when_complete, same_size_resizes;
	atomic_int resizable, resizable_calls;
	atomic_bool is_complete; // the last frame's
	uint16_t *text; // last clipboard text from the server
	size_t units;
} client;

static void same_thread(client *c)
{
	if (!pthread_equal(c->thread, pthread_self()))
		c->wrong_thread++;
}

static int decide(void *ctx, const char *host, uint16_t port, const uint8_t *der, size_t der_len,
                  uint32_t flags)
{
	client *c = ctx;
	snprintf(c->host, sizeof(c->host), "%s", host);
	c->port = port;
	c->flags = flags;
	same_thread(c);
	SHA256(der, der_len, c->sha256);
	c->decided++;
	return FAIRLEAD_RDP_CERT_ACCEPT_ONCE;
}

static void state(void *ctx, fairlead_rdp_state state, fairlead_rdp_error error, const char *text)
{
	client *c = ctx;
	if (state == FAIRLEAD_RDP_STATE_CONNECTING)
		c->thread = pthread_self();
	same_thread(c);
	if (state == FAIRLEAD_RDP_STATE_CONNECTED)
		c->connected++;
	if (state == FAIRLEAD_RDP_STATE_CLOSED) {
		c->error = error;
		snprintf(c->message, sizeof(c->message), "%s", text);
		c->closed++;
	}
}

static void frame(void *ctx, const fairlead_rdp_frame *frame)
{
	client *c = ctx;
	same_thread(c);
	c->last = *frame;
	memcpy(c->pixel, frame->pixels + frame->dirty_y * frame->stride + frame->dirty_x * 4, 4);
	// Between resize() and the next resize(), every frame must have that size.
	if ((int)frame->width != c->width || (int)frame->height != c->height)
		c->wrong_size_frames++;
	if (frame->complete && !c->is_complete) {
		c->pictures++;
		// No pixel of the fake desktop is black, so black means "not painted yet".
		for (uint32_t y = 0; y < frame->height; y++) {
			const uint8_t *row = frame->pixels + y * frame->stride;
			for (uint32_t x = 0; x < frame->width; x++) {
				if (!row[x * 4] && !row[x * 4 + 1] && !row[x * 4 + 2]) {
					c->black_when_complete++;
					y = frame->height;
					break;
				}
			}
		}
	}
	c->is_complete = frame->complete;
	c->complete_frames += frame->complete;
	c->frames++;
}

static void resizable(void *ctx, bool can)
{
	client *c = ctx;
	same_thread(c);
	c->resizable = can;
	c->resizable_calls++;
}

static void resize(void *ctx, uint32_t width, uint32_t height)
{
	client *c = ctx;
	same_thread(c);
	if (c->width == (int)width && c->height == (int)height)
		c->same_size_resizes++;
	c->is_complete = false;
	c->height = (int)height;
	c->width = (int)width;
	c->resizes++;
}

static void copied(void *ctx, const uint16_t *utf16, size_t units)
{
	client *c = ctx;
	same_thread(c);
	free(c->text);
	c->text = malloc(units * 2 + 1);
	memcpy(c->text, utf16, units * 2);
	c->units = units;
	c->copies++;
}

static bool wait_for(atomic_int *value, int wanted)
{
	for (int i = 0; i < 2000 && *value < wanted; i++)
		usleep(5000);
	return *value >= wanted;
}

static bool wait_zero(atomic_int *value)
{
	for (int i = 0; i < 2000 && *value != 0; i++)
		usleep(5000);
	return *value == 0;
}

static double seconds(void)
{
	return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static fairlead_rdp *start_with(client *c, const char *password, fairlead_rdp_options options)
{
	if (!options.host) {
		options.host = "127.0.0.1";
		options.port = server->port;
	}
	options.username = FAKE_USER;
	if (options.width == 0) {
		options.width = 800;
		options.height = 600;
	}
	const fairlead_rdp_callbacks callbacks = { .decide = decide, .state = state, .frame = frame,
		                                       .resize = resize, .clipboard = copied,
		                                       .resizable = resizable,
		                                       .files_offered = session_files_offered,
		                                       .read_file = session_read_file };
	fairlead_rdp *rdp = fairlead_rdp_create(&options, &callbacks, c, NULL);
	if (!rdp)
		abort();
	CHECK(fairlead_rdp_connect(rdp, password, strlen(password)) == FAIRLEAD_RDP_OK);
	return rdp;
}

// Connects and waits until the session is up on both sides.
static fairlead_rdp *session(client *c, fairlead_rdp_options options)
{
	const int before = server->activated;
	fairlead_rdp *rdp = start_with(c, FAKE_PASSWORD, options);
	CHECK(wait_for(&c->connected, 1));
	CHECK(wait_for(&server->activated, before + 1));
	return rdp;
}

static void finish(client *c, fairlead_rdp *rdp)
{
	const int before = server->disconnected;
	const bool was_open = !c->closed;
	fairlead_rdp_free(rdp);
	CHECK(c->closed == 1);
	CHECK(c->wrong_thread == 0);
	CHECK(c->wrong_size_frames == 0);
	CHECK(c->same_size_resizes == 0);
	if (was_open)
		wait_for(&server->disconnected, before + 1);
	free(c->text);
	c->text = NULL;
}

// Starts the fake server in a child process, which must happen before anything else.
static pid_t start_server(const char *home)
{
	server = mmap(NULL, sizeof(*server), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
	const int listener = server == MAP_FAILED ? -1 : fake_server_prepare(server, home);
	if (listener < 0)
		return -1;
	const pid_t child = fork();
	if (child == 0)
		fake_server_run(server, listener, false);
	close(listener);
	return child;
}

#endif
