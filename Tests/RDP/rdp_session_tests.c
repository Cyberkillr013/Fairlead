// Whole sessions: the wrapper against fake_rdp_server.c, which runs in a child process.
#include "fairlead_rdp.h"
#include "fake_rdp_server.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <poll.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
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
	c->frames++;
}

static void resize(void *ctx, uint32_t width, uint32_t height)
{
	client *c = ctx;
	same_thread(c);
	c->width = (int)width;
	c->height = (int)height;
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
		                                       .resize = resize, .clipboard = copied };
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
	if (was_open)
		wait_for(&server->disconnected, before + 1);
	free(c->text);
	c->text = NULL;
}

// Counts copies of a text in this process's writable memory, also in freed blocks.
static int copies_in_memory(bool wide)
{
	// Assembled here, so that the search does not find itself.
	static const char mixed[] = FAKE_PASSWORD;
	enum { LEN = sizeof(mixed) - 1 };
	uint8_t needle[LEN * 2];
	size_t len = 0;
	for (size_t i = 0; i < LEN; i++) {
		needle[len++] = (uint8_t)(mixed[i] ^ 0x55);
		if (wide)
			needle[len++] = 0x55;
	}
	int found = 0;
	mach_vm_address_t address = 0;
	for (;;) {
		mach_vm_size_t size = 0;
		natural_t depth = 100;
		vm_region_submap_info_data_64_t info;
		mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
		if (mach_vm_region_recurse(mach_task_self(), &address, &size, &depth,
		                           (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS)
			break;
		vm_offset_t copy = 0;
		mach_msg_type_number_t got = 0;
		if ((info.protection & VM_PROT_WRITE) && info.pages_resident > 0 && size < (256u << 20) &&
		    mach_vm_read(mach_task_self(), address, size, &copy, &got) == KERN_SUCCESS) {
			const uint8_t *bytes = (const uint8_t *)copy;
			for (size_t i = 0; i + len <= got; i++) {
				size_t j = 0;
				while (j < len && bytes[i + j] == (needle[j] ^ 0x55))
					j++;
				found += j == len;
			}
			mach_vm_deallocate(mach_task_self(), copy, got);
		}
		address += size;
	}
	return found;
}

// MARK: Tests

static void test_login_and_session(void)
{
	printf("- login with NLA, picture, input, new size\n");
	const int utf8_before = copies_in_memory(false), utf16_before = copies_in_memory(true);
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	CHECK(c.decided == 1);
	CHECK(memcmp(c.sha256, server->sha256[0], 32) == 0);
	CHECK(server->logins == 1);
	CHECK(server->password_len == (int)strlen(FAKE_PASSWORD));
	CHECK(c.resizes >= 1 && c.width == 800 && c.height == 600);
	CHECK(!server->clipboard_joined); // off unless asked for
	CHECK(!fairlead_rdp_set_clipboard(rdp, (const uint16_t[]){ 'x' }, 1));

	server->draw = 1;
	CHECK(wait_for(&c.frames, 1));
	CHECK(c.last.width == 800 && c.last.height == 600 && c.last.stride >= 800 * 4);
	CHECK(c.last.dirty_x == 40 && c.last.dirty_y == 60);
	CHECK(c.last.dirty_width == 32 && c.last.dirty_height == 32);
	CHECK(c.pixel[0] == 0x11 && c.pixel[1] == 0x22 && c.pixel[2] == 0xEE);

	fairlead_rdp_mouse_move(rdp, 123, 45);
	fairlead_rdp_scroll(rdp, -120, 0);
	fairlead_rdp_scroll(rdp, 360, 0);
	fairlead_rdp_key(rdp, 0x14B, true, false);
	fairlead_rdp_key(rdp, 0x14B, false, false);
	fairlead_rdp_unicode(rdp, 0x20AC, true);
	CHECK(wait_for(&server->unicode, 0x20AC));
	CHECK(server->mouse_x == 123 && server->mouse_y == 45);
	CHECK(server->wheel == 240);
	CHECK(server->key == 0x14B && server->key_released == 0x14B);

	const int activated = server->activated;
	fairlead_rdp_request_size(rdp, 1001, 700, 200);
	CHECK(wait_for(&server->activated, activated + 1));
	CHECK(server->asked_width == 1000 && server->asked_height == 700);
	CHECK(server->asked_scale == 200);
	CHECK(wait_for(&c.width, 1000) && c.height == 700);
	const int frames = c.frames;
	server->draw = 1;
	CHECK(wait_for(&c.frames, frames + 1));
	CHECK(c.last.width == 1000 && c.last.height == 700);

	// FreeRDP keeps its login state, with the password in UTF-16, until the end.
	const int utf8_during = copies_in_memory(false) - utf8_before;
	const int utf16_during = copies_in_memory(true) - utf16_before;
	printf("  password copies while connected: %d in UTF-8, %d in UTF-16\n", utf8_during,
	       utf16_during);
	CHECK(utf8_during <= 0);
	CHECK(utf16_during <= 3);

	fairlead_rdp_disconnect(rdp);
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.error == FAIRLEAD_RDP_ERROR_CANCELLED);
	finish(&c, rdp);
	const int utf8_after = copies_in_memory(false) - utf8_before;
	const int utf16_after = copies_in_memory(true) - utf16_before;
	printf("  password copies after closing: %d in UTF-8, %d in UTF-16\n", utf8_after, utf16_after);
	CHECK(utf8_after <= 0 && utf16_after <= 0);
}

static void test_wrong_password(void)
{
	printf("- wrong password\n");
	client c = { 0 };
	fairlead_rdp *rdp = start_with(&c, "fake-wrong-password", (fairlead_rdp_options){ 0 });
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.connected == 0);
	CHECK(c.error == FAIRLEAD_RDP_ERROR_LOGIN);
	finish(&c, rdp);
}

static void test_redirect(void)
{
	printf("- a redirect with its own certificate is refused\n");
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	const int connections = server->connections;
	server->certificate = 1; // where the redirect would lead
	server->redirect = 1;
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.error == FAIRLEAD_RDP_ERROR_REDIRECT_REFUSED);
	usleep(300000);
	CHECK(server->connections == connections); // the other computer was never contacted
	CHECK(c.decided == 1);
	finish(&c, rdp);

	client c2 = { 0 };
	rdp = session(&c2, (fairlead_rdp_options){ 0 });
	CHECK(c2.decided == 1 && memcmp(c2.sha256, server->sha256[1], 32) == 0);
	finish(&c2, rdp);
	server->certificate = 0;
}

static void test_options(void)
{
	printf("- options reach the server\n");
	enum { NO_WALLPAPER = 1, NO_DRAG = 2, NO_ANIMATION = 4, NO_THEMES = 8, SMOOTH = 0x80, COMPOSE = 0x100 };
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	CHECK(server->performance_flags == (NO_DRAG | NO_ANIMATION | SMOOTH));
	CHECK(server->color_depth == 32);
	CHECK(!server->console && !server->sound_on_server);
	CHECK(server->program[0] == 0 && server->folder[0] == 0);
	finish(&c, rdp);

	client c2 = { 0 };
	rdp = session(&c2, (fairlead_rdp_options){ .color_depth = 16,
	                                           .network_type = 1,
	                                           .disable_wallpaper = true,
	                                           .disable_themes = true,
	                                           .disable_font_smoothing = true,
	                                           .enable_desktop_composition = true,
	                                           .enable_full_window_drag = true,
	                                           .enable_menu_animations = true,
	                                           .disable_bitmap_cache = true,
	                                           .admin_session = true,
	                                           .load_balance_info = "tsv://fake.farm.1",
	                                           .start_program = "C:\\fake.exe",
	                                           .start_folder = "C:\\fake",
	                                           .play_audio_on_server = true });
	CHECK(server->performance_flags == (NO_WALLPAPER | NO_THEMES | COMPOSE));
	CHECK(server->color_depth == 16);
	CHECK(server->console && server->sound_on_server);
	CHECK(strcmp(server->program, "C:\\fake.exe") == 0);
	CHECK(strcmp(server->folder, "C:\\fake") == 0);
	server->draw = 1;
	CHECK(wait_for(&c2.frames, 1));
	finish(&c2, rdp);

	client c3 = { 0 };
	rdp = session(&c3, (fairlead_rdp_options){ .play_audio = true, .audio_quality = 1 });
	finish(&c3, rdp);

	const fairlead_rdp_options contradictions[] = {
		{ .require_tls13 = true, .allow_tls10 = true },
		{ .restricted_admin = true, .allow_no_nla = true },
		{ .play_audio = true, .play_audio_on_server = true },
		{ .color_depth = 12 },
		{ .network_type = 7 },
		{ .audio_quality = 3 },
		{ .load_balance_info = "a\r\nb" },
		{ .connect_path = "" },
		{ .connect_path = "relative/socket" },
		{ .connect_path = "/tmp/a\nb" },
		{ .connect_path = "/a-path-that-is-longer-than-the-hundred-and-four-bytes-which-a-unix-"
		                  "socket-address-has-room-for-on-macos-systems" },
	};
	const fairlead_rdp_callbacks callbacks = { .decide = decide };
	for (size_t i = 0; i < sizeof(contradictions) / sizeof(contradictions[0]); i++) {
		fairlead_rdp_options options = contradictions[i];
		options.host = "127.0.0.1";
		options.username = FAKE_USER;
		CHECK(fairlead_rdp_create(&options, &callbacks, NULL, NULL) == NULL);
	}
}

static void test_restricted_admin(void)
{
	printf("- restricted admin: the password is proven, not handed over\n");
	const fairlead_rdp_options restricted = { .restricted_admin = true };
	client c = { 0 };
	server->password_len = -1;
	fairlead_rdp *rdp = session(&c, restricted);
	CHECK(server->password_len == 0);
	finish(&c, rdp);

	printf("- restricted admin: a server without it is refused\n");
	server->no_restricted_admin = 1;
	const int logins = server->logins;
	client c2 = { 0 };
	rdp = start_with(&c2, FAKE_PASSWORD, restricted);
	CHECK(wait_for(&c2.closed, 1));
	CHECK(c2.connected == 0 && c2.decided == 0);
	// FreeRDP's server hangs up; one that answers is in rdp_tests.c
	CHECK(c2.error == FAIRLEAD_RDP_ERROR_CONNECTION_LOST);
	CHECK(server->logins == logins);
	finish(&c2, rdp);
	server->no_restricted_admin = 0;
}

// MARK: Clipboard

static void server_copies(const uint16_t *text, size_t bytes)
{
	memcpy(server->text, text, bytes);
	server->text_len = (uint32_t)bytes;
	server->offer = 1;
}

static bool text_is(const client *c, const uint16_t *text, size_t units)
{
	return c->units == units && memcmp(c->text, text, units * 2) == 0;
}

static void settle(void)
{
	usleep(150000);
}

static bool ask(int format)
{
	const int before = server->answers;
	server->ask_format = format;
	return wait_for(&server->answers, before + 1);
}

static void test_clipboard(void)
{
	printf("- clipboard: server to Mac\n");
	const fairlead_rdp_options sharing = { .share_clipboard = true };
	client c = { 0 };
	const int ready = server->offers;
	fairlead_rdp *rdp = session(&c, sharing);
	CHECK(server->clipboard_joined);
	CHECK(wait_for(&server->offers, ready + 1)); // the first, empty list
	CHECK(!server->offered_text);

	const uint16_t from_windows[] = { 'a', '\r', '\n', 0x20AC, 0xD83D, 0xDE00, 0xD800, 'b', 0xDC00,
		                              '\n', 0, 'h', 'i', 'd' };
	const uint16_t for_mac[] = { 'a', '\n', 0x20AC, 0xD83D, 0xDE00, 0xFFFD, 'b', 0xFFFD, '\n' };
	server_copies(from_windows, sizeof(from_windows));
	CHECK(wait_for(&c.copies, 1));
	CHECK(text_is(&c, for_mac, 9));

	printf("- clipboard: what the server sent is not sent back\n");
	const int offers = server->offers;
	CHECK(fairlead_rdp_set_clipboard(rdp, for_mac, 9));
	settle();
	CHECK(server->offers == offers);

	printf("- clipboard: Mac to server\n");
	const uint16_t from_mac[] = { 'x', '\n', 'y', '\r', '\n', 0xDFFF, 0, 's', 'e', 'c' };
	const uint16_t for_windows[] = { 'x', '\r', '\n', 'y', '\r', '\n', 0xFFFD, 0 };
	CHECK(ask(13) && server->answer_failed); // nothing given yet
	CHECK(fairlead_rdp_set_clipboard(rdp, from_mac, 10));
	CHECK(wait_for(&server->offers, offers + 1));
	CHECK(server->offered_text);
	CHECK(ask(13) && !server->answer_failed);
	CHECK(server->answer_len == sizeof(for_windows));
	CHECK(memcmp(server->answer, for_windows, sizeof(for_windows)) == 0);

	printf("- clipboard: other formats are refused\n");
	const int others[] = { 1, 2, 8, 15, 17, 0xC0BC };
	for (size_t i = 0; i < sizeof(others) / sizeof(others[0]); i++)
		CHECK(ask(others[i]) && server->answer_failed && server->answer_len == 0);

	printf("- clipboard: withdrawn and replaced text is gone\n");
	CHECK(fairlead_rdp_set_clipboard(rdp, NULL, 0));
	CHECK(wait_for(&server->offers, offers + 2));
	CHECK(!server->offered_text);
	CHECK(ask(13) && server->answer_failed);
	CHECK(fairlead_rdp_set_clipboard(rdp, from_mac, 10));
	CHECK(wait_for(&server->offers, offers + 3));
	server_copies(from_windows, 2);
	CHECK(wait_for(&c.copies, 2));
	CHECK(ask(13) && server->answer_failed);

	printf("- clipboard: size limits\n");
	const size_t max = FAIRLEAD_RDP_CLIPBOARD_MAX_UNITS;
	uint16_t *big = malloc((max + 8) * 2);
	for (size_t i = 0; i < max + 8; i++)
		big[i] = (uint16_t)('a' + i % 26);
	CHECK(!fairlead_rdp_set_clipboard(rdp, big, max + 1));
	CHECK(fairlead_rdp_set_clipboard(rdp, big, max));
	CHECK(wait_for(&server->offers, offers + 4));
	CHECK(ask(13) && !server->answer_failed);
	CHECK(server->answer_len == (max + 1) * 2 && memcmp(server->answer, big, max * 2) == 0);
	server_copies(big, max * 2);
	CHECK(wait_for(&c.copies, 3));
	CHECK(text_is(&c, big, max));
	const int requests = server->text_requests;
	server_copies(big, (max + 8) * 2);
	CHECK(wait_for(&server->text_requests, requests + 1));
	server_copies(from_windows, 3); // half a character
	CHECK(wait_for(&server->text_requests, requests + 2));
	server_copies(from_windows, 0);
	CHECK(wait_for(&server->text_requests, requests + 3));
	settle();
	CHECK(c.copies == 3); // none of these three arrived
	memset(server->text, 'z', FAKE_BUFFER);
	server->text_len = 18u << 20; // over the limit for any channel message
	server->offer = 1;
	CHECK(wait_for(&server->text_requests, requests + 4));
	settle();
	CHECK(c.copies == 3 && !c.closed);
	// The start of a message that claims 100 MB: skipped, so that what follows still works
	server->raw_len = 1600;
	server->send_partial = 100 << 20;
	CHECK(wait_zero(&server->send_partial));
	server_copies(from_windows, 2);
	CHECK(wait_for(&c.copies, 4));
	CHECK(text_is(&c, from_windows, 1));
	free(big);

	fairlead_rdp_disconnect(rdp);
	CHECK(wait_for(&c.closed, 1));
	CHECK(!fairlead_rdp_set_clipboard(rdp, from_mac, 1)); // only while connected
	finish(&c, rdp);

	printf("- clipboard: asking for a file, which we never announce, ends the session\n");
	client c2 = { 0 };
	rdp = session(&c2, sharing);
	server->ask_file = 1;
	CHECK(wait_for(&c2.closed, 1));
	CHECK(server->file_answers == 0);
	finish(&c2, rdp);
}

static uint32_t next_random(void)
{
	static uint32_t x = 0x1234567;
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	return x;
}

// Broken clipboard messages. The connection may end, which is FreeRDP's answer to some;
// it must not crash (the sanitizers watch) and must report only what it may.
static void test_clipboard_nonsense(void)
{
	printf("- clipboard: 150 malformed messages\n");
	const fairlead_rdp_options sharing = { .share_clipboard = true };
	int sessions = 0;
	client c = { 0 };
	fairlead_rdp *rdp = NULL;
	for (int i = 0; i < 150; i++) {
		if (rdp && c.closed) {
			finish(&c, rdp);
			rdp = NULL;
		}
		if (!rdp) {
			memset(&c, 0, sizeof(c));
			rdp = session(&c, sharing);
			sessions++;
			server->send_raw = server->send_partial = 0;
		}
		const uint32_t body = next_random() % (i % 10 == 0 ? 5000 : 64);
		for (uint32_t j = 0; j < 8 + body; j++)
			server->raw[j] = (uint8_t)(next_random() % 3 ? next_random() : 0);
		const uint16_t type = (uint16_t)(next_random() % 13), flags = (uint16_t)(next_random() % 4);
		const uint32_t claims[] = { body, body + 1, body / 2, 0, UINT32_MAX, 0x7FFFFFFF, next_random() };
		const uint32_t claimed = claims[next_random() % 7];
		memcpy(server->raw, &type, 2);
		memcpy(server->raw + 2, &flags, 2);
		memcpy(server->raw + 4, &claimed, 4);
		server->raw_len = next_random() % 8 == 0 ? next_random() % 8 : 8 + body;
		if (next_random() % 16 == 0)
			server->send_partial = (int)(1 + next_random() % (64u << 20));
		else
			server->send_raw = 1;
		for (int j = 0; j < 400 && !c.closed && (server->send_raw || server->send_partial); j++)
			usleep(1000);
	}
	settle();
	printf("  took %d sessions\n", sessions);
	finish(&c, rdp);
	server->send_raw = server->send_partial = 0;

	client after = { 0 };
	rdp = session(&after, sharing);
	const uint16_t text[] = { 'o', 'k' };
	server_copies(text, sizeof(text));
	CHECK(wait_for(&after.copies, 1) && text_is(&after, text, 2));
	finish(&after, rdp);
}

// MARK: How a session ends

static void test_endings(void)
{
	const struct {
		const char *name;
		int end;
		fairlead_rdp_error error;
	} endings[] = {
		{ "connection reset", FAKE_END_RESET, FAIRLEAD_RDP_ERROR_CONNECTION_LOST },
		{ "connection closed without a word", FAKE_END_CLOSE, FAIRLEAD_RDP_ERROR_CONNECTION_LOST },
		{ "signed out", FAKE_END_LOGOFF, FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER },
		{ "taken over", FAKE_END_OTHER_USER, FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER },
	};
	for (size_t i = 0; i < sizeof(endings) / sizeof(endings[0]); i++) {
		client c = { 0 };
		fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
		const double start = seconds();
		server->end = endings[i].end;
		CHECK(wait_for(&c.closed, 1));
		printf("- %s: %s\n", endings[i].name, c.message);
		CHECK(seconds() - start < 2);
		CHECK(c.error == endings[i].error);
		CHECK(c.message[0] != 0);
		finish(&c, rdp);
	}

	printf("- a dead network is noticed within about ten seconds\n");
	// Packets cannot be dropped here without root, so check what macOS was told.
	client c = { 0 };
	fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ 0 });
	int found = 0;
	for (int fd = 3; fd < 256; fd++) {
		struct sockaddr_in peer;
		socklen_t len = sizeof(peer);
		if (getpeername(fd, (struct sockaddr *)&peer, &len) != 0 || peer.sin_family != AF_INET ||
		    ntohs(peer.sin_port) != server->port)
			continue;
		found++;
		const struct {
			int level, option, wanted;
		} settings[] = { { SOL_SOCKET, SO_KEEPALIVE, 0 }, // any non-zero value means on
			             { IPPROTO_TCP, TCP_KEEPALIVE, 5 },
			             { IPPROTO_TCP, TCP_KEEPINTVL, 2 },
			             { IPPROTO_TCP, TCP_KEEPCNT, 3 },
			             { IPPROTO_TCP, TCP_RXT_CONNDROPTIME, 10 } };
		for (size_t i = 0; i < sizeof(settings) / sizeof(settings[0]); i++) {
			int value = -1;
			len = sizeof(value);
			CHECK(getsockopt(fd, settings[i].level, settings[i].option, &value, &len) == 0);
			CHECK(settings[i].wanted ? value == settings[i].wanted : value != 0);
		}
	}
	CHECK(found == 1);
	finish(&c, rdp);
}

// MARK: Through a Unix socket

typedef struct {
	char path[104];
	int listener;
	atomic_int accepted, stop;
	pthread_t thread;
} tunnel;

// Passes bytes between one client and the fake server, like the end of an SSH tunnel.
static void *tunnel_thread(void *argument)
{
	tunnel *t = argument;
	struct pollfd fds[2] = { { .fd = t->listener, .events = POLLIN } };
	while (!t->stop && poll(fds, 1, 20) <= 0)
		;
	if (t->stop)
		return NULL;
	fds[0].fd = accept(t->listener, NULL, NULL);
	fds[1] = (struct pollfd){ .fd = socket(AF_INET, SOCK_STREAM, 0), .events = POLLIN };
	const struct sockaddr_in to = { .sin_family = AF_INET,
		                            .sin_port = htons(server->port),
		                            .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	bool open = connect(fds[1].fd, (const struct sockaddr *)&to, sizeof(to)) == 0;
	t->accepted++;
	const int on = 1; // the forwarder's own writes; the client must manage without this
	setsockopt(fds[0].fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
	setsockopt(fds[1].fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
	while (open && !t->stop) {
		if (poll(fds, 2, 20) <= 0)
			continue;
		for (int i = 0; i < 2 && open; i++) {
			uint8_t buffer[16384];
			if (!fds[i].revents)
				continue;
			const ssize_t n = read(fds[i].fd, buffer, sizeof(buffer));
			open = n > 0;
			for (ssize_t at = 0; open && at < n;) {
				const ssize_t written = write(fds[1 - i].fd, buffer + at, (size_t)(n - at));
				open = written > 0;
				at += written;
			}
		}
	}
	close(fds[0].fd);
	close(fds[1].fd);
	return NULL;
}

static void tunnel_open(tunnel *t)
{
	struct sockaddr_un address = { .sun_family = AF_UNIX };
	snprintf(address.sun_path, sizeof(address.sun_path), "%s", t->path);
	unlink(t->path);
	t->listener = socket(AF_UNIX, SOCK_STREAM, 0);
	if (bind(t->listener, (struct sockaddr *)&address, sizeof(address)) != 0 ||
	    listen(t->listener, 4) != 0)
		abort();
	pthread_create(&t->thread, NULL, tunnel_thread, t);
}

static void tunnel_close(tunnel *t)
{
	t->stop = 1;
	pthread_join(t->thread, NULL);
	close(t->listener);
	unlink(t->path);
}

// Counts our sockets to this path that do not raise SIGPIPE, which would end the app.
static int protected_sockets(const char *path)
{
	int found = 0;
	for (int fd = 3; fd < 256; fd++) {
		struct sockaddr_un peer = { 0 };
		socklen_t len = sizeof(peer), size = sizeof(int);
		int on = 0;
		if (getpeername(fd, (struct sockaddr *)&peer, &len) == 0 && peer.sun_family == AF_UNIX &&
		    strcmp(peer.sun_path, path) == 0 &&
		    getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, &size) == 0 && on)
			found++;
	}
	return found;
}

static void test_connect_path(const char *home)
{
	printf("- through a socket: decide() gets the real host and port\n");
	const char *slash = strrchr(home, '/');
	const char *hosts[] = { "real-host.test", "fake-server-1" }; // the second is in the certificate
	for (int i = 0; i < 2; i++) {
		tunnel t = { 0 };
		snprintf(t.path, sizeof(t.path), "%.*s/s", (int)(slash - home), home);
		tunnel_open(&t);
		client c = { 0 };
		fairlead_rdp *rdp = session(&c, (fairlead_rdp_options){ .host = hosts[i],
		                                                        .port = 3390,
		                                                        .connect_path = t.path });
		CHECK(t.accepted == 1);
		CHECK(protected_sockets(t.path) == 1);
		CHECK(strcmp(c.host, hosts[i]) == 0 && c.port == 3390);
		CHECK(((c.flags & FAIRLEAD_RDP_CERT_FLAG_HOST_MISMATCH) != 0) == (i == 0));
		server->draw = 1;
		CHECK(wait_for(&c.frames, 1));
		finish(&c, rdp);
		tunnel_close(&t);
	}

	// From here on host and port lead to the running server, so that a direct connection
	// would succeed if one were tried.
	printf("- through a socket: no socket means unreachable, not a direct connection\n");
	char missing[104];
	snprintf(missing, sizeof(missing), "%.*s/none", (int)(slash - home), home);
	const int connections = server->connections;
	client c = { 0 };
	fairlead_rdp *rdp = start_with(&c, FAKE_PASSWORD, (fairlead_rdp_options){ .connect_path = missing });
	CHECK(wait_for(&c.closed, 1));
	CHECK(c.error == FAIRLEAD_RDP_ERROR_UNREACHABLE);
	CHECK(c.decided == 0);
	finish(&c, rdp);

	printf("- through a socket: a tunnel that ends is a lost connection\n");
	tunnel t = { 0 };
	snprintf(t.path, sizeof(t.path), "%.*s/s", (int)(slash - home), home);
	tunnel_open(&t);
	client c2 = { 0 };
	rdp = session(&c2, (fairlead_rdp_options){ .connect_path = t.path });
	tunnel_close(&t);
	for (int i = 0; i < 50; i++)
		fairlead_rdp_key(rdp, 0x1E, i % 2 == 0, false); // write into the closed tunnel
	CHECK(wait_for(&c2.closed, 1));
	CHECK(c2.error == FAIRLEAD_RDP_ERROR_CONNECTION_LOST);
	finish(&c2, rdp);
	usleep(300000);
	CHECK(server->connections == connections + 1); // only the one through the tunnel
}

int main(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	const char *home = getenv("RDP_TEST_HOME");
	if (!home) {
		printf("Run this through Scripts/test-rdp.sh\n");
		return 2;
	}
	server = mmap(NULL, sizeof(*server), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
	const int listener = server == MAP_FAILED ? -1 : fake_server_prepare(server, home);
	if (listener < 0)
		return 2;
	const pid_t child = fork();
	if (child == 0)
		fake_server_run(server, listener, false);
	close(listener);

	test_login_and_session();
	test_wrong_password();
	test_redirect();
	test_options();
	test_restricted_admin();
	test_clipboard();
	test_clipboard_nonsense();
	test_endings();
	test_connect_path(home);

	int status = 0;
	CHECK(waitpid(child, &status, WNOHANG) == 0); // the server must have survived
	CHECK(wait_zero(&server->end));
	kill(child, SIGKILL);
	waitpid(child, &status, 0);
	printf("%d checks, %d failed\n", checks, failures);
	return failures ? 1 : 0;
}
